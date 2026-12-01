import Foundation

/// The order in which the pieces waiting on the phone go to the server, and what each carries
/// (docs/PROTOCOL.md, `offline` and `pieces`; DECISIONS 2026-12-01, "Conversations in confirmed
/// pieces"). The pieces of the pendant's memory and those of live conversations wait in one
/// queue; `OfflineSync` in the app sends what this decides.
///
/// A piece names its conversation; the upload resolves the rest. `continues` is the
/// conversation's submission when it has one, so the first piece of a conversation goes without
/// it and its answer gives the conversation its submission. `more` says that more of the
/// conversation follows: it is still going, or a later piece of it is already waiting. The last
/// piece of a conversation still going waits until a later one exists or the conversation ends,
/// so the piece that closes a conversation always carries audio. Pieces go one at a time, in
/// the order they were kept.

/// What the upload needs to know of a conversation.
public struct PieceTarget: Equatable, Sendable {
  /// Its submission on the server, when it has one.
  public let submission: String?
  /// It travels on the stream: a piece of the memory joins it with `continues` and never keeps
  /// it open with `more`.
  public let streams: Bool
  /// It is still going: recording, or cut by a disconnection that can still resume by itself.
  public let going: Bool

  public init(submission: String?, streams: Bool, going: Bool) {
    self.submission = submission
    self.streams = streams
    self.going = going
  }
}

/// The next piece to send, with what its upload carries.
public struct PieceUpload: Equatable, Sendable {
  /// The piece.
  public let piece: UUID
  /// The submission it continues, when any.
  public let continues: String?
  /// Whether more of its conversation follows; nil leaves the field out, for a server without
  /// `pieces`.
  public let more: Bool?

  public init(piece: UUID, continues: String?, more: Bool?) {
    self.piece = piece
    self.continues = continues
    self.more = more
  }
}

/// What the app does with the server's answer to the upload of a piece (docs/PROTOCOL.md,
/// `offline`): only 413 and 422 refuse a piece, and a piece is confirmed only by a 200 or 201
/// whose body names its submission. The phone deletes its copy on nothing less.
public enum PieceAnswer: Equatable, Sendable {
  /// 200 or 201 naming the submission: the server has it; `continued` when it went into the
  /// conversation it continues.
  case accepted(Submission, continued: Bool)
  /// 409: the server is still working on the same key; ask again when it says.
  case busy
  /// 413 or 422: the server would refuse it again. The piece is kept as refused, with the
  /// server's reason, and the queue goes on.
  case refused
  /// Anything else, a redirect, a 404 from a proxy while the server restarts, a 200 that is
  /// not a submission (a login page), or no answer: the queue stops and tries again later with
  /// the same key.
  case retry

  /// The answer for an HTTP status and its body; a nil status is no answer at all.
  public init(status: Int?, body: Data) {
    switch status {
    case 200, 201:
      guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let id = object["id"] as? String, !id.isEmpty
      else {
        self = .retry
        return
      }
      let url = (object["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      let expires = (object["expires_at"] as? String).flatMap(ISODate.parse)
      self = .accepted(
        Submission(id: id, url: url, expiresAt: expires),
        continued: object["continued"] as? Bool ?? false)
    case 409: self = .busy
    case 413, 422: self = .refused
    default: self = .retry
    }
  }

  /// Whether the server itself answered as the protocol says: its health reads as reached.
  public var isFromServer: Bool { self != .retry }
}

/// The upload order of the pieces on the phone and the bound on what they may hold.
public enum PieceQueue {
  /// The piece to send now, nil when none is due: nothing pending, or only last pieces of
  /// conversations still going.
  ///
  /// `targets` are the conversations on the phone by id (`ConversationLog.targets`);
  /// `serverPieces` says the server declares `pieces`. A piece of a live conversation always
  /// speaks `pieces`, since its conversation started on a server that declared it; a piece of
  /// the memory speaks it when the server does and its conversation does not stream.
  public static func next(
    _ pieces: [OfflineManifest.Piece], targets: [UUID: PieceTarget], serverPieces: Bool
  ) -> PieceUpload? {
    let queue = pieces.filter { $0.state == .pending }
    // A refused piece of a conversation with no submission yet may still open it, once sent
    // again: the pieces of that conversation after it wait for it, sent again or deleted,
    // instead of going without `continues` and opening another.
    var refusedAt: [UUID: Int] = [:]
    for (i, piece) in pieces.enumerated() where piece.state == .rejected {
      guard let c = piece.conversation, refusedAt[c] == nil, targets[c]?.submission == nil,
        piece.continues == nil
      else { continue }
      refusedAt[c] = i
    }
    // State on disk never crashes the app: two pieces with one id keep the first's place.
    let position = Dictionary(
      pieces.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    for (i, piece) in queue.enumerated() {
      if let c = piece.conversation, let refused = refusedAt[c],
        let at = position[piece.id], refused < at
      {
        continue
      }
      // Sent before with no answer acted on: the same key carries the same again.
      if let sent = piece.sent {
        return PieceUpload(piece: piece.id, continues: sent.continues, more: sent.more)
      }
      let target = piece.conversation.flatMap { targets[$0] }
      let streams = target?.streams ?? false
      let speaksPieces = !streams && (serverPieces || piece.origin == .live)
      let later =
        piece.conversation.map { c in queue[(i + 1)...].contains { $0.conversation == c } }
        ?? false
      let going = target?.going ?? false
      if speaksPieces, going, !later { continue }
      return PieceUpload(
        piece: piece.id, continues: target?.submission ?? piece.continues,
        more: speaksPieces ? going || later : nil)
    }
    return nil
  }

  /// The pieces to drop so that the audio waiting on the phone stays within `limit` seconds:
  /// the oldest first.
  public static func overflow(_ pieces: [OfflineManifest.Piece], limit: Double) -> [UUID] {
    var total = pieces.reduce(0) { $0 + $1.seconds }
    var out: [UUID] = []
    for piece in pieces.sorted(by: { $0.startedAt < $1.startedAt }) {
      guard total > limit else { break }
      out.append(piece.id)
      total -= piece.seconds
    }
    return out
  }
}
