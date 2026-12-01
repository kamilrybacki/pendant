import Foundation
import PendantKit

/// Writes the audio of a live conversation in pieces to segment files on the phone, and closes
/// each into a piece for `OfflineSync`'s queue (docs/PROTOCOL.md, `pieces`; ARCHITECTURE,
/// "Audio custody"). The format and what a segment becomes are `LiveSegment` (PendantKit,
/// tested).
///
/// A segment opens with the first frame and closes after `livePieceSeconds`, when the
/// conversation ends and when the pendant goes. Frames reach the file every `liveFlushEvery`,
/// so an app death loses at most that much; a segment left by a dead process is closed by
/// `recover` at the next launch. The counter of the last conversation is saved at every segment
/// that opens or closes, so a conversation that resumes never reuses a key.
@MainActor
final class LiveRecorder {
  /// Hands a closed segment to the queue; false when it could not be kept, and the file stays
  /// for the next launch.
  var onClosed: ((LiveSegment.Header, [TimedFrame]) -> Bool)?
  var config: Configuration

  /// Seconds of audio in the open segment, written or not.
  private(set) var openSeconds: Double = 0

  private let log: ProbeLog
  private var conversation: UUID?
  private var counter: LiveCounter?
  private var open: Open?
  /// Records not yet written, and when the oldest of them arrived.
  private var buffer = Data()
  private var bufferSince: Date?

  /// The segment being written.
  private struct Open {
    let header: LiveSegment.Header
    let url: URL
    let handle: FileHandle
    let first: Date
    var last: Date
    var frames: Int
    /// Bytes of the file known to be written whole: a write cut short is never read back.
    var written: Int
  }

  private static let directory = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "live")
  private static let counterURL = directory.appending(path: "counter.json")

  init(config: Configuration, log: ProbeLog) {
    self.config = config
    self.log = log
    do {
      try FileManager.default.createDirectory(
        at: Self.directory, withIntermediateDirectories: true)
    } catch {
      log.record("liveSegmentFailed", "folder: \(error.localizedDescription)")
    }
    counter = log.loadState(LiveCounter?.self, from: Self.counterURL, or: nil)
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
    if let o = open,
      LiveSegment.startsNew(
        first: o.first, last: o.last, at: date, seconds: config.livePieceSeconds)
    {
      close()
    }
    if open == nil, !openSegment(for: conversation, at: date) { return }
    buffer.append(LiveSegment.record(TimedFrame(at: date, frame: frame)))
    open?.last = date
    open?.frames += 1
    openSeconds += OfflinePlan.frameSeconds
    if bufferSince == nil { bufferSince = date }
    if let since = bufferSince, date.timeIntervalSince(since) >= config.liveFlushEvery { flush() }
  }

  /// Closes the segments a dead process left open, oldest first, into pieces.
  func recover() {
    let files: [URL]
    do {
      files = try FileManager.default.contentsOfDirectory(
        at: Self.directory, includingPropertiesForKeys: [.creationDateKey]
      ).filter { $0.pathExtension == "seg" && $0 != open?.url }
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
      finish(header, frames: frames, url: url)
    }
  }

  // MARK: Segments

  private func openSegment(for conversation: UUID, at date: Date) -> Bool {
    let header = (counter ?? LiveCounter(conversation: conversation)).next(for: conversation)
    // The index is taken before the file exists: a crash in between leaves a gap, never a key
    // used twice.
    guard saveCounter(LiveCounter.opened(header)) else { return false }
    let url = Self.directory.appending(path: "\(header.piece.uuidString).seg")
    let path = url.path(percentEncoded: false)
    guard FileManager.default.createFile(atPath: path, contents: LiveSegment.header(header)),
      let handle = FileHandle(forWritingAtPath: path)
    else {
      log.record("liveSegmentFailed", "cannot create \(url.lastPathComponent)")
      return false
    }
    do {
      try handle.seekToEnd()
    } catch {
      log.record("liveSegmentFailed", error.localizedDescription)
      return false
    }
    open = Open(
      header: header, url: url, handle: handle, first: date, last: date, frames: 0,
      written: LiveSegment.headerBytes)
    log.record("liveSegment", "\(header.conversation.uuidString) #\(header.index) open")
    return true
  }

  /// Writes the frames kept in memory to the open segment.
  private func flush() {
    guard let o = open, !buffer.isEmpty else { return }
    do {
      try o.handle.seek(toOffset: UInt64(o.written))
      try o.handle.write(contentsOf: buffer)
    } catch {
      // The phone is full or the file is gone: the frames stay in memory, the next flush tries
      // again, and closing takes them from memory.
      log.record("liveSegmentFailed", "write: \(error.localizedDescription)")
      return
    }
    open?.written += buffer.count
    buffer.removeAll(keepingCapacity: true)
    bufferSince = nil
  }

  /// Closes the open segment into a piece; its file goes once the queue has the piece.
  private func close() {
    guard let o = open else { return }
    flush()
    do {
      try o.handle.close()
    } catch {
      log.record("liveSegmentFailed", "close: \(error.localizedDescription)")
    }
    open = nil
    openSeconds = 0
    let data: Data
    do {
      data = try Data(contentsOf: o.url)
    } catch {
      log.record("liveSegmentFailed", "read: \(error.localizedDescription)")
      return
    }
    // What could not be written is still in memory: it goes into the piece too.
    let pending = buffer
    buffer.removeAll()
    bufferSince = nil
    guard let (header, written) = LiveSegment.read(data.prefix(o.written) + pending) else {
      log.record("liveSegmentFailed", "\(o.url.lastPathComponent) unreadable")
      return
    }
    finish(header, frames: written, url: o.url)
  }

  /// Hands a segment's frames to the queue and removes its file once they are kept.
  private func finish(_ header: LiveSegment.Header, frames: [TimedFrame], url: URL) {
    let base = counter ?? LiveCounter(conversation: header.conversation)
    _ = saveCounter(base.closed(header, frames: frames.count))
    if !frames.isEmpty {
      guard onClosed?(header, frames) == true else {
        log.record("liveSegmentKept", "\(url.lastPathComponent) waits for the next launch")
        return
      }
    }
    do {
      try FileManager.default.removeItem(at: url)
    } catch {
      log.record("liveSegmentFailed", "remove: \(error.localizedDescription)")
    }
  }

  private func saveCounter(_ new: LiveCounter) -> Bool {
    do {
      try JSONEncoder().encode(new).write(to: Self.counterURL, options: .atomic)
      counter = new
      return true
    } catch {
      log.record("liveCounterFailed", error.localizedDescription)
      return false
    }
  }
}
