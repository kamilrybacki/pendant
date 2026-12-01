import Foundation
import Observation
import PendantKit
import UIKit

/// Brings the audio the pendant recorded in its memory to the server (docs/PROTOCOL.md,
/// `offline`; ARCHITECTURE, "Audio custody"; DECISIONS, "Offline audio from the pendant's
/// memory").
///
/// On connection, when the policy is Send and the server declares `offline`, it downloads the
/// memory into a file, cuts it into pieces with `OfflinePlan` (PendantKit, tested), deletes what
/// was recorded in pause, keeps what it cannot judge for the user to decide, and uploads the
/// rest one piece at a time. Custody: the firmware frees what it has sent and refuses to send it
/// again, so every byte goes to a file as it arrives; a read cut short, even by the app being
/// killed, is cut into pieces from that file, and a piece stays on the phone, as an Ogg file in
/// a manifest, until the server confirms it.
///
/// The same manifest and queue carry the pieces of live conversations that travel in pieces
/// (`LiveRecorder` closes them, `keepLive` keeps them). Each piece names its conversation, and
/// `PieceQueue` (PendantKit, tested) decides which goes next and what it carries.
@MainActor @Observable
final class OfflineSync {
  /// What it is doing now.
  enum Activity: Equatable {
    case idle
    /// Downloading: packets read of those to read.
    case reading(done: UInt64, total: UInt64)
    /// Uploading the pendant's memory: seconds of its audio sent in this run, of those to send.
    /// The pieces of live conversations go up quietly, beside it.
    case sending(done: Double, total: Double)
  }

  /// A piece waiting on the phone.
  typealias Piece = OfflineManifest.Piece
  private typealias Manifest = OfflineManifest
  private typealias Carry = OfflineManifest.Carry

  private(set) var activity: Activity = .idle
  /// Pieces waiting on the phone, to send or to decide.
  var pieces: [Piece] { manifest.pieces }
  /// When the last piece reached the server.
  var lastSync: Date? { manifest.lastSync }
  /// The offline audio recorded in pause and deleted, in total, and the last time.
  var deletedSeconds: Double { manifest.deletedSeconds }
  var lastDeleted: Date? { manifest.lastDeleted }
  /// The offline audio deleted because it had no speech, in total.
  var speechlessSeconds: Double { manifest.speechlessSeconds }
  /// Audio dropped because what waited on the phone passed `pendingAudioHours`, in total.
  var droppedSeconds: Double { manifest.droppedSeconds }
  /// Seconds of audio in the pieces waiting to go to the server.
  var waitingSeconds: Double {
    manifest.pieces.filter { $0.state == .pending }.reduce(0) { $0 + $1.seconds }
  }
  /// Seconds of audio in every piece on the phone, the bound's measure.
  var storedSeconds: Double { manifest.pieces.reduce(0) { $0 + $1.seconds } }
  /// Why the last upload failed, when it did.
  private(set) var problem: String?
  /// Audio kept apart on the phone: files set aside as unreadable, and those of a manifest set
  /// aside. Recovering them is manual for now.
  private(set) var setAside: (files: Int, bytes: Int) = (0, 0)
  /// Audio was set aside in this run: the home says so until the user has seen it.
  var setAsideNews = false
  /// The last save of the manifest failed: what it would name stays where it was.
  private(set) var storageFailing = false

  private var manifest: Manifest
  private let link: DeviceLink
  private let capture: CaptureCoordinator
  private let log: ProbeLog
  /// Where the uploads report how the server answers.
  private let health: ServerHealth
  /// What the server said about itself last, kept current by the model. A server that stops
  /// taking the memory's audio releases a kept tail.
  var serverInfo: ServerInfo {
    didSet { if oldValue.supports(.offline) != serverInfo.supports(.offline) { poke() } }
  }
  private let session = URLSession(configuration: .ephemeral)
  private var readFile: FileHandle?
  private var readStart: UInt64 = 0
  private var readEnd: UInt64 = 0
  private var readBytes: UInt64 = 0
  /// Where the current run of reads began and where the memory ended, for the progress.
  private var readFrom: UInt64?
  private var lastWrite: UInt64 = 0
  private var uploadTask: Task<Void, Never>?
  /// The piece on its way to the server: its conversation and its upload, which a deletion of
  /// that conversation waits for.
  private var inFlight: (conversation: UUID?, task: Task<Bool, Never>)?
  /// Called when a conversation to delete once its pieces are on the server has its last one
  /// there.
  var onDeleteDue: ((UUID) -> Void)?
  /// Wakes the queue when a held piece's conversation stops going, and after a failure.
  private var wakeTask: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?
  /// Wakes the kept tail when the pendant has been away for `offlineTailAwayHours`.
  private var tailTask: Task<Void, Never>?
  /// When this launch began: how long the pendant has been away, at worst, when nothing else
  /// says.
  private let launchedAt = Date()
  /// Uploads failed in a row: each waits longer before the next try.
  private var failures = 0
  /// A read is being cut into pieces and checked for speech, off the main thread.
  private var planning = false
  private static let timeout: TimeInterval = 120

  private static let directory: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "offline")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }()
  private static let manifestURL = directory.appending(path: "manifest.json")
  private static let readURL = directory.appending(path: "read.bin")
  private static func carryURL(_ carry: Carry) -> URL { directory.appending(path: carry.file) }

  init(
    link: DeviceLink, capture: CaptureCoordinator, log: ProbeLog, health: ServerHealth,
    serverInfo: ServerInfo
  ) {
    self.link = link
    self.capture = capture
    self.log = log
    self.health = health
    self.serverInfo = serverInfo
    // Whether the manifest was read whole from disk: only then may the sweep remove a file.
    let readFromDisk: Bool
    let saved: Manifest
    switch SavedFile.load(Manifest.self, from: Self.manifestURL) {
    case .value(let value):
      saved = value
      readFromDisk = true
    case .absent:
      saved = Manifest()
      readFromDisk = false
    case .setAside(let error, let movedTo):
      log.record(
        "stateSetAside",
        "\(Self.manifestURL.lastPathComponent) unreadable, "
          + (movedTo.map { "moved to \($0.lastPathComponent)" } ?? "could not be moved")
          + ": \(error)")
      saved = Manifest()
      readFromDisk = false
    }
    // Without its manifest the read file has no start: kept aside, it is not overwritten by
    // the next read. The pieces' audio files stay where they are.
    let leftover =
      (try? FileManager.default.attributesOfItem(atPath: Self.readURL.path(percentEncoded: false))[
        .size] as? Int) ?? 0
    if saved.readingFrom == nil, leftover > 0, let aside = SavedFile.setAside(Self.readURL) {
      log.record(
        "stateSetAside",
        "\(Self.readURL.lastPathComponent) without a read in the manifest, moved to "
          + aside.lastPathComponent)
    }
    manifest = saved
    sweep(readFromDisk: readFromDisk)
    link.onStorageData = { [weak self] bytes in self?.received(bytes) }
    link.onStorageReadEnd = { [weak self] complete in self?.readEnded(complete: complete) }
  }

  /// The files of the folder of pieces, with when each was made; nil when it cannot be listed.
  private func files() -> [Manifest.File]? {
    do {
      return try FileManager.default.contentsOfDirectory(
        at: Self.directory, includingPropertiesForKeys: [.creationDateKey]
      ).map { url in
        Manifest.File(
          name: url.lastPathComponent,
          created: try? url.resourceValues(forKeys: [.creationDateKey]).creationDate)
      }
    } catch {
      log.record("offlineSweepFailed", error.localizedDescription)
      return nil
    }
  }

  /// Removes the audio files and kept tails the manifest proves are left over
  /// (`OfflineManifest.leftovers`, PendantKit, tested). Without a manifest read whole from disk
  /// nothing is touched, and the new manifest records the moment: no sweep ever removes a file
  /// made before it, whatever fails meanwhile.
  private func sweep(readFromDisk: Bool) {
    if !readFromDisk {
      manifest.keepFilesBefore = Date()
      // A failed save is written by the next one: until then the manifest on disk is still
      // missing or set aside, and nothing is swept anyway.
      save()
      countSetAside()
      if setAside.files > 0 {
        setAsideNews = true
        log.record(
          "offlineSweepSkipped",
          "no manifest read from disk: \(setAside.files) audio files kept apart")
      }
      return
    }
    guard let files = files() else { return }
    for name in Manifest.leftovers(files, manifest: manifest) {
      if let error = Self.removeFile(Self.directory.appending(path: name)) {
        log.record("offlineSweepFailed", "\(name): \(error)")
      } else {
        log.record("offlineSwept", name)
      }
    }
    countSetAside()
  }

  /// Counts the audio kept apart on the phone, for the Offline audio page.
  private func countSetAside() {
    guard let files = files() else { return }
    let names = Manifest.keptApart(files, manifest: manifest)
    let bytes = names.reduce(0) { total, name in
      let path = Self.directory.appending(path: name).path(percentEncoded: false)
      let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
      return total + size
    }
    setAside = (names.count, bytes)
  }

  /// The submissions the manifest knows, by conversation: the log takes back one it lost when
  /// the app died between the two saves of a confirmed piece.
  var namedSubmissions: [(conversation: UUID, submission: Submission)] {
    manifest.links.compactMap { link in link.submission.map { (link.conversation, $0) } }
  }

  /// Whether the server takes offline audio.
  var serverTakesOffline: Bool { serverInfo.supports(.offline) }

  /// Looks again: the ring was reported, the server introduced itself, recording stopped.
  func poke() {
    let removed = manifest.removed.count
    manifest.pruneRemoved(now: Date())
    if manifest.removed.count != removed { save() }
    purgeSpeechless()
    enforceBound()
    releaseTail()
    recoverRead()
    startReadIfDue()
    startUploads()
  }

  /// Recording started or stopped: a read gives way to the live audio unless the setting says.
  func recordingChanged(_ recording: Bool) {
    if recording, !capture.config.offlineReadWhileRecording, link.storageReading {
      link.stopStorageRead()
    } else {
      poke()
    }
  }

  /// Reads the memory now, whatever the conditions on recording: the button in the settings.
  func readNow() {
    startReadIfDue(force: true)
  }

  /// The user decided a piece the app could not judge.
  func decide(_ id: UUID, send: Bool) {
    guard let i = manifest.pieces.firstIndex(where: { $0.id == id }) else { return }
    if send {
      commit { $0.pieces[i].state = .pending }
      startUploads()
    } else {
      let piece = manifest.pieces[i]
      delete(piece, reason: "deleted by the user") {
        if piece.state == .speechless { $0.speechlessSeconds += piece.seconds }
      }
    }
  }

  /// Drops the oldest pieces while the audio on the phone passes `pendingAudioHours`
  /// (`PieceQueue.overflow`, PendantKit, tested): the bound on what waits for the server. The
  /// home warns before it is reached, as for the stream's queue.
  private func enforceBound() {
    let limit = capture.config.pendingAudioHours * 3600
    let over = Set(PieceQueue.overflow(manifest.pieces, limit: limit))
    guard !over.isEmpty else { return }
    for piece in manifest.pieces where over.contains(piece.id) {
      delete(
        piece, reason: "past \(Int(capture.config.pendingAudioHours)) h waiting on the phone"
      ) {
        $0.droppedSeconds += piece.seconds
        $0.lastDropped = Date()
      }
    }
  }

  /// Deletes the pieces without speech whose days on the phone are over.
  private func purgeSpeechless() {
    let days = capture.config.offlineSpeechlessDays
    let limit = Date().addingTimeInterval(-days * 86400)
    for piece in manifest.pieces
    where piece.state == .speechless && (piece.keptAt ?? .distantPast) < limit {
      delete(piece, reason: "no speech, kept \(Int(days)) days") {
        $0.speechlessSeconds += piece.seconds
      }
    }
  }

  // MARK: Reading

  /// The app stopped during a read: what reached the file is the only copy left, so it is cut
  /// into pieces before anything else. It waits for the pendant, whose id goes in the keys, and
  /// for its memory's info: where the memory ends decides whether the last piece of the read
  /// waits to go on in the next one, which this launch has not read yet.
  private func recoverRead() {
    guard let from = manifest.readingFrom, link.ready, link.storageSettled, !link.storageReading,
      activity == .idle, !planning, let info = link.ringInfo
    else { return }
    readStart = from
    readEnd = from
    lastWrite = info.writeSeq
    readEnded(complete: false)
  }

  private func startReadIfDue(force: Bool = false) {
    // A read whose bytes are in the read file and not yet in pieces: that file may be the only
    // copy of them, and a new read would truncate it. It is cut into pieces first.
    guard manifest.readingFrom == nil else {
      recoverRead()
      return
    }
    let config = capture.config
    guard link.ready, link.storageSettled, !link.storageReading, link.ringRead == nil,
      activity == .idle, !planning, config.offlinePolicy == .send, serverTakesOffline,
      let info = link.ringInfo
    else { return }
    guard force || !capture.controller.recording || config.offlineReadWhileRecording else {
      return
    }
    // The firmware reads only from its pointer on, and moves it every couple of seconds of a
    // read: the cursor may be a little ahead of it, never usefully behind.
    var start = info.readSeq
    if let cursor = manifest.cursor, cursor > start, cursor <= info.writeSeq { start = cursor }
    if let cursor = manifest.cursor, cursor < info.readSeq {
      log.record("offlineGap", "\(cursor)-\(info.readSeq - 1) left the memory unread")
    }
    guard info.writeSeq > start else {
      readFrom = nil
      flushCarry()
      return
    }
    let chunk = UInt64(max(1, config.offlineReadChunk / StoredPackets.packetSeconds))
    // The read in progress is on disk before the read file is made and before any byte of it:
    // the pendant frees what it sends, and a launch that dies mid-read finds the bytes of the
    // read file only through it. A read file made and then failed is an empty read, which the
    // recovery clears.
    guard
      commit({
        $0.cursor = start
        $0.readingFrom = start
      })
    else {
      log.record("offlineReadFailed", "the manifest could not be saved: no read")
      return
    }
    let path = Self.readURL.path(percentEncoded: false)
    guard FileManager.default.createFile(atPath: path, contents: nil),
      let file = FileHandle(forWritingAtPath: path)
    else {
      log.record("offlineReadFailed", "cannot create \(path)")
      return
    }
    readFile = file
    readStart = start
    readEnd = min(info.writeSeq, start + chunk)
    readBytes = 0
    if readFrom == nil { readFrom = start }
    lastWrite = info.writeSeq
    activity = progress()
    log.record("offlineRead", "from \(start) to \(readEnd), memory to \(info.writeSeq)")
    link.readStorage(from: start, count: UInt32(readEnd - start))
  }

  private func received(_ bytes: Data) {
    guard let file = readFile else { return }
    do {
      try file.write(contentsOf: bytes)
    } catch {
      // The phone is full or the file is gone: the rest of this read would be lost.
      log.record("offlineReadFailed", error.localizedDescription)
      readFile = nil
      link.stopStorageRead()
      return
    }
    readBytes += UInt64(bytes.count)
    activity = progress()
  }

  /// Packets read of those to read, from where this run of reads started.
  private func progress() -> Activity {
    let from = readFrom ?? readStart
    let done =
      readStart - from + min(readBytes / UInt64(StoredPackets.packetBytes), readEnd - readStart)
    return .reading(done: done, total: max(lastWrite, readEnd) - from)
  }

  private func readEnded(complete: Bool) {
    try? readFile?.close()
    readFile = nil
    let size = StoredPackets.packetBytes
    // A read file that is there and cannot be read is not an empty read: it stays, with the
    // read in the manifest, for the next try.
    let raw: Data
    do {
      raw = try Data(contentsOf: Self.readURL)
    } catch CocoaError.fileReadNoSuchFile {
      raw = Data()
    } catch {
      readFileFailed("read file: \(error.localizedDescription)")
      return
    }
    var carried: Data?
    if let carry = manifest.carry {
      do {
        carried = try Data(contentsOf: Self.carryURL(carry))
      } catch {
        readFileFailed("kept tail: \(error.localizedDescription)")
        return
      }
    }
    let read = UInt64(raw.count / size)
    log.record("offlineReadEnd", "\(complete ? "complete" : "cut short"), \(read) packets")
    // Whole packets only, so a tail kept for the next read joins it at a packet boundary.
    var data = Data(raw.prefix(Int(read) * size))
    var first = readStart
    var parts: [Part] = []
    var carriedConversation: UUID?
    if let carry = manifest.carry, let carried {
      if carry.from + UInt64(carried.count / size) == readStart {
        data = carried + data
        first = carry.from
        carriedConversation = carry.conversation
      } else {
        // The memory moved past the kept tail (a few packets lost): it closes on its own.
        parts.append(
          Part(data: carried, first: carry.from, holdTail: false, carried: carry.conversation))
      }
    }
    let cursor = complete ? max(readEnd, readStart + read) : readStart + read
    // With more memory to read, the last piece may go on in the next read: it waits here.
    parts.append(
      Part(data: data, first: first, holdTail: cursor < lastWrite, carried: carriedConversation))
    plan(parts, cursor: cursor, advance: read > 0)
  }

  /// Cuts the kept tail into pieces when the next read is not coming (`OfflinePlan.tailWaits`,
  /// PendantKit, tested): the policy changed, the server stopped taking the memory's audio, the
  /// memory has nothing more, or the pendant has been away for `offlineTailAwayHours`. A shorter
  /// absence keeps it: the pendant's memory holds its continuation. It wakes itself then.
  private func releaseTail() {
    guard manifest.carry != nil, link.ringRead == nil, !link.storageReading else { return }
    let limit = capture.config.offlineTailAwayHours * 3600
    let now = Date()
    let awaySince =
      link.ready
      ? nil
      : capture.away.windows.last(where: { $0.to == nil })?.from ?? link.lastSeen ?? launchedAt
    let more = link.ringInfo.map { $0.writeSeq > (manifest.cursor ?? $0.readSeq) }
    let waits = OfflinePlan.tailWaits(
      policy: capture.config.offlinePolicy, serverTakesOffline: serverTakesOffline,
      awayFor: awaySince.map { now.timeIntervalSince($0) }, awayLimit: limit,
      memoryHasMore: link.ready ? more : nil)
    tailTask?.cancel()
    guard waits else {
      flushCarry()
      return
    }
    guard let awaySince else { return }
    let due = awaySince.addingTimeInterval(limit)
    tailTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(max(1, due.timeIntervalSinceNow + 1)))
      guard !Task.isCancelled else { return }
      self?.releaseTail()
    }
  }

  /// The read file or the kept tail of the read in progress could not be read. It is tried
  /// again at the next look; after `offlineReadRetries` tries both are set aside, kept on the
  /// phone for a manual recovery, and the read is given up, so the reads of the pendant's
  /// memory go on instead of stopping for good. The user is told.
  private func readFileFailed(_ reason: String) {
    activity = .idle
    var giveUp = false
    commit { giveUp = $0.readFailed(limit: capture.config.offlineReadRetries) }
    log.record("offlineReadFailed", "\(reason), try \(manifest.readFailures)")
    guard giveUp else { return }
    var moved: [String] = []
    for url in [Self.readURL] + (manifest.carry.map { [Self.carryURL($0)] } ?? []) {
      guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
        continue
      }
      // A file that cannot be moved stays where the next read would overwrite it: the read is
      // not given up then.
      guard let aside = SavedFile.setAside(url) else {
        log.record("offlineReadFailed", "cannot set aside \(url.lastPathComponent)")
        return
      }
      moved.append(aside.lastPathComponent)
    }
    guard commit({ $0.giveUpRead() }) else { return }
    log.record("offlineReadSetAside", "given up, kept as \(moved.joined(separator: ", "))")
    countSetAside()
    setAsideNews = true
  }

  /// The tail kept for a next read that will not come: it is cut into pieces on its own.
  private func flushCarry() {
    guard let carry = manifest.carry, !planning, manifest.readingFrom == nil,
      let carried = try? Data(contentsOf: Self.carryURL(carry))
    else { return }
    plan(
      [Part(data: carried, first: carry.from, holdTail: false, carried: carry.conversation)],
      cursor: manifest.cursor ?? carry.from, advance: false)
  }

  /// Packets to cut into pieces: the bytes from `first`, whether to keep the last piece, and the
  /// conversation its first piece goes on in, when it starts with a tail cut for length.
  private struct Part: Sendable {
    let data: Data
    let first: UInt64
    let holdTail: Bool
    let carried: UUID?
  }

  /// A piece of a part, its conversation, whether it fills one already going (the one a
  /// disconnection cut, or the one it was cut from for its length), and its seconds of speech.
  private struct JudgedPiece: Sendable {
    let piece: OfflinePiece
    let conversation: UUID
    let fills: Bool
    let speech: SpeechCheck.Reading?
  }

  /// The pieces of a part, and the first packet of the kept tail with the conversation it goes
  /// on in.
  private typealias Judged = (pieces: [JudgedPiece], tail: UInt64?, tailConversation: UUID?)

  /// Cuts packets into pieces, checks them for speech off the main thread, then keeps on the
  /// phone what goes to the server, the tail held for the next read, and the new cursor.
  /// Until then the read file and the old tail stay on disk: a crash replays this from them.
  private func plan(_ parts: [Part], cursor: UInt64, advance: Bool) {
    planning = true
    let config = capture.config
    let away = capture.away
    let serverMax = serverInfo.offlineMaxSeconds
    // Whether the app was in the background while the classifier ran, for the log: on the
    // iPhone it could not tell for every piece of 1 December, and the background is a suspect.
    let stateBefore = Self.appState
    Task { [weak self] in
      let judged = await Task.detached(priority: .utility) {
        parts.map { Self.judge($0, away, config, serverMax) }
      }.value
      self?.keep(
        judged, parts: parts, cursor: cursor, advance: advance,
        app: "app \(stateBefore) to \(Self.appState)")
    }
  }

  private static var appState: String {
    switch UIApplication.shared.applicationState {
    case .active: "active"
    case .inactive: "inactive"
    case .background: "background"
    @unknown default: "unknown"
    }
  }

  /// The pieces of a read with their conversations and, for those that would go to the server,
  /// their seconds of speech; with `holdTail`, the last piece is left out and its first packet
  /// returned, with its conversation when it goes on from the piece before.
  nonisolated private static func judge(
    _ part: Part, _ away: AwayLog, _ config: Configuration, _ serverMax: Double?
  ) -> Judged {
    var pieces = OfflinePlan.pieces(
      StoredPackets.parse(part.data, firstSeq: part.first), away: away, config: config,
      serverMax: serverMax)
    var ids = OfflinePlan.conversations(of: pieces, carried: part.carried)
    func follows(_ i: Int) -> Bool { pieces[i].followsPrevious || (i == 0 && part.carried != nil) }
    var tail: UInt64?
    var tailConversation: UUID?
    if part.holdTail, let last = pieces.indices.last {
      tail = pieces[last].seqFirst
      tailConversation = follows(last) ? ids[last] : nil
      pieces.removeLast()
      ids.removeLast()
    }
    let judged = pieces.indices.map { i in
      let p = pieces[i]
      let cut: Bool =
        if case .send(let c, let id) = p.action { c != nil || id != nil } else { false }
      let speech =
        p.action == .discard || config.offlineMinSpeech == 0
        ? nil : SpeechCheck.reading(frames: p.frames, confidence: config.offlineSpeechConfidence)
      return JudgedPiece(piece: p, conversation: ids[i], fills: cut || follows(i), speech: speech)
    }
    return (judged, tail, tailConversation)
  }

  /// Keeps what a read gave: its pieces, its tail for the next read and the new cursor, in one
  /// save of the manifest. Only once that save is on disk do the read file and the old tail go,
  /// and does the pendant's memory move past what was read: until then they are the only copy.
  /// A save that fails leaves everything as it was, and the read is cut again at the next look
  /// (`recoverRead`).
  private func keep(
    _ judged: [Judged], parts: [Part], cursor: UInt64, advance: Bool, app: String
  ) {
    let before = manifest
    let oldCarry = manifest.carry
    var written: [URL] = []
    var kept = true
    do {
      for result in judged { written += try store(result.pieces, app: app) }
      manifest.carry = nil
      for (result, part) in zip(judged, parts) {
        guard let tail = result.tail else { continue }
        let tailData = Data(
          part.data.dropFirst(Int(tail - part.first) * StoredPackets.packetBytes))
        // A new file each time: the old tail stays valid until the manifest names the new one.
        let carry = Carry(
          from: tail, file: "carry-\(UUID().uuidString).bin",
          conversation: result.tailConversation)
        do {
          try tailData.write(to: Self.carryURL(carry), options: .atomic)
          written.append(Self.carryURL(carry))
          manifest.carry = carry
        } catch {
          // Not kept for the next read: cut it into pieces now rather than lose it.
          log.record("offlineSaveFailed", "tail: \(error.localizedDescription)")
          written += try store(
            Self.judge(
              Part(
                data: tailData, first: tail, holdTail: false, carried: result.tailConversation),
              capture.away, capture.config, serverInfo.offlineMaxSeconds
            ).pieces, app: "app \(Self.appState)")
        }
      }
      manifest.cursor = cursor
      manifest.readingFrom = nil
      manifest.readFailures = 0
      kept = save()
    } catch {
      log.record("offlineSaveFailed", "piece: \(error.localizedDescription)")
      kept = false
    }
    planning = false
    activity = .idle
    guard kept else {
      // The read file, the old tail and the pendant's memory are untouched: the files written
      // for this try go, and the read is cut again from the read file at the next look.
      manifest = before
      for url in written { _ = Self.removeFile(url) }
      log.record("offlineKeepFailed", "the read stays on the phone for the next try")
      return
    }
    if let error = Self.removeFile(Self.readURL) {
      log.record("offlineDeleteFailed", "read file: \(error)")
    }
    if let old = oldCarry, let error = Self.removeFile(Self.carryURL(old)) {
      log.record("offlineDeleteFailed", "old tail: \(error)")
    }
    // Everything read is now on the phone or judged: the memory may overwrite it. A cursor at
    // or behind the firmware's pointer has nothing to free, and the firmware would refuse it.
    if advance, link.ready, cursor > link.ringInfo?.readSeq ?? 0 { link.advanceStorage(to: cursor) }
    enforceBound()
    // A tail kept for a read that is not coming is cut now; one waiting for the pendant to come
    // back sets its wake.
    releaseTail()
    startUploads()
    // Nothing to send (all silence or kept as the tail): the next read starts here.
    if uploadTask == nil { startReadIfDue() }
  }

  /// Adds the pieces that go to the server or to the user to the manifest in memory, each with
  /// its conversation, and their Ogg files to disk; counts those recorded in pause and those of
  /// a conversation the user removed. One without speech is sent unless the configuration holds
  /// it, and never held when it fills a conversation (DECISIONS 2026-12-01, "Speech check on
  /// offline audio"). Throws when an Ogg file cannot be written: the caller keeps the read.
  /// Returns the files written.
  private func store(_ pieces: [JudgedPiece], app: String) throws -> [URL] {
    let config = capture.config
    let device = link.pendantID ?? "pendant"
    var written: [URL] = []
    for judged in pieces {
      let p = judged.piece
      let speech = judged.speech
      let continuesID: String? = if case .send(let c, _) = p.action { c } else { nil }
      // A piece recorded while a live conversation was cut, or going on from one cut only for
      // its length, is part of a real conversation: the filter is for junk ones, not for its
      // seconds.
      let fills = judged.fills
      let silent = speech.map { $0.judged && $0.seconds < config.offlineMinSpeech } ?? false
      let hold = silent && config.offlineSpeechless == .hold && !fills
      if let speech {
        let outcome =
          !silent
          ? "" : hold ? ", held" : fills ? ", sent: it fills a conversation" : ", sent anyway"
        log.record(
          "offlineSpeech", "\(p.seqFirst)-\(p.seqLast), \(speech.summary), \(app)\(outcome)")
      }
      if hold, config.offlineSpeechlessDays == 0 {
        manifest.speechlessSeconds += p.seconds
        log.record("offlineDeleted", "\(p.seqFirst)-\(p.seqLast), no speech")
        continue
      }
      if p.action != .discard, manifest.isRemoved(judged.conversation) {
        log.record("offlineDeleted", "\(p.seqFirst)-\(p.seqLast), its conversation was removed")
        continue
      }
      switch p.action {
      case .discard:
        manifest.deletedSeconds += p.seconds
        manifest.lastDeleted = Date()
        log.record("offlineDeleted", "\(p.seqFirst)-\(p.seqLast), recorded in pause")
      case .send, .ask:
        let piece = Piece(
          id: UUID(),
          key: "\(device):\(Int(p.startedAt.timeIntervalSince1970)):\(p.seqFirst)-\(p.seqLast)",
          seqFirst: p.seqFirst, seqLast: p.seqLast, startedAt: p.startedAt, endedAt: p.endedAt,
          seconds: p.seconds,
          spans: p.spans.map { Piece.Span(at: $0.at, frames: $0.frames.count) },
          conversation: judged.conversation, origin: .offline, continues: continuesID,
          state: hold ? .speechless : p.action == .ask ? .asking : .pending, attempts: 0,
          keptAt: hold ? Date() : nil)
        try OggOpus.file(frames: p.frames).write(to: audioURL(piece.id), options: .atomic)
        written.append(audioURL(piece.id))
        manifest.pieces.append(piece)
      }
    }
    return written
  }

  // MARK: Uploading

  /// Sends what is due now, unless an upload is already running.
  func startUploads() {
    guard uploadTask == nil, serverTakesOffline, nextUpload() != nil else {
      scheduleWake()
      return
    }
    retryTask?.cancel()
    retryTask = nil
    uploadTask = Task { [weak self] in
      await self?.uploadAll()
      self?.uploadTask = nil
      self?.scheduleWake()
      // A long memory is read in chunks: the next one waits for this one's pieces.
      self?.startReadIfDue()
    }
  }

  /// The piece to send now and what it carries (`PieceQueue`, PendantKit, tested).
  private func nextUpload() -> PieceUpload? {
    let going = Set(capture.going.keys)
    return PieceQueue.next(
      manifest.sendable,
      targets: manifest.targets(capture.conversations.targets(going: going)),
      serverPieces: serverInfo.supports(.pieces))
  }

  /// Sends the pieces one at a time, in the order the queue decides, until none is due or one
  /// fails: pieces kept meanwhile join the run.
  private func uploadAll() async {
    // Audio time of the memory sent in this run, as the download shows it.
    var sentMemory: Double = 0
    while !Task.isCancelled, serverTakesOffline, let next = nextUpload(),
      let piece = manifest.pieces.first(where: { $0.id == next.piece })
    {
      let waiting = manifest.pieces.filter { $0.state == .pending && $0.origin == .offline }
        .reduce(0) { $0 + $1.seconds }
      if waiting > 0 { activity = .sending(done: sentMemory, total: sentMemory + waiting) }
      let task = Task { await self.upload(piece, next) }
      inFlight = (piece.conversation, task)
      let sent = await task.value
      inFlight = nil
      guard sent else { break }
      if piece.origin == .offline { sentMemory += piece.seconds }
    }
    if case .sending = activity { activity = .idle }
  }

  /// Wakes the queue when a conversation still going stops going by itself: a recording cut by
  /// a disconnection that did not resume within the grace. Its last piece, held so far, closes
  /// it then.
  private func scheduleWake() {
    wakeTask?.cancel()
    let now = Date()
    let held = Set(manifest.pieces.filter { $0.state == .pending }.compactMap(\.conversation))
    guard
      let until = capture.going.filter({ held.contains($0.key) && $0.value > now })
        .map(\.value).min(), until < .distantFuture
    else { return }
    wakeTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow + 1))
      guard !Task.isCancelled else { return }
      self?.startUploads()
    }
  }

  /// Tries again after a failed upload, waiting longer each time up to the configured ceiling.
  private func retryLater(after seconds: Double? = nil) {
    retryTask?.cancel()
    let delay =
      seconds
      ?? reconnectDelay(attempt: failures, maximum: capture.config.reconnectMaxDelay)
    failures += 1
    retryTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      self?.retryTask = nil
      self?.startUploads()
    }
  }

  /// Sends one piece; false when it failed and the rest should wait.
  private func upload(_ piece: Piece, _ decision: PieceUpload) async -> Bool {
    guard let credentials = Credentials.load(), let base = credentials.httpBase,
      let url = URL(
        string: serverInfo.offlineURL ?? ServerInfo.defaultOfflinePath, relativeTo: base)?
        .absoluteURL
    else {
      fail(piece, String(localized: "No server set up."))
      return false
    }
    let audio: Data
    do {
      audio = try Data(contentsOf: audioURL(piece.id))
    } catch {
      // Its audio is gone from the phone: sending it again cannot work.
      log.record("offlineAudioMissing", "\(piece.key), \(error.localizedDescription)")
      reject(piece, String(localized: "Its audio is no longer on the phone."))
      return true
    }
    // What it carries is on disk before it leaves: if the answer is lost, the same key goes
    // again with the same metadata, and a deletion knows to ask about it.
    if piece.sent == nil {
      let sent = Piece.Sent(continues: decision.continues, more: decision.more)
      guard
        commit({ m in
          if let i = m.pieces.firstIndex(where: { $0.id == piece.id }) { m.pieces[i].sent = sent }
        })
      else {
        problem = String(localized: "The phone can’t save its list of pieces.")
        retryLater()
        return false
      }
    }
    let boundary = "pendant-\(piece.id.uuidString)"
    var request = credentials.get(url, timeout: Self.timeout)
    request.httpMethod = "POST"
    request.setValue(piece.key, forHTTPHeaderField: "Idempotency-Key")
    request.setValue(
      "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.httpBody = Self.body(
      piece, continues: decision.continues, more: decision.more, audio: audio,
      boundary: boundary, device: link.pendantID, language: capture.config.language)
    do {
      // A redirect is not followed: it is an answer to retry, never a confirmation.
      let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      log.record(
        "offlineUpload",
        "\(piece.key), HTTP \(status)"
          + (decision.more.map { ", more \($0)" } ?? "")
          + (decision.continues.map { ", continues \($0)" } ?? ""))
      let answer = PieceAnswer(status: status == 0 ? nil : status, body: data)
      // Only an answer of the protocol, also a refusal, is the server there: a proxy's error
      // page, a redirect or a login page is not.
      if answer.isFromServer {
        health.reached()
      } else {
        let outcome: ServerProbeOutcome =
          status == 200 || status == 201
          ? .protocolMismatch : ServerProbeOutcome.classify(httpStatus: status == 0 ? nil : status)
        health.failed(
          outcome, audioWaits: true, keptFor: capture.config.pendingAudioHours * 3600)
      }
      switch answer {
      case .accepted(let submission, let continued):
        guard received((submission, continued), for: piece) else {
          retryLater()
          return false
        }
        return true
      case .busy:
        // The server is still working on the same key: ask again when it says.
        let wait =
          (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
          .flatMap(Double.init) ?? capture.config.reconnectMaxDelay
        problem = String(localized: "The server is still working on this piece.")
        retryLater(after: wait)
        return false
      case .refused:
        // It would refuse it again: kept for the user to send again or delete, and the rest
        // goes on.
        reject(
          piece,
          Self.reason(data)
            ?? String(localized: "The server refused this piece (\(status))."))
        return true
      case .retry:
        fail(
          piece,
          status == 401 || status == 403
            ? String(localized: "The server rejected the token.")
            : status == 200 || status == 201
              ? String(localized: "The server’s answer names no conversation.")
              : String(localized: "The server answered with an error (\(status))."))
        retryLater()
        return false
      }
    } catch {
      log.record("offlineUpload", "\(piece.key), \(error.localizedDescription)")
      health.failed(
        .unreachable, audioWaits: true, keptFor: capture.config.pendingAudioHours * 3600)
      fail(piece, String(localized: "The server isn’t responding."))
      retryLater()
      return false
    }
  }

  /// The server took a piece: its conversation takes its submission, or a conversation of the
  /// memory is made of it (`ConversationLog.confirmed`, PendantKit, tested). False when the
  /// manifest could not be saved: the piece stays, and goes again with the same key.
  ///
  /// The writes go in an order where every state between them is recoverable:
  /// 1. The manifest, without the piece and with its conversation's submission, in one save. A
  ///    death before it sends the piece again, and the server answers as the first time.
  /// 2. The conversation log. A death before it leaves the log without the submission: the
  ///    next launch takes it back from the manifest (`namedSubmissions`), and the next piece
  ///    continues it anyway, since the queue reads the manifest's first.
  /// 3. The audio file. A death before it leaves a file no manifest names: the next launch
  ///    sweeps it.
  private func received(
    _ answer: (submission: Submission?, continued: Bool), for piece: Piece
  ) -> Bool {
    let saved = commit {
      $0.pieces.removeAll { $0.id == piece.id }
      if let c = piece.conversation, let submission = answer.submission {
        $0.named(c, submission, at: Date())
      }
      $0.lastSync = Date()
    }
    guard saved else {
      problem = String(localized: "The phone can’t save its list of pieces.")
      return false
    }
    failures = 0
    problem = nil
    // Removed from the phone: the user wants nothing more of that conversation shown here.
    if manifest.isHidden(piece.conversation) {
      log.record("offlineSentRemoved", piece.key)
    } else {
      capture.confirmPiece(
        piece, submission: answer.submission, continued: answer.continued,
        delivered: piece.conversation.map { id in !hasPieces(of: id) } ?? true)
    }
    if let id = piece.conversation, manifest.removal(id) == .deleteWhenSent,
      !hasPendingPieces(of: id)
    {
      onDeleteDue?(id)
    }
    if let error = Self.removeFile(audioURL(piece.id)) {
      log.record("offlineDeleteFailed", "\(piece.key), \(error)")
    }
    return true
  }

  /// Keeps a closed segment of a live conversation as a piece in the queue, after the pieces
  /// already there; true when it is kept, or not wanted (its conversation was removed), or
  /// already kept by an earlier close of the same segment.
  func keepLive(_ header: LiveSegment.Header, frames: [TimedFrame]) -> Bool {
    if manifest.isRemoved(header.conversation) {
      log.record("liveDeleted", "\(header.conversation.uuidString) #\(header.index), removed")
      return true
    }
    if manifest.pieces.contains(where: { $0.id == header.piece }) { return true }
    guard
      let p = LiveSegment.piece(
        header, frames: frames, notBefore: manifest.link(header.conversation)?.lastEnd)
    else { return true }
    let piece = Piece(
      id: header.piece, key: LiveSegment.key(device: link.pendantID ?? "pendant", header: header),
      seqFirst: p.seqFirst, seqLast: p.seqLast, startedAt: p.startedAt, endedAt: p.endedAt,
      seconds: p.seconds, spans: p.spans.map { Piece.Span(at: $0.at, frames: $0.frames.count) },
      conversation: header.conversation, origin: .live, state: .pending)
    do {
      try OggOpus.file(frames: p.frames).write(to: audioURL(piece.id), options: .atomic)
    } catch {
      log.record("offlineSaveFailed", "\(piece.key), \(error.localizedDescription)")
      return false
    }
    // The piece and where the conversation's next one starts, in one save: a key is never
    // used twice, and the segment file goes only once this is on disk.
    let saved = commit {
      $0.pieces.append(piece)
      $0.used(header, frames: frames.count, end: piece.endedAt, at: Date())
    }
    guard saved else {
      _ = Self.removeFile(audioURL(piece.id))
      return false
    }
    enforceBound()
    log.record("livePiece", "\(piece.key), \(String(format: "%.1f", piece.seconds)) s")
    startUploads()
    return true
  }

  /// The header of the next segment of a live conversation, after what the manifest knows of
  /// it and after `opened`, a segment of it with `frames` frames this launch has not kept yet.
  func nextSegment(
    of conversation: UUID, after opened: LiveSegment.Header?, frames: Int
  ) -> LiveSegment.Header {
    manifest.nextSegment(of: conversation, after: opened, frames: frames)
  }

  /// Records that a segment of a live conversation opened: its index is spent, on disk, before
  /// its file exists. False when the manifest could not be saved.
  func spend(_ header: LiveSegment.Header) -> Bool {
    commit { $0.used(header, frames: 0, end: nil, at: Date()) }
  }

  /// Whether pieces of a conversation still wait to go to the server.
  func hasPendingPieces(of conversation: UUID) -> Bool {
    manifest.pieces.contains { $0.conversation == conversation && $0.state == .pending }
  }

  /// Whether pieces of a conversation still wait on the phone, to send or to decide.
  func hasPieces(of conversation: UUID) -> Bool {
    manifest.pieces.contains { $0.conversation == conversation }
  }

  private func fail(_ piece: Piece, _ reason: String) {
    problem = reason
    if let i = manifest.pieces.firstIndex(where: { $0.id == piece.id }) {
      manifest.pieces[i].attempts += 1
      manifest.pieces[i].lastError = reason
    }
    save()
  }

  /// The server will not take a piece: it stays on the phone for the user to send again or
  /// delete. A conversation to delete once its pieces are on the server does not wait for it.
  private func reject(_ piece: Piece, _ reason: String) {
    guard let i = manifest.pieces.firstIndex(where: { $0.id == piece.id }) else { return }
    manifest.pieces[i].state = .rejected
    manifest.pieces[i].lastError = reason
    // A refused key is free again: sent again, it carries what is right then.
    manifest.pieces[i].sent = nil
    log.record("offlineRejected", "\(piece.key), \(reason)")
    save()
    if let id = piece.conversation, manifest.removal(id) == .deleteWhenSent,
      !hasPendingPieces(of: id)
    {
      onDeleteDue?(id)
    }
  }

  /// Deletes a piece the user gave up on.
  func discard(_ id: UUID) {
    guard let piece = manifest.pieces.first(where: { $0.id == id }) else { return }
    delete(piece, reason: "deleted by the user")
  }

  // MARK: Removing

  /// The user removed a conversation from this phone only: its pieces still go to the server,
  /// since the user did not ask for its audio to go, and nothing of it shows here again.
  @discardableResult
  func removeFromPhone(_ id: UUID) -> Bool {
    let saved = commit { $0.mark(id, .phoneOnly, at: Date()) }
    log.record("offlineConversationRemoved", "\(id.uuidString), from the phone, its pieces go on")
    return saved
  }

  /// A deletion on the server starts: the conversation's pieces stop going, and once the piece
  /// of it on its way, if any, has its answer, the server has all it will get of it before the
  /// deletion. False when this could not be saved: nothing is deleted then.
  func startDeleting(_ id: UUID) async -> Bool {
    guard commit({ $0.mark(id, .deleting, at: Date()) }) else { return false }
    if let flight = inFlight, flight.conversation == id { _ = await flight.task.value }
    return true
  }

  /// What the server has of a conversation whose submission the phone never got.
  enum Asked {
    /// The server named its submission.
    case named(Submission)
    /// Nothing of it is there: no piece was ever sent, or the one sent was refused.
    case nothing
    /// The server could not be asked.
    case unknown
  }

  /// Finds out whether the server has a conversation the phone has no submission for: a piece
  /// of it that was sent and got no answer the app acted on goes again with the same key, and
  /// the server answers as the first time (docs/PROTOCOL.md, `offline`).
  func ask(_ id: UUID) async -> Asked {
    if let named = submission(of: id) { return .named(named) }
    guard let piece = manifest.attempted(id), let sent = piece.sent else { return .nothing }
    log.record("offlineAsk", "\(piece.key), before deleting its conversation")
    _ = await upload(
      piece, PieceUpload(piece: piece.id, continues: sent.continues, more: sent.more))
    if let named = submission(of: id) { return .named(named) }
    if manifest.pieces.first(where: { $0.id == piece.id })?.state == .rejected {
      return manifest.attempted(id) == nil ? .nothing : await ask(id)
    }
    return .unknown
  }

  /// Whether a piece of a conversation was sent and its answer never came.
  func wasSent(_ id: UUID) -> Bool { manifest.attempted(id) != nil }

  /// The submission the manifest knows for a conversation.
  func submission(of id: UUID) -> Submission? {
    manifest.link(id)?.submission
  }

  /// The deletion on the server went through, or the server has nothing of the conversation:
  /// its pieces go, files too, and later ones are refused.
  func deleted(_ id: UUID) {
    var gone: [Piece] = []
    guard commit({ gone = $0.remove(conversation: id, at: Date()) }) else {
      log.record("offlineDeleteFailed", "\(id.uuidString): the manifest could not be saved")
      return
    }
    for piece in gone {
      if let error = Self.removeFile(audioURL(piece.id)) {
        log.record("offlineDeleteFailed", "\(piece.key), \(error)")
      }
    }
    log.record("offlineConversationRemoved", "\(id.uuidString), \(gone.count) pieces deleted")
  }

  /// The server holds the conversation open until its last piece arrives: the pieces go, and
  /// the deletion follows them (`onDeleteDue`).
  func deleteWhenSent(_ id: UUID) {
    commit { $0.mark(id, .deleteWhenSent, at: Date()) }
    log.record("offlineDeleteLater", "\(id.uuidString), once its pieces are on the server")
    startUploads()
  }

  /// The deletion on the server did not go through: the conversation is as it was, and its
  /// pieces go again.
  func deletionFailed(_ id: UUID) {
    commit { $0.unmark(id) }
    startUploads()
  }

  /// The deletions on the server still to do, and whether each waits for its pieces.
  var deletionsDue: [(conversation: UUID, afterPieces: Bool)] {
    manifest.deletionsDue.map { ($0.conversation, $0.how == .deleteWhenSent) }
  }

  /// The reason in an error answer, `{"error": {"message": …}}`.
  static func reason(_ data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let error = object["error"] as? [String: Any]
    else { return nil }
    return error["message"] as? String
  }

  /// Deletes a piece, with `also` changed in the same save: its file goes only once the
  /// manifest without it is on disk.
  private func delete(
    _ piece: Piece, reason: String, also: (inout Manifest) -> Void = { _ in }
  ) {
    guard
      commit({
        $0.pieces.removeAll { $0.id == piece.id }
        also(&$0)
      })
    else {
      log.record("offlineDeleteFailed", "\(piece.key): the manifest could not be saved")
      return
    }
    if let error = Self.removeFile(audioURL(piece.id)) {
      log.record("offlineDeleteFailed", "\(piece.key), \(error)")
    }
    log.record("offlineDeleted", "\(piece.key), \(reason)")
  }

  /// Removes a file; the error, when there is one other than the file being already gone.
  private static func removeFile(_ url: URL) -> String? {
    do {
      try FileManager.default.removeItem(at: url)
      return nil
    } catch CocoaError.fileNoSuchFile {
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  /// The multipart body: the metadata as JSON, then the Ogg Opus audio. `more` is left out when
  /// nil, for a server without `pieces`.
  static func body(
    _ piece: Piece, continues: String?, more: Bool?, audio: Data, boundary: String,
    device: String?, language: String
  ) -> Data {
    let iso = ISO8601DateFormatter()
    // Live pieces carry the milliseconds of their frames. A piece of the memory keeps whole
    // seconds, as it was always sent: a piece sent again with the same key must carry the
    // same metadata, or the server refuses it.
    if piece.origin == .live {
      iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }
    var meta: [String: Any] = [
      "device": device ?? "pendant",
      "seq_first": piece.seqFirst,
      "seq_last": piece.seqLast,
      "started_at": iso.string(from: piece.startedAt),
      "ended_at": iso.string(from: piece.endedAt),
      "spans": piece.spans.map { ["at": iso.string(from: $0.at), "frames": $0.frames] },
      "continues": continues ?? NSNull(),
    ]
    if let more { meta["more"] = more }
    meta["language"] = language.isEmpty ? NSNull() : language
    let json = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])) ?? Data()
    var body = Data()
    func part(_ name: String, filename: String? = nil, type: String, _ content: Data) {
      body.append(Data("--\(boundary)\r\n".utf8))
      let file = filename.map { "; filename=\"\($0)\"" } ?? ""
      body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\(file)\r\n".utf8))
      body.append(Data("Content-Type: \(type)\r\n\r\n".utf8))
      body.append(content)
      body.append(Data("\r\n".utf8))
    }
    part("metadata", type: "application/json", json)
    part("audio", filename: "piece.ogg", type: "audio/ogg", audio)
    body.append(Data("--\(boundary)--\r\n".utf8))
    return body
  }

  private func audioURL(_ id: UUID) -> URL {
    Self.directory.appending(path: "\(id.uuidString).ogg")
  }

  /// Writes the manifest; false when it could not, and the file on disk is the one before.
  @discardableResult
  private func save() -> Bool {
    do {
      try JSONEncoder().encode(manifest).write(to: Self.manifestURL, options: .atomic)
      return true
    } catch {
      log.record("offlineManifestFailed", error.localizedDescription)
      return false
    }
  }

  /// Applies a change to the manifest only once it is on disk: when it cannot be written, the
  /// manifest in memory stays the one on disk, and the caller deletes nothing. Every change
  /// after which a copy of the audio goes (a file, the pendant's memory) comes through here.
  @discardableResult
  private func commit(_ change: (inout Manifest) -> Void) -> Bool {
    let before = manifest
    change(&manifest)
    guard save() else {
      manifest = before
      storageFailing = true
      return false
    }
    storageFailing = false
    return true
  }
}

/// Keeps an upload from following a redirect: the protocol takes a redirect as an answer to
/// retry, and a followed one could end on a page that answers 200 (docs/PROTOCOL.md,
/// `offline`).
final class NoRedirects: NSObject, URLSessionTaskDelegate {
  static let shared = NoRedirects()

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
