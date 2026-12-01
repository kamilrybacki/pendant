import Foundation
import Observation
import PendantKit

/// Writes the audio of a live conversation in pieces to segment files on the phone, and closes
/// each into a piece for `OfflineSync`'s queue (docs/PROTOCOL.md, `pieces`; ARCHITECTURE,
/// "Audio custody"). The format and what a segment becomes are `LiveSegment` (PendantKit,
/// tested).
///
/// A segment opens with the first frame and closes after `livePieceSeconds`, when the
/// conversation ends and when the pendant goes. Its frames stay in memory until the queue has
/// its piece, and reach its file every `liveFlushEvery`: an app death loses at most that much,
/// and a segment left by a dead process is closed by `recover` at the next launch. When the
/// phone cannot write, the frames wait in memory, every write is tried again every
/// `liveFlushEvery` (also after the conversation ended), and `storageFailing` tells the home.
/// What waits in memory only is bounded as the stream's queue is (`spoolSeconds`): past it the
/// oldest segment waiting leaves memory, counted, and the home warns before. Where a conversation's next segment
/// starts comes from the manifest, saved with each piece, and from the segments this launch
/// opened: a conversation that resumes never reuses a key.
@MainActor @Observable
final class LiveRecorder {
  /// Hands a closed segment to the queue; false when it could not be kept: it stays in memory
  /// and its file stays on disk, and both are tried again.
  @ObservationIgnored var onClosed: ((LiveSegment.Header, [TimedFrame]) -> Bool)?
  /// The header of a conversation's next segment, after a segment of it this launch opened
  /// with so many frames (`OfflineSync.nextSegment`).
  @ObservationIgnored var nextSegment: ((UUID, LiveSegment.Header?, Int) -> LiveSegment.Header)?
  /// Records in the manifest that a segment's index is spent; false when it could not be saved
  /// (`OfflineSync.spend`). No segment file exists before its index is spent.
  @ObservationIgnored var spend: ((LiveSegment.Header) -> Bool)?
  @ObservationIgnored var config: Configuration

  /// The phone could not write a segment, or the queue could not keep one: audio waits in the
  /// app's memory, and is lost if the app closes.
  private(set) var storageFailing = false
  /// Seconds of audio dropped from memory past the bound, in this run.
  private(set) var droppedSeconds: Double = 0
  /// Seconds of audio held only in memory because the phone could not take it: the measure of
  /// the bound.
  @ObservationIgnored var memoryOnlySeconds: Double {
    let open = open.map { Double($0.frames.count - $0.writtenFrames) } ?? 0
    return (open + Double(unkept.reduce(0) { $0 + $1.frames.count })) * OfflinePlan.frameSeconds
  }
  /// Seconds of audio not yet in the queue: the open segment and those waiting to be kept.
  @ObservationIgnored var waitingSeconds: Double {
    Double((open?.frames.count ?? 0) + unkept.reduce(0) { $0 + $1.frames.count })
      * OfflinePlan.frameSeconds
  }

  @ObservationIgnored private let log: ProbeLog
  @ObservationIgnored private var conversation: UUID?
  /// The last segment this launch opened, and its frames: the next starts after it.
  @ObservationIgnored private var lastOpened: (header: LiveSegment.Header, frames: Int)?
  @ObservationIgnored private var open: Segment?
  /// Closed segments the queue could not keep yet, oldest first.
  @ObservationIgnored private var unkept: [Segment] = []
  /// When the open segment's frames last reached its file, or the last try did.
  @ObservationIgnored private var lastFlush = Date.distantPast
  /// Tries the writes and keeps again while the phone does not take them.
  @ObservationIgnored private var retryTask: Task<Void, Never>?

  /// A segment: its frames in memory, and how much of them its file holds.
  private struct Segment {
    let header: LiveSegment.Header
    let url: URL
    var handle: FileHandle?
    /// Its index is on disk in the manifest: only then may its file exist, so a file that
    /// survives the app never carries an index a resumed conversation could take again.
    var spent = false
    var frames: [TimedFrame] = []
    /// Frames whose records are in the file, after its header.
    var writtenFrames = 0
    /// Bytes of the file known to be written whole: a write cut short is never read back.
    var writtenBytes = 0
  }

  private static let directory = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "live")

  init(config: Configuration, log: ProbeLog) {
    self.config = config
    self.log = log
    do {
      try FileManager.default.createDirectory(
        at: Self.directory, withIntermediateDirectories: true)
    } catch {
      log.record("liveSegmentFailed", "folder: \(error.localizedDescription)")
    }
  }

  /// A conversation in pieces starts or resumes: its frames go to segments from now.
  func begin(_ id: UUID) {
    if conversation != nil, conversation != id { close() }
    conversation = id
  }

  /// The conversation ended or was cut: its open segment closes.
  func end() {
    close()
    conversation = nil
  }

  /// One frame of the conversation, received now.
  func append(_ frame: Data, at date: Date = Date()) {
    guard let conversation else { return }
    if let o = open, let first = o.frames.first?.at, let last = o.frames.last?.at,
      LiveSegment.startsNew(first: first, last: last, at: date, seconds: config.livePieceSeconds)
    {
      close()
    }
    if open == nil { openSegment(for: conversation) }
    open?.frames.append(TimedFrame(at: date, frame: frame))
    lastOpened?.frames += 1
    if date.timeIntervalSince(lastFlush) >= config.liveFlushEvery {
      lastFlush = date
      flush()
      keepUnkept()
    }
  }

  /// Closes the segments a dead process left open, oldest first, into pieces.
  func recover() {
    let files: [URL]
    do {
      files = try FileManager.default.contentsOfDirectory(
        at: Self.directory, includingPropertiesForKeys: [.creationDateKey]
      ).filter { url in
        url.pathExtension == "seg" && url != open?.url && !unkept.contains { $0.url == url }
      }
    } catch {
      log.record("liveRecoverFailed", error.localizedDescription)
      return
    }
    let dated = files.map { url in
      (url, (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
    }
    for (url, _) in dated.sorted(by: { $0.1 < $1.1 }) {
      let data: Data
      do {
        data = try Data(contentsOf: url)
      } catch {
        log.record("liveRecoverFailed", "\(url.lastPathComponent): \(error.localizedDescription)")
        continue
      }
      guard let (header, frames) = LiveSegment.read(data) else {
        // Not a segment this build can read: kept aside, never deleted.
        let aside = SavedFile.setAside(url)
        log.record(
          "stateSetAside",
          "\(url.lastPathComponent) unreadable, moved to \(aside?.lastPathComponent ?? "nowhere")")
        continue
      }
      log.record(
        "liveRecovered",
        "\(header.conversation.uuidString) #\(header.index), \(frames.count) frames")
      if !frames.isEmpty, onClosed?(header, frames) != true {
        log.record("liveSegmentKept", "\(url.lastPathComponent) waits for the next launch")
        continue
      }
      remove(url)
    }
  }

  // MARK: Segments

  /// Opens a segment in memory, and its file when the phone can write it.
  private func openSegment(for conversation: UUID) {
    guard
      let header = nextSegment?(conversation, lastOpened?.header, lastOpened?.frames ?? 0)
    else { return }
    lastOpened = (header, 0)
    open = Segment(
      header: header, url: Self.directory.appending(path: "\(header.piece.uuidString).seg"))
    log.record("liveSegment", "\(header.conversation.uuidString) #\(header.index) open")
    flush()
  }

  /// Writes to the open segment's file the frames it does not hold yet, creating the file when
  /// it is missing. A failure leaves the frames in memory for the next try.
  private func flush() {
    guard var o = open else { return }
    defer { open = o }
    do {
      if !o.spent {
        guard spend?(o.header) == true else {
          writing(ok: false, "the index of \(o.url.lastPathComponent) could not be saved")
          return
        }
        o.spent = true
      }
      if o.handle == nil {
        let path = o.url.path(percentEncoded: false)
        guard FileManager.default.createFile(atPath: path, contents: LiveSegment.header(o.header))
        else { throw CocoaError(.fileWriteUnknown) }
        o.handle = try FileHandle(forWritingTo: o.url)
        o.writtenBytes = LiveSegment.headerBytes
        o.writtenFrames = 0
      }
      guard o.writtenFrames < o.frames.count, let handle = o.handle else {
        writing(ok: true)
        return
      }
      let records = o.frames[o.writtenFrames...].reduce(into: Data()) {
        $0.append(LiveSegment.record($1))
      }
      try handle.seek(toOffset: UInt64(o.writtenBytes))
      try handle.write(contentsOf: records)
      o.writtenBytes += records.count
      o.writtenFrames = o.frames.count
      writing(ok: true)
    } catch {
      writing(ok: false, error.localizedDescription)
    }
  }

  /// Closes the open segment into a piece. Its frames come from memory, never from its file:
  /// what the file could not take is in the piece too. A piece the queue could not keep waits
  /// with its frames in memory, and the next segment always starts empty.
  private func close() {
    guard var o = open else { return }
    open = nil
    flush(&o)
    if let handle = o.handle {
      do {
        try handle.close()
      } catch {
        log.record("liveSegmentFailed", "close: \(error.localizedDescription)")
      }
      o.handle = nil
    }
    guard !o.frames.isEmpty else {
      remove(o.url)
      return
    }
    unkept.append(o)
    keepUnkept()
  }

  /// Writes a segment that is closing, as `flush` writes the open one.
  private func flush(_ o: inout Segment) {
    open = o
    flush()
    if let flushed = open { o = flushed }
    open = nil
  }

  /// Drops the oldest closed segments from memory while what waits only there passes the bound.
  /// A dropped segment's file stays: what it holds is closed into a piece at the next launch.
  private func enforceBound() {
    while memoryOnlySeconds > config.spoolSeconds, let oldest = unkept.first {
      unkept.removeFirst()
      let lost = Double(oldest.frames.count - oldest.writtenFrames) * OfflinePlan.frameSeconds
      droppedSeconds += lost
      log.record(
        "liveDropped",
        "\(oldest.url.lastPathComponent): \(String(format: "%.0f", lost)) s past the bound in memory"
      )
    }
  }

  /// While anything waits in memory only, tries the writes and keeps again every
  /// `liveFlushEvery`, frames or not: a conversation that ended still gets its last segment
  /// written and kept.
  private func retryWhileFailing() {
    guard storageFailing, retryTask == nil else { return }
    retryTask = Task { [weak self] in
      while let self, self.storageFailing, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(self.config.liveFlushEvery))
        self.flush()
        self.keepUnkept()
      }
      self?.retryTask = nil
    }
  }

  /// Hands the closed segments to the queue, oldest first, and removes the file of each kept.
  private func keepUnkept() {
    enforceBound()
    while let first = unkept.first {
      guard onClosed?(first.header, first.frames) == true else {
        writing(ok: false, "the queue could not keep \(first.url.lastPathComponent)")
        return
      }
      unkept.removeFirst()
      remove(first.url)
    }
    if open?.handle != nil || open == nil { writing(ok: true) }
  }

  /// Whether the phone takes the audio now, for the home's notice.
  private func writing(ok: Bool, _ reason: String? = nil) {
    let failing = !ok || !unkept.isEmpty
    defer { retryWhileFailing() }
    if failing != storageFailing {
      storageFailing = failing
      log.record(
        failing ? "liveStorageFailing" : "liveStorageBack",
        reason ?? (failing ? "segments wait in memory" : "segments reach the phone again"))
    }
  }

  private func remove(_ url: URL) {
    do {
      try FileManager.default.removeItem(at: url)
    } catch CocoaError.fileNoSuchFile {
      return
    } catch {
      log.record("liveSegmentFailed", "remove: \(error.localizedDescription)")
    }
  }
}
