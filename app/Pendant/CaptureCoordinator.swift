import Foundation
import Observation
import PendantKit

/// Connects the pendant to the server: audio frames into the uplink, gestures into the
/// recording state machine, its effects into streams, vibrations, bookmarks and saved state.
///
/// The decisions live in `CaptureController` (PendantKit, tested); this type carries them out,
/// keeps the conversation log, measures the level for the display and drives the LED.
@MainActor @Observable
final class CaptureCoordinator {
  private(set) var controller: CaptureController
  private(set) var droppedFrames = 0
  /// The conversations seen by this phone, saved on disk.
  private(set) var conversations: ConversationLog
  /// What the app was doing each time the pendant went away: it decides the offline audio.
  private(set) var away: AwayLog
  /// Called when recording starts or stops.
  var onRecordingChanged: ((Bool) -> Void)?
  /// Called when an submission was announced or a conversation closed: a read may be due.
  var onSubmissionsChanged: (() -> Void)?
  /// Called when a conversation closed or was cut: the last piece it held may go now.
  var onConversationClosed: (() -> Void)?
  /// Called when the pendant connected or went.
  var onDeviceReadyChanged: ((Bool) -> Void)?
  /// The input level in dBFS, measured only while `meterEnabled`.
  private(set) var level: Double = LevelMeter.floor
  /// Since when the recording is paused.
  private(set) var pausedSince: Date?
  /// Measure the level: on while the screen shows it, off in the background to save work.
  var meterEnabled = false {
    didSet { if !meterEnabled { level = LevelMeter.floor } }
  }

  var config: Configuration {
    didSet {
      uplink.config = config
      live.config = config
      if !config.transcripts, conversations.forgetTranscripts() { save() }
      if config.transcripts != oldValue.transcripts { onSubmissionsChanged?() }
      link.config = config
      applyLed()
      applyAudioWanted()
      if config.notifyIdle != oldValue.notifyIdle
        || IdleSchedule(config: config) != IdleSchedule(config: oldValue)
      {
        armIdleWarning()
      }
    }
  }

  let uplink: StreamUplink
  /// Writes the audio of a conversation in pieces to segment files on the phone.
  let live: LiveRecorder
  /// How a conversation that starts now travels: in pieces when the server's last `Hello`
  /// declares them. A conversation keeps its way to the end, also when it resumes.
  var transportForNew: () -> Conversation.Transport = { .stream }
  /// Whether pieces of a conversation still wait on the phone.
  var piecesWaiting: (UUID) -> Bool = { _ in false }
  private let link: DeviceLink
  private let log: ProbeLog
  private let notifier: Notifier
  private var assembler = OpusFrameAssembler()
  private var meterDecoder: OpusDecoder?
  private var meterPCM = Data()
  private var lastMeter = Date.distantPast
  private var idleTask: Task<Void, Never>?
  /// The warnings stopped from the notification, until the pendant connects again.
  private var idleSnoozed = false

  private static let pausedKey = "pendant.paused"
  private static let pausedSinceKey = "pendant.pausedSince"
  private static let lastAudioKey = "pendant.lastAudioAt"
  private var lastAudioSaved = Date.distantPast
  /// Seconds between two saves of the last audio time: the precision of a cut conversation's end.
  private static let lastAudioEvery: Double = 10
  private static let logFile: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appending(path: "conversations.json")
  }()
  private static let awayFile: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return dir.appending(path: "away.json")
  }()
  /// Seconds between two level readings: about six a second.
  private static let meterInterval = 0.16

  init(
    link: DeviceLink, config: Configuration, log: ProbeLog, notifier: Notifier,
    health: ServerHealth
  ) {
    self.link = link
    self.config = config
    self.log = log
    self.notifier = notifier
    let paused = UserDefaults.standard.bool(forKey: Self.pausedKey)
    // Not paused at launch means iOS ended the app while it recorded: the recording was cut at
    // the last audio seen, and resumes if the pendant is back within the grace.
    self.controller = CaptureController(
      paused: paused, cutAt: UserDefaults.standard.object(forKey: Self.lastAudioKey) as? Date)
    self.pausedSince =
      paused ? UserDefaults.standard.object(forKey: Self.pausedSinceKey) as? Date ?? Date() : nil
    var saved = log.loadState(ConversationLog.self, from: Self.logFile, or: ConversationLog())
    // A conversation still live at launch was cut by the end of the app, not closed: it ends at
    // the last audio seen, which `audio` saves every few seconds.
    if let live = saved.live {
      let last = UserDefaults.standard.object(forKey: Self.lastAudioKey) as? Date ?? live.start
      saved.end(at: max(last, live.start), status: .interrupted)
    }
    saved.prune(now: Date())
    self.conversations = saved
    var away = log.loadState(AwayLog.self, from: Self.awayFile, or: AwayLog())
    away.prune(now: Date())
    self.away = away
    self.uplink = StreamUplink(config: config, log: log, health: health)
    self.live = LiveRecorder(config: config, log: log)
    uplink.onDrained = { [weak self] in self?.markQueuedAsSent() }
    uplink.onSubmission = { [weak self] id, url, expiresAt in
      self?.submissionAnnounced(id, url: url, expiresAt: expiresAt)
    }
    link.onReadyChanged = { [weak self] ready in self?.deviceReadyChanged(ready) }
    link.onButton = { [weak self] event in self?.button(event) }
    link.onAudio = { [weak self] packet, maxPiece in self?.audio(packet, maxPiece: maxPiece) }
    link.onSettingsAvailable = { [weak self] in self?.applyLed() }
    link.onChargingChanged = { [weak self] _ in self?.armIdleWarning() }
    if controller.paused { log.record("capture", "starting paused") }
    applyAudioWanted()
  }

  /// Pauses or resumes, from the screen or a system control.
  func setPaused(_ paused: Bool) {
    apply(controller.setPaused(paused, config: config))
    // A paused pendant is expected to be silent: no point warning that it went away.
    if paused { notifier.cancel(.pendantDisconnected) }
  }

  /// Marks this moment, from a system control.
  func bookmark() {
    apply(controller.bookmark(config: config))
  }

  /// Replaces the submission of a conversation after a read of the server.
  func setSubmission(_ submission: Submission, of id: UUID) {
    conversations.setSubmission(submission, of: id)
    save()
  }

  /// A piece the server confirmed: its conversation takes the submission, or one of the memory
  /// is made of it; with `delivered`, the last audio of its conversation is on the server.
  func confirmPiece(
    _ piece: OfflineManifest.Piece, submission: Submission?, continued: Bool, delivered: Bool
  ) {
    var changed = conversations.confirmed(
      conversation: piece.conversation, origin: piece.origin, start: piece.startedAt,
      end: piece.endedAt, seconds: piece.seconds, submission: submission, continued: continued)
    if delivered, let id = piece.conversation, conversations.conversation(id)?.status == .queued {
      conversations.delivered(id)
      changed = true
    }
    if !changed {
      log.record("pieceUnplaced", "\(piece.key): no conversation took it")
      return
    }
    save()
    onSubmissionsChanged?()
  }

  /// Gives back to the conversations known by their pieces the submissions the manifest has
  /// and the log lost.
  func relink(_ named: [(conversation: UUID, submission: Submission)]) {
    var changed = false
    for (id, submission) in named where conversations.relink(id, submission) {
      log.record("conversationRelinked", "\(id.uuidString) to \(submission.id)")
      changed = true
    }
    if changed { save() }
  }

  /// The conversations still going, with until when: the live one for as long as it lasts
  /// (`distantFuture`), and one cut by a disconnection until its resume grace ends
  /// (`CaptureController.resumesUntil`). Their last piece waits for more of them.
  var going: [UUID: Date] {
    var out: [UUID: Date] = [:]
    if let live = conversations.live { out[live.id] = .distantFuture }
    if let until = controller.resumesUntil(config: config), until > Date(),
      let cut = conversations.cut
    {
      out[cut.id] = until
    }
    return out
  }

  private func saveAway() {
    do {
      try JSONEncoder().encode(away).write(to: Self.awayFile, options: .atomic)
    } catch {
      log.record("awaySaveFailed", error.localizedDescription)
    }
  }

  /// Removes a closed conversation from this phone.
  func removeConversation(_ id: UUID) {
    guard conversations.remove(id) else { return }
    save()
    log.record("conversationRemoved", id.uuidString)
  }

  private func submissionAnnounced(_ id: String, url: String?, expiresAt: Date?) {
    guard conversations.attach(submissionID: id, url: url, expiresAt: expiresAt) else { return }
    save()
    onSubmissionsChanged?()
  }

  /// Stops the warnings of a pendant on without recording until it connects again.
  func snoozeIdleWarning() {
    idleSnoozed = true
    cancelIdleWarning()
    log.record("idle", "snoozed until the next connection")
  }

  /// Warns when the pendant stays connected without recording, from now, and again at each
  /// repetition of the schedule.
  ///
  /// Each notification is scheduled ahead, so it arrives even if iOS suspends the app; the
  /// vibration and the next notification need the app awake, which the audio of a connected
  /// pendant keeps it, paused or not.
  private func armIdleWarning() {
    cancelIdleWarning()
    // On the charger the pendant is neither draining nor in a pocket: no warning, and the
    // count starts again when it comes off.
    guard config.notifyIdle, !idleSnoozed, link.ready, link.charging != true,
      !controller.recording
    else { return }
    let schedule = IdleSchedule(config: config)
    let start = Date()
    scheduleIdleNotification(schedule, index: 0, from: start)
    idleTask = Task { [weak self] in
      var index = 0
      while let offset = schedule.offset(of: index) {
        try? await Task.sleep(for: .seconds(start.addingTimeInterval(offset).timeIntervalSinceNow))
        guard !Task.isCancelled, let self, self.link.ready, self.link.charging != true,
          !self.controller.recording
        else {
          return
        }
        if schedule.vibrates(index) { self.link.vibrate(.long) }
        self.log.record("idle", "on for \(DurationFormat.words(offset)) without recording")
        index += 1
        self.scheduleIdleNotification(schedule, index: index, from: start)
      }
    }
  }

  private func scheduleIdleNotification(_ schedule: IdleSchedule, index: Int, from start: Date) {
    guard let offset = schedule.offset(of: index) else { return }
    notifier.schedule(
      .pendantIdle, after: start.addingTimeInterval(offset).timeIntervalSinceNow,
      title: String(
        localized: "The pendant has been on for \(DurationFormat.words(offset)) without recording"),
      body: String(localized: "Hold it for 3 seconds to turn it off, or double-tap it to record."))
  }

  private func cancelIdleWarning() {
    idleTask?.cancel()
    idleTask = nil
    notifier.cancel(.pendantIdle)
  }

  private func save() {
    do {
      try JSONEncoder().encode(conversations).write(to: Self.logFile, options: .atomic)
    } catch {
      log.record("conversationsSaveFailed", error.localizedDescription)
    }
  }

  /// Takes the pendant's audio unless paused with `stopAudioInPause` on.
  private func applyAudioWanted() {
    link.audioWanted = !(config.stopAudioInPause && controller.paused)
  }

  private func deviceReadyChanged(_ ready: Bool) {
    assembler.reset()
    // What the app was doing when the pendant left decides the audio it records meanwhile.
    let now = Date()
    if ready {
      away.came(at: now)
    } else {
      let live = conversations.live
      away.left(
        at: now, recording: controller.recording, conversation: live?.id,
        submission: live?.submission?.id)
    }
    saveAway()
    apply(controller.deviceConnectionChanged(ready, at: now, config: config))
    onDeviceReadyChanged?(ready)
    if ready {
      notifier.cancel(.pendantDisconnected)
      applyLed()
      idleSnoozed = false
      armIdleWarning()
    } else {
      cancelIdleWarning()
      // Only a cut recording is worth a warning: a paused pendant is expected to go quiet.
      guard controller.cutAt != nil, config.notifyDisconnect else { return }
      let text = Notifier.disconnectText(stoppedAt: Date(), config: config)
      notifier.schedule(
        .pendantDisconnected, after: config.disconnectNotifyAfter, title: text.title,
        body: text.body, timeSensitive: true)
    }
  }

  private func button(_ event: ButtonEvent) {
    apply(controller.button(event, config: config))
  }

  private func audio(_ packet: AudioPacket, maxPiece: Int) {
    guard controller.recording else { return }
    let before = assembler.droppedFrames
    if let frame = assembler.push(packet, maxPiece: maxPiece) {
      if inPieces {
        live.append(frame)
      } else {
        uplink.enqueue(frame)
      }
      measure(frame)
    }
    let now = Date()
    if now.timeIntervalSince(lastAudioSaved) >= Self.lastAudioEvery {
      lastAudioSaved = now
      UserDefaults.standard.set(now, forKey: Self.lastAudioKey)
    }
    droppedFrames += assembler.droppedFrames - before
  }

  private func measure(_ frame: Data) {
    guard meterEnabled else { return }
    if meterDecoder == nil { meterDecoder = OpusDecoder() }
    meterPCM.append(meterDecoder?.decode(frame) ?? Data())
    let now = Date()
    guard now.timeIntervalSince(lastMeter) >= Self.meterInterval else { return }
    lastMeter = now
    level = LevelMeter.decibels(pcm: meterPCM)
    meterPCM.removeAll(keepingCapacity: true)
  }

  private func applyLed() {
    guard link.ready || link.phase == .connected else { return }
    link.setLed(config.ledLevel(recording: controller.recording))
  }

  /// Whether the live conversation travels in pieces.
  private var inPieces: Bool { conversations.live?.travelsInPieces == true }

  /// The stream drained: its queued conversations are on the server. One in pieces is sent when
  /// its last piece is confirmed.
  private func markQueuedAsSent() {
    for c in conversations.conversations where c.status == .queued && !c.travelsInPieces {
      conversations.setStatus(.sent, of: c.id)
    }
    save()
  }

  private func apply(_ effects: [CaptureController.Effect]) {
    for effect in effects {
      switch effect {
      case .openStream:
        log.record("capture", "conversation start")
        cancelIdleWarning()
        assembler.reset()
        meterDecoder = nil
        let now = Date()
        if !conversations.resume(at: now, grace: config.resumeGrace) {
          conversations.begin(at: now, transport: transportForNew())
        }
        save()
        if let c = conversations.live, c.travelsInPieces {
          log.record("capture", "in pieces")
          live.begin(c.id)
        } else {
          uplink.start()
        }
      case .closeStream(let graceful):
        log.record("capture", graceful ? "conversation end" : "conversation interrupted")
        level = LevelMeter.floor
        if let c = conversations.live, c.travelsInPieces {
          // The open segment closes into a piece first: the queue then holds all of it.
          live.end()
          let status: Conversation.Status =
            graceful ? (piecesWaiting(c.id) ? .queued : .sent) : .interrupted
          conversations.end(at: Date(), status: status)
          save()
        } else {
          let status: Conversation.Status =
            graceful ? (uplink.spooled > 0 ? .queued : .sent) : .interrupted
          conversations.end(at: Date(), status: status)
          save()
          uplink.stop(graceful: graceful)
        }
        onSubmissionsChanged?()
        onConversationClosed?()
      case .vibrate(let length):
        link.vibrate(length)
      case .persistPaused(let paused, let since):
        UserDefaults.standard.set(paused, forKey: Self.pausedKey)
        pausedSince = paused ? since ?? Date() : nil
        UserDefaults.standard.set(pausedSince, forKey: Self.pausedSinceKey)
        log.record("capture", paused ? "paused" : "resumed")
        onRecordingChanged?(!paused)
        applyLed()
        applyAudioWanted()
      case .bookmark:
        let now = Date()
        if conversations.bookmark(at: now) { save() }
        // In pieces no WebSocket opens: the bookmarks stay on the phone (docs/PROTOCOL.md).
        if !inPieces { uplink.mark(at: now) }
      }
    }
  }
}
