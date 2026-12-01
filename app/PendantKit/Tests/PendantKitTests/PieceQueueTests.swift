import Foundation
import Testing

@testable import PendantKit

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func piece(
  _ conversation: UUID?, _ minute: Double, origin: Conversation.Origin = .live,
  state: OfflineManifest.Piece.State = .pending, seconds: Double = 60, continues: String? = nil
) -> OfflineManifest.Piece {
  let start = t0.addingTimeInterval(minute * 60)
  return OfflineManifest.Piece(
    id: UUID(), key: "k-\(minute)", seqFirst: 0, seqLast: 0, startedAt: start,
    endedAt: start.addingTimeInterval(seconds), seconds: seconds,
    spans: [.init(at: start, frames: Int(seconds * 50))], conversation: conversation,
    origin: origin, continues: continues, state: state)
}

private func packet(_ seq: UInt64, _ seconds: Double) -> StoredPacket {
  StoredPacket(
    seq: seq, time: t0.addingTimeInterval(seconds),
    frames: (0..<5).map { _ in Data([0xF8, 0xFF, 0xFE]) })
}

@Suite struct PieceQueueTests {
  @Test func sendsALiveConversationOfThreePieces() {
    let c = UUID()
    var going = [c: PieceTarget(submission: nil, streams: false, going: true)]
    // The first closed segment waits: nothing says yet that more of the conversation follows.
    var queue = [piece(c, 0)]
    #expect(PieceQueue.next(queue, targets: going, serverPieces: true) == nil)
    // A second one exists: the first goes, without `continues`, keeping the conversation open.
    queue.append(piece(c, 1))
    #expect(
      PieceQueue.next(queue, targets: going, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: nil, more: true))
    // Its answer named the conversation's submission; the second now waits for the third.
    queue.removeFirst()
    going[c] = PieceTarget(submission: "s1", streams: false, going: true)
    #expect(PieceQueue.next(queue, targets: going, serverPieces: true) == nil)
    queue.append(piece(c, 2))
    #expect(
      PieceQueue.next(queue, targets: going, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: "s1", more: true))
    queue.removeFirst()
    // The conversation ended: the last piece closes it.
    going[c] = PieceTarget(submission: "s1", streams: false, going: false)
    #expect(
      PieceQueue.next(queue, targets: going, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: "s1", more: false))
  }

  @Test func closesWithTheHeldPieceWhenNothingFollowsIt() {
    let c = UUID()
    let queue = [piece(c, 0)]
    // Ended with an empty segment: the piece held so far is the one that closes.
    let ended = [c: PieceTarget(submission: nil, streams: false, going: false)]
    #expect(
      PieceQueue.next(queue, targets: ended, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: nil, more: false))
    // A live piece speaks `pieces` even when the server stopped declaring it.
    #expect(PieceQueue.next(queue, targets: ended, serverPieces: false)?.more == false)
  }

  @Test func letsOtherConversationsPassAHeldPiece() {
    let live = UUID()
    let memory = UUID()
    let queue = [piece(live, 0), piece(memory, -30, origin: .offline)]
    let targets = [live: PieceTarget(submission: nil, streams: false, going: true)]
    #expect(PieceQueue.next(queue, targets: targets, serverPieces: true)?.piece == queue[1].id)
  }

  @Test func sendsAMemoryChainCutForLengthAsOneConversation() {
    var away = AwayLog()
    away.left(at: t0, recording: true, conversation: nil, submission: nil)
    var config = Configuration.defaults
    config.offlinePieceMax = 60
    // 150 s of speech, ten packets a second, as the pendant writes them.
    let packets = (0..<1500).map { packet(UInt64($0), 30 + (Double($0) / 10).rounded(.down)) }
    let planned = OfflinePlan.pieces(packets, away: away, config: config)
    #expect(planned.count == 3)
    let ids = OfflinePlan.conversations(of: planned)
    #expect(Set(ids).count == 1)
    var queue = ids.enumerated().map { i, c in piece(c, Double(i), origin: .offline) }
    var targets: [UUID: PieceTarget] = [:]
    // With `pieces`, each piece but the last keeps the conversation open.
    #expect(
      PieceQueue.next(queue, targets: targets, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: nil, more: true))
    queue.removeFirst()
    targets[ids[0]] = PieceTarget(submission: "m", streams: false, going: false)
    #expect(
      PieceQueue.next(queue, targets: targets, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: "m", more: true))
    queue.removeFirst()
    #expect(
      PieceQueue.next(queue, targets: targets, serverPieces: true)
        == PieceUpload(piece: queue[0].id, continues: "m", more: false))
    // Without it, `more` is left out and each piece continues the one before, as in `offline`.
    #expect(PieceQueue.next(queue, targets: targets, serverPieces: false)?.more == nil)
  }

  @Test func namesTheConversationsOfTheMemory() {
    var away = AwayLog()
    let cut = UUID()
    away.left(at: t0, recording: true, conversation: cut, submission: "live")
    var config = Configuration.defaults
    config.offlinePieceMax = 60
    // Inside the grace: it fills the cut conversation, and so does the piece cut from it for
    // length. After a long silence, a new conversation.
    var packets = (0..<800).map { packet(UInt64($0), 10 + (Double($0) / 10).rounded(.down)) }
    packets += (0..<50).map { packet(UInt64(800 + $0), 1000 + (Double($0) / 10).rounded(.down)) }
    let planned = OfflinePlan.pieces(packets, away: away, config: config)
    #expect(planned.count == 3)
    let ids = OfflinePlan.conversations(of: planned)
    #expect(ids[0] == cut && ids[1] == cut && ids[2] != cut)
    // A read that goes on from the tail of the previous one keeps that tail's conversation.
    let carried = UUID()
    let next = OfflinePlan.conversations(of: [planned[2]], carried: carried)
    #expect(next == [carried])
  }

  @Test func holdsAMemoryPieceInsideAConversationStillGoing() {
    let c = UUID()
    let memory = piece(c, 5, origin: .offline)
    var targets = [c: PieceTarget(submission: "s", streams: false, going: true)]
    // The live pieces before the cut are on the server; the memory piece is the last waiting.
    #expect(PieceQueue.next([memory], targets: targets, serverPieces: true) == nil)
    let after = piece(c, 7)
    #expect(
      PieceQueue.next([memory, after], targets: targets, serverPieces: true)
        == PieceUpload(piece: memory.id, continues: "s", more: true))
    // Inside a conversation that streams it goes at once, joining it, and never holds it open.
    targets[c] = PieceTarget(submission: "ws", streams: true, going: true)
    #expect(
      PieceQueue.next([memory], targets: targets, serverPieces: true)
        == PieceUpload(piece: memory.id, continues: "ws", more: nil))
  }

  @Test func fallsBackToTheContinuesItWasCutWith() {
    let legacy = piece(UUID(), 0, origin: .offline, continues: "old")
    #expect(PieceQueue.next([legacy], targets: [:], serverPieces: false)?.continues == "old")
  }

  @Test func waitsForARefusedFirstPieceBeforeOpeningTheConversation() {
    let c = UUID()
    let other = UUID()
    let queue = [
      piece(c, 0, origin: .offline, state: .rejected), piece(c, 1, origin: .offline),
      piece(other, 2, origin: .offline),
    ]
    // The conversation has no submission: its later piece waits, others go.
    #expect(PieceQueue.next(queue, targets: [:], serverPieces: true)?.piece == queue[2].id)
    // Once the conversation has its submission, a refused piece no longer holds the rest.
    let named = [c: PieceTarget(submission: "s", streams: false, going: false)]
    #expect(
      PieceQueue.next(queue, targets: named, serverPieces: true)
        == PieceUpload(piece: queue[1].id, continues: "s", more: false))
  }

  @Test func sendsAKeyAgainWithWhatItFirstCarried() {
    let c = UUID()
    var first = piece(c, 0)
    // Sent while the conversation was going, the answer lost; the conversation then ended.
    first.sent = OfflineManifest.Piece.Sent(continues: nil, more: true)
    let ended = [c: PieceTarget(submission: nil, streams: false, going: false)]
    #expect(
      PieceQueue.next([first], targets: ended, serverPieces: true)
        == PieceUpload(piece: first.id, continues: nil, more: true))
    // It is the piece to ask before deleting the conversation; one never sent is not.
    var m = OfflineManifest()
    m.pieces = [piece(c, 1), first]
    #expect(m.attempted(c)?.id == first.id && m.attempted(UUID()) == nil)
    let back = try? JSONDecoder().decode(OfflineManifest.self, from: JSONEncoder().encode(m))
    #expect(back?.pieces[1].sent == first.sent && back?.pieces[0].sent == nil)
  }

  @Test func toleratesTwoPiecesWithOneId() {
    let c = UUID()
    let one = piece(c, 0, state: .rejected)
    var twin = piece(c, 1)
    twin = OfflineManifest.Piece(
      id: one.id, key: twin.key, seqFirst: 0, seqLast: 0, startedAt: twin.startedAt,
      endedAt: twin.endedAt, seconds: 60, spans: twin.spans, conversation: c, state: .pending)
    let other = piece(UUID(), 2)
    #expect(PieceQueue.next([one, twin, other], targets: [:], serverPieces: true) != nil)
  }

  @Test func skipsPiecesThatAreNotToSend() {
    let c = UUID()
    let queue = [piece(c, 0, state: .speechless), piece(c, 1, state: .asking), piece(c, 2)]
    #expect(PieceQueue.next(queue, targets: [:], serverPieces: true)?.piece == queue[2].id)
  }

  @Test func keepsTheSubmissionOfAConversationWhoseLogWasLost() {
    let c = UUID()
    var m = OfflineManifest()
    m.pieces = [piece(c, 1)]
    m.named(c, Submission(id: "s1", url: nil), at: t0)
    // A later name never replaces the first.
    m.named(c, Submission(id: "other", url: nil), at: t0)
    // The conversation log was set aside: the manifest still links the piece.
    let targets = m.targets([:])
    #expect(targets[c] == PieceTarget(submission: "s1", streams: false, going: false))
    #expect(
      PieceQueue.next(m.pieces, targets: targets, serverPieces: true)?.continues == "s1")
    // The log takes it back for a conversation in pieces that lost it, never for a stream.
    var conversations = ConversationLog()
    let inPieces = conversations.begin(at: t0, transport: .pieces)
    let streamed = conversations.begin(at: t0.addingTimeInterval(10))
    let relinked = conversations.relink(inPieces, Submission(id: "s1", url: nil))
    let streamRelinked = conversations.relink(streamed, Submission(id: "s1", url: nil))
    let twice = conversations.relink(inPieces, Submission(id: "s2", url: nil))
    #expect(relinked && !streamRelinked && !twice)
    // With the log, its going and streaming stay; the manifest's submission wins.
    let log = [c: PieceTarget(submission: nil, streams: false, going: true)]
    #expect(m.targets(log)[c] == PieceTarget(submission: "s1", streams: false, going: true))
    // Forgotten only once nothing of it is left and it is old.
    m.pruneRemoved(now: t0.addingTimeInterval(40 * 86400))
    #expect(m.link(c) != nil)
    m.pieces = []
    m.pruneRemoved(now: t0.addingTimeInterval(40 * 86400))
    #expect(m.link(c) == nil)
  }

  @Test func holdsTheLastPieceOfAConversationThatGoesOnInTheNextRead() {
    let c = UUID()
    var m = OfflineManifest()
    m.pieces = [piece(c, 0, origin: .offline), piece(c, 5, origin: .offline)]
    // The read ended with a tail cut from the last piece for length: it waits for the next.
    m.carry = OfflineManifest.Carry(from: 900, file: "carry.bin", conversation: c)
    let first = PieceQueue.next(m.pieces, targets: m.targets([:]), serverPieces: true)
    #expect(first == PieceUpload(piece: m.pieces[0].id, continues: nil, more: true))
    m.pieces.removeFirst()
    // The last one waits for the tail instead of closing the conversation.
    #expect(PieceQueue.next(m.pieces, targets: m.targets([:]), serverPieces: true) == nil)
    // The next read made a piece of the tail: the held one goes on, the tail's closes it.
    m.carry = nil
    m.pieces.append(piece(c, 10, origin: .offline))
    #expect(PieceQueue.next(m.pieces, targets: m.targets([:]), serverPieces: true)?.more == true)
    m.pieces.removeFirst()
    #expect(PieceQueue.next(m.pieces, targets: m.targets([:]), serverPieces: true)?.more == false)
  }

  @Test func cutsTheTailWhenTheNextReadIsNotAboutToHappen() {
    func waits(
      _ policy: OfflinePolicy = .send, server: Bool = true, away: Double? = nil,
      more: Bool? = true
    ) -> Bool {
      OfflinePlan.tailWaits(
        policy: policy, serverTakesOffline: server, awayFor: away, awayLimit: 24 * 3600,
        memoryHasMore: more)
    }
    #expect(waits() && waits(more: nil))
    #expect(!waits(.keep) && !waits(.clear))
    #expect(!waits(server: false))
    #expect(!waits(more: false))
    // A pendant away keeps the tail's continuation: the tail waits, but not for ever.
    #expect(waits(away: 600, more: nil) && waits(away: 23 * 3600, more: nil))
    #expect(!waits(away: 24 * 3600, more: nil))
  }

  @Test func refusesOnlyWhatTheServerWouldRefuseAgain() {
    let body = Data(#"{"type":"Submission","id":"3f2a","url":"/s/3f2a","continued":true}"#.utf8)
    #expect(
      PieceAnswer(status: 201, body: body)
        == .accepted(Submission(id: "3f2a", url: "/s/3f2a"), continued: true))
    #expect(PieceAnswer(status: 200, body: body).isFromServer)
    // A 200 that names no submission, as a login page after a redirect, confirms nothing.
    for page in ["<html>Sign in</html>", "{}", #"{"id": ""}"#, ""] {
      #expect(PieceAnswer(status: 200, body: Data(page.utf8)) == .retry)
    }
    #expect(PieceAnswer(status: 409, body: Data()) == .busy)
    #expect(PieceAnswer(status: 413, body: Data()) == .refused)
    #expect(PieceAnswer(status: 422, body: Data()) == .refused)
    // A proxy answers these while the server restarts: the piece waits and goes again.
    for status in [nil, 301, 302, 400, 401, 403, 404, 405, 408, 410, 421, 429, 500, 502, 503] {
      #expect(PieceAnswer(status: status, body: Data()) == .retry)
    }
    #expect(!PieceAnswer(status: 404, body: Data()).isFromServer)
  }

  @Test func dropsTheOldestAudioPastTheBound() {
    let queue = [piece(nil, 10), piece(nil, 0), piece(nil, 5)]
    #expect(PieceQueue.overflow(queue, limit: 200) == [])
    #expect(PieceQueue.overflow(queue, limit: 100) == [queue[1].id, queue[2].id])
  }

  @Test func readsTheValuesOfPiecesFromTheConfiguration() throws {
    let fresh = try JSONDecoder().decode(Configuration.self, from: Data("{}".utf8))
    #expect(fresh.pendingAudioHours == 72 && fresh.livePieceSeconds == 60)
    #expect(fresh.liveFlushEvery == 1 && fresh.helloRetryMax == 600)
    let wild = #"{"pendingAudioHours": 0, "livePieceSeconds": 5000, "liveFlushEvery": 0}"#
    let clamped = try JSONDecoder().decode(Configuration.self, from: Data(wild.utf8))
    #expect(clamped.pendingAudioHours == 1 && clamped.livePieceSeconds == 600)
    #expect(clamped.liveFlushEvery == 0.2)
    let again = try JSONDecoder().decode(
      Configuration.self, from: JSONEncoder().encode(clamped))
    #expect(again == clamped)
  }

  @Test func keepsSendingWhatIsRemovedFromThePhoneOnly() {
    let c = UUID()
    var m = OfflineManifest()
    m.pieces = [piece(c, 0), piece(UUID(), 1)]
    m.mark(c, .phoneOnly, at: t0)
    // Its pieces still go, are never refused, and nothing of it shows on the phone again.
    #expect(m.sendable.count == 2 && !m.isRemoved(c) && m.isHidden(c))
    // Not forgotten while its pieces wait.
    m.pruneRemoved(now: t0.addingTimeInterval(40 * 86400))
    #expect(m.removal(c) == .phoneOnly)
  }

  @Test func holdsThePiecesOfAConversationBeingDeleted() {
    let c = UUID()
    var m = OfflineManifest()
    m.pieces = [piece(c, 0), piece(c, 1), piece(UUID(), 2)]
    m.mark(c, .deleting, at: t0)
    #expect(m.sendable.map(\.id) == [m.pieces[2].id] && !m.isHidden(c))
    #expect(m.deletionsDue.map(\.conversation) == [c])
    // The server held it open: its pieces go, and it is deleted once they are there.
    m.mark(c, .deleteWhenSent, at: t0)
    #expect(m.sendable.count == 3 && m.deletionsDue.count == 1)
    // A deletion that did not go through leaves it as it was.
    m.unmark(c)
    #expect(m.removal(c) == nil && m.deletionsDue.isEmpty)
    // Never forgotten while still to do.
    m.mark(c, .deleting, at: t0)
    m.pruneRemoved(now: t0.addingTimeInterval(400 * 86400))
    #expect(m.removal(c) == .deleting)
    // A removal written before they had a state was a deletion everywhere.
    let old = #"{"removed": [{"conversation": "\#(c.uuidString)", "at": 0}]}"#
    let read = try? JSONDecoder().decode(OfflineManifest.self, from: Data(old.utf8))
    #expect(read?.isRemoved(c) == true)
  }

  @Test func dropsTheRemovedConversationsPieces() {
    let c = UUID()
    var m = OfflineManifest()
    m.pieces = [piece(c, 0), piece(UUID(), 1), piece(c, 2, origin: .offline)]
    let gone = m.remove(conversation: c, at: t0)
    #expect(gone.count == 2 && m.pieces.count == 1)
    #expect(m.isRemoved(c) && !m.isRemoved(nil))
    m.pruneRemoved(now: t0.addingTimeInterval(31 * 86400))
    #expect(!m.isRemoved(c))
  }

  @Test func givesConversationsTheirSubmissionFromTheFirstPiece() {
    var log = ConversationLog()
    let c = log.begin(at: t0, transport: .pieces)
    let s = Submission(id: "s", url: nil)
    log.confirmed(
      conversation: c, origin: .live, start: t0, end: t0.addingTimeInterval(60), seconds: 60,
      submission: s, continued: false)
    #expect(log.conversation(c)?.submission?.id == "s")
    #expect(log.targets(going: [c])[c] == PieceTarget(submission: "s", streams: false, going: true))
    // The stream's announcement never lands on a conversation in pieces.
    let attached = log.attach(submissionID: "ws", url: nil)
    #expect(!attached)
    // A piece the server could not fold into it shows as a conversation of its own.
    log.confirmed(
      conversation: c, origin: .live, start: t0, end: t0, seconds: 1,
      submission: Submission(id: "other", url: nil), continued: false)
    #expect(log.conversations.count == 2 && log.conversation(c)?.submission?.id == "s")
    // A queued conversation is sent once all its audio is there.
    log.end(at: t0.addingTimeInterval(120), status: .queued)
    log.delivered(c)
    #expect(log.conversation(c)?.status == .sent)
  }

  @Test func readsTheHelloOverHTTP() throws {
    let body = #"""
      {"type": "Hello", "protocol": 1, "features": ["submission", "offline", "pieces"],
       "resume_grace": 120, "offline_url": "/api/audio-stream/offline",
       "offline_max_seconds": 1800, "piece_grace": 1800}
      """#
    let info = try #require(ServerInfo.hello(body: Data(body.utf8)))
    #expect(info.takesPieces && info.pieceGrace == 1800 && info.offlineMaxSeconds == 1800)
    // The same JSON without its type is a Hello too; another type, or no version, is not.
    let bare = ServerInfo.hello(body: Data(#"{"protocol": 1, "features": ["pieces"]}"#.utf8))
    #expect(bare?.supports(.pieces) == true && bare?.takesPieces == false)
    #expect(ServerInfo.hello(body: Data(#"{"type": "Submission", "protocol": 1}"#.utf8)) == nil)
    #expect(ServerInfo.hello(body: Data(#"{"features": []}"#.utf8)) == nil)
    // An app that stored the Hello before `piece_grace` reads it back.
    let stored = #"{"protocolVersion": 1, "features": ["offline"], "resumeGrace": 120}"#
    let old = try JSONDecoder().decode(ServerInfo.self, from: Data(stored.utf8))
    #expect(old.pieceGrace == nil && !old.takesPieces)
  }

  @Test func resumesTheCutConversationAheadOfALaterOneFromTheMemory() {
    var log = ConversationLog()
    let c = log.begin(at: t0, transport: .pieces)
    log.end(at: t0.addingTimeInterval(60), status: .interrupted)
    // Memory audio recorded after the cut, uploaded meanwhile, sorts ahead of it.
    log.addOffline(
      start: t0.addingTimeInterval(70), end: t0.addingTimeInterval(80), submission: nil)
    #expect(log.conversations.first?.id != c && log.cut?.id == c)
    let resumed = log.resume(at: t0.addingTimeInterval(100), grace: 120)
    #expect(resumed && log.live?.id == c)
    // A conversation recorded after the cut one ended the chance to resume it.
    log.end(at: t0.addingTimeInterval(200), status: .interrupted)
    log.begin(at: t0.addingTimeInterval(300))
    log.end(at: t0.addingTimeInterval(400), status: .sent)
    #expect(log.cut == nil)
  }

  @Test func keepsItsWayWhenAConversationResumes() {
    var log = ConversationLog()
    let c = log.begin(at: t0, transport: .pieces)
    log.end(at: t0.addingTimeInterval(60), status: .interrupted)
    let resumed = log.resume(at: t0.addingTimeInterval(90), grace: 120)
    #expect(resumed)
    #expect(log.live?.id == c && log.live?.travelsInPieces == true)
  }

  @Test func foldsMemoryAudioAndGrowsMemoryConversations() {
    var log = ConversationLog()
    let streamed = log.begin(at: t0)
    _ = log.attach(submissionID: "ws", url: nil)
    log.end(at: t0.addingTimeInterval(60), status: .interrupted)
    // Memory audio of the cut stream conversation, folded in by the server.
    log.confirmed(
      conversation: streamed, origin: .offline, start: t0, end: t0, seconds: 30,
      submission: Submission(id: "ws", url: nil), continued: true)
    #expect(log.conversation(streamed)?.offlineSeconds == 30)
    // A memory conversation in two pieces: the first makes it, the second carries its end.
    let memory = UUID()
    let end1 = t0.addingTimeInterval(4000)
    log.confirmed(
      conversation: memory, origin: .offline, start: t0.addingTimeInterval(3000), end: end1,
      seconds: 900, submission: Submission(id: "m", url: nil), continued: false)
    let end2 = t0.addingTimeInterval(5000)
    log.confirmed(
      conversation: memory, origin: .offline, start: end1, end: end2, seconds: 900,
      submission: Submission(id: "m", url: nil), continued: true)
    #expect(log.conversation(memory)?.isOffline == true && log.conversation(memory)?.end == end2)
    // A live piece of a conversation no longer on the phone makes nothing.
    let gone = log.confirmed(
      conversation: UUID(), origin: .live, start: t0, end: t0, seconds: 1, submission: nil,
      continued: false)
    #expect(!gone)
  }
}
