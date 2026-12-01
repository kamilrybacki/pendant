import Foundation

/// What the app keeps on disk about the audio waiting for the server between runs: the pieces
/// waiting on the phone, from the pendant's memory and from live conversations, where the next
/// read of the pendant's memory starts, and the read in progress (ARCHITECTURE, "Audio
/// custody"). `OfflineSync` in the app owns it.
///
/// The phone holds the only copy of this audio, so an older file must always load: every key
/// has a default except those that name a piece (its id is its audio file, its key the server's
/// idempotency key, its range and times its place in the memory), and an unknown state falls
/// back to asking the user.
public struct OfflineManifest: Codable, Equatable, Sendable {
  /// A piece waiting on the phone, as an Ogg file named after its id.
  public struct Piece: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
      /// To send.
      case pending
      /// For the user to decide: the app did not know what it was doing when it was recorded.
      case asking
      /// The server refused it for good (422, 413): sending it again would fail again.
      case rejected
      /// Held without speech: kept for `offlineSpeechlessDays`, for the user to send or
      /// delete, then deleted.
      case speechless
    }

    /// What a piece carried the first time it was sent: every later send of its key carries the
    /// same, since the server refuses a key it knows with other metadata, and a send whose
    /// answer was lost may have reached it.
    public struct Sent: Codable, Equatable, Sendable {
      public let continues: String?
      public let more: Bool?

      public init(continues: String?, more: Bool?) {
        self.continues = continues
        self.more = more
      }
    }

    /// A run of audio: when it starts and how many frames it has.
    public struct Span: Codable, Equatable, Sendable {
      public let at: Date
      public let frames: Int

      public init(at: Date, frames: Int) {
        self.at = at
        self.frames = frames
      }
    }

    public let id: UUID
    public let key: String
    public let seqFirst: UInt64
    public let seqLast: UInt64
    public let startedAt: Date
    public let endedAt: Date
    public let seconds: Double
    /// The runs of audio.
    public let spans: [Span]
    /// The app's id of the conversation the piece belongs to (`ConversationLog`'s): the upload
    /// takes the conversation's submission as `continues`, and whether more of it follows.
    public var conversation: UUID?
    /// Where its audio comes from: a live conversation, or the pendant's memory.
    public var origin: Conversation.Origin
    /// A submission to continue when its conversation has none on the phone: the one of a
    /// conversation cut by a disconnection, saved when the piece was cut, or set by an older
    /// build.
    public var continues: String?
    /// The key of the piece it went on from, in manifests written before conversations named
    /// their pieces: read once, to put the two in one conversation, and never written again.
    public var after: String?
    public var state: State
    /// Failed uploads so far, and the last reason.
    public var attempts: Int
    public var lastError: String?
    /// When it was held without speech, to delete it when its days are over.
    public var keptAt: Date?
    /// What it carried when it was first sent, nil before: it may be on the server.
    public var sent: Sent?

    public init(
      id: UUID, key: String, seqFirst: UInt64, seqLast: UInt64, startedAt: Date, endedAt: Date,
      seconds: Double, spans: [Span], conversation: UUID? = nil,
      origin: Conversation.Origin = .offline, continues: String? = nil, after: String? = nil,
      state: State, attempts: Int = 0, lastError: String? = nil, keptAt: Date? = nil
    ) {
      self.id = id
      self.key = key
      self.seqFirst = seqFirst
      self.seqLast = seqLast
      self.startedAt = startedAt
      self.endedAt = endedAt
      self.seconds = seconds
      self.spans = spans
      self.conversation = conversation
      self.origin = origin
      self.continues = continues
      self.after = after
      self.state = state
      self.attempts = attempts
      self.lastError = lastError
      self.keptAt = keptAt
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = try c.decode(UUID.self, forKey: .id)
      key = try c.decode(String.self, forKey: .key)
      seqFirst = try c.decode(UInt64.self, forKey: .seqFirst)
      seqLast = try c.decode(UInt64.self, forKey: .seqLast)
      startedAt = try c.decode(Date.self, forKey: .startedAt)
      endedAt = try c.decode(Date.self, forKey: .endedAt)
      spans = try c.decodeIfPresent([Span].self, forKey: .spans) ?? []
      seconds =
        try c.decodeIfPresent(Double.self, forKey: .seconds)
        ?? Double(spans.reduce(0) { $0 + $1.frames }) * OfflinePlan.frameSeconds
      conversation = try c.decodeIfPresent(UUID.self, forKey: .conversation)
      origin =
        try c.decodeIfPresent(String.self, forKey: .origin).flatMap(Conversation.Origin.init)
        ?? .offline
      continues = try c.decodeIfPresent(String.self, forKey: .continues)
      after = try c.decodeIfPresent(String.self, forKey: .after)
      state = try c.decodeIfPresent(String.self, forKey: .state).flatMap(State.init) ?? .asking
      attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
      lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
      keptAt = try c.decodeIfPresent(Date.self, forKey: .keptAt)
      sent = try c.decodeIfPresent(Sent.self, forKey: .sent)
    }
  }

  /// Packets kept on the phone from `from` on, in a file of their own: the last piece of a
  /// read, waiting to go on in the next one.
  public struct Carry: Codable, Equatable, Sendable {
    public let from: UInt64
    public let file: String
    /// The conversation of the piece before it, when the kept piece was cut from that one only
    /// for its length: it goes on in the same conversation.
    public let conversation: UUID?

    public init(from: UInt64, file: String, conversation: UUID? = nil) {
      self.from = from
      self.file = file
      self.conversation = conversation
    }
  }

  /// What the queue knows of a conversation that has, or had, pieces on the phone: its
  /// submission once the server named it, and where its next live piece starts. Kept here,
  /// saved with the pieces themselves, so neither depends on the conversation log, which can be
  /// set aside on its own: a piece never loses its conversation's submission, and a key is
  /// never used twice.
  public struct Link: Codable, Equatable, Sendable {
    public let conversation: UUID
    /// The submission the server named for the conversation's first piece.
    public var submission: Submission?
    /// The index of the conversation's next live piece.
    public var nextIndex: Int
    /// The count of the first frame of the conversation's next live piece.
    public var nextFrame: UInt64
    /// Where the conversation's last live piece ended: the next one never starts before.
    public var lastEnd: Date?
    /// When it last changed, to forget it once nothing of it is left.
    public var updated: Date

    public init(
      conversation: UUID, submission: Submission? = nil, nextIndex: Int = 0,
      nextFrame: UInt64 = 0, lastEnd: Date? = nil, updated: Date
    ) {
      self.conversation = conversation
      self.submission = submission
      self.nextIndex = nextIndex
      self.nextFrame = nextFrame
      self.lastEnd = lastEnd
      self.updated = updated
    }
  }

  /// A conversation the user deleted or removed from the phone, and where that stands. What
  /// the server never confirmed is dropped only when the user asked for it to go from the
  /// server too and the server has nothing of it, or has deleted it.
  public struct Removed: Codable, Equatable, Sendable {
    /// Where the removal stands.
    public enum How: String, Codable, Sendable {
      /// Deleted everywhere: its pieces are gone, and later ones are refused.
      case deleted
      /// Removed from the phone only: its pieces still go to the server, and nothing of it
      /// shows on the phone again.
      case phoneOnly
      /// Being deleted on the server: its pieces wait, so none lands after the deletion.
      case deleting
      /// To delete on the server once its last piece is there: the server holds it open until
      /// then, and refuses the deletion.
      case deleteWhenSent
    }

    public let conversation: UUID
    public var at: Date
    public var how: How

    public init(conversation: UUID, at: Date, how: How = .deleted) {
      self.conversation = conversation
      self.at = at
      self.how = how
    }

    /// An entry written before removals had their state was a deletion everywhere.
    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      conversation = try c.decode(UUID.self, forKey: .conversation)
      at = try c.decode(Date.self, forKey: .at)
      how = try c.decodeIfPresent(String.self, forKey: .how).flatMap(How.init) ?? .deleted
    }
  }

  public var pieces: [Piece] = []
  /// The first packet not yet saved as a piece or judged: where the next read starts.
  public var cursor: UInt64?
  /// The first packet of the read whose bytes are in the read file, until they are cut into
  /// pieces.
  public var readingFrom: UInt64?
  /// The last piece of the previous read, kept to go on in the next one.
  public var carry: Carry?
  public var lastSync: Date?
  /// Failed tries at reading the read file or the kept tail of the read in progress, across
  /// launches.
  public var readFailures = 0
  /// When a manifest was last set aside, or found missing, and this one started: the files made
  /// before may be the only copies of audio the old one named, and no sweep ever removes them.
  public var keepFilesBefore: Date?
  public var lastDeleted: Date?
  /// Offline audio recorded in pause and deleted, in total.
  public var deletedSeconds: Double = 0
  /// Offline audio deleted because it had no speech, in total.
  public var speechlessSeconds: Double = 0
  /// The conversations deleted or removed from the phone in the last days.
  public var removed: [Removed] = []
  /// The conversations of the pieces, by id.
  public var links: [Link] = []
  /// Audio dropped because what waited on the phone passed its bound, in total, and the last
  /// time.
  public var droppedSeconds: Double = 0
  public var lastDropped: Date?

  /// Days a removed conversation is remembered: longer than any memory holds unread audio.
  public static let removedDays = 30

  /// An empty manifest.
  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    pieces = try c.decodeIfPresent([Piece].self, forKey: .pieces) ?? []
    cursor = try c.decodeIfPresent(UInt64.self, forKey: .cursor)
    readingFrom = try c.decodeIfPresent(UInt64.self, forKey: .readingFrom)
    carry = try c.decodeIfPresent(Carry.self, forKey: .carry)
    lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
    readFailures = try c.decodeIfPresent(Int.self, forKey: .readFailures) ?? 0
    keepFilesBefore = try c.decodeIfPresent(Date.self, forKey: .keepFilesBefore)
    lastDeleted = try c.decodeIfPresent(Date.self, forKey: .lastDeleted)
    deletedSeconds = try c.decodeIfPresent(Double.self, forKey: .deletedSeconds) ?? 0
    speechlessSeconds = try c.decodeIfPresent(Double.self, forKey: .speechlessSeconds) ?? 0
    removed = try c.decodeIfPresent([Removed].self, forKey: .removed) ?? []
    links = try c.decodeIfPresent([Link].self, forKey: .links) ?? []
    droppedSeconds = try c.decodeIfPresent(Double.self, forKey: .droppedSeconds) ?? 0
    lastDropped = try c.decodeIfPresent(Date.self, forKey: .lastDropped)
    nameConversations()
  }

  /// Gives a conversation to the pieces of a manifest written before pieces named theirs. A
  /// piece that went on from another (`after`) joins that one's conversation; any other starts
  /// its own, named after the piece, so the same file always gives the same ids. A piece whose
  /// `after` already reached the server took its submission as `continues` then, and keeps it.
  private mutating func nameConversations() {
    var byKey: [String: UUID] = [:]
    for i in pieces.indices {
      if pieces[i].conversation == nil {
        pieces[i].conversation = pieces[i].after.flatMap { byKey[$0] } ?? pieces[i].id
      }
      pieces[i].after = nil
      byKey[pieces[i].key] = pieces[i].conversation
    }
  }

  /// A file in the folder of pieces: its name, and when it was made, when the phone says.
  public struct File: Equatable, Sendable {
    public let name: String
    public let created: Date?

    public init(name: String, created: Date?) {
      self.name = name
      self.created = created
    }

    /// Whether it holds audio: a piece's Ogg, a read file or a kept tail, as written or set
    /// aside.
    var isAudio: Bool { name.hasSuffix(".ogg") || name.hasSuffix(".bin") }

    /// Whether it was set aside as unreadable, by its name.
    var isSetAside: Bool { name.contains(".unreadable-") }
  }

  /// The files of a folder of pieces that `manifest` proves are left over: audio and kept tails
  /// it does not name, written by a launch that died before the manifest naming them was saved,
  /// or left after a confirmed piece's manifest was saved. Only a manifest read whole from disk
  /// proves anything: without one (`nil`: none on disk, or one set aside as unreadable), every
  /// file may be the only copy of its audio, and none is removable. Never removable either: a
  /// file set aside, one whose date the phone does not give, and one made before the manifest
  /// was last set aside (`keepFilesBefore`), which that manifest may have named.
  public static func leftovers(_ files: [File], manifest: OfflineManifest?) -> [String] {
    guard let manifest else { return [] }
    let named = Set(manifest.pieces.map { "\($0.id.uuidString).ogg" })
      .union(manifest.carry.map { [$0.file] } ?? [])
    return files.filter { file in
      guard !named.contains(file.name), !file.isSetAside, let created = file.created,
        created >= manifest.keepFilesBefore ?? .distantPast
      else { return false }
      return file.name.hasSuffix(".ogg")
        || (file.name.hasPrefix("carry-") && file.name.hasSuffix(".bin"))
    }.map(\.name)
  }

  /// The audio files kept apart on the phone, for the user: those set aside as unreadable, and
  /// those no manifest names that were there when a manifest was set aside.
  public static func keptApart(_ files: [File], manifest: OfflineManifest) -> [String] {
    let named = Set(manifest.pieces.map { "\($0.id.uuidString).ogg" })
      .union(manifest.carry.map { [$0.file] } ?? [])
    return files.filter { file in
      guard file.isAudio, !named.contains(file.name), file.name != "read.bin" else {
        return false
      }
      if file.isSetAside { return true }
      guard let before = manifest.keepFilesBefore else { return false }
      return (file.created ?? .distantPast) < before
    }.map(\.name)
  }

  /// The first piece of a conversation that was sent and got no answer the app acted on: the
  /// server may have it, and sending it again with the same key says (`200` with the same
  /// answer as then).
  public func attempted(_ conversation: UUID) -> Piece? {
    pieces.first { $0.conversation == conversation && $0.sent != nil }
  }

  /// A try at cutting the read in progress into pieces could not read its file or its kept
  /// tail. Returns whether the tries reached `limit`: the files are then set aside and the read
  /// given up, so the reads of the pendant's memory go on.
  public mutating func readFailed(limit: Int) -> Bool {
    readFailures += 1
    return readFailures >= limit
  }

  /// The read in progress is given up, its files set aside: reading starts again from the
  /// pendant's pointer, and the kept tail, set aside with it, is no longer waited for.
  public mutating func giveUpRead() {
    readingFrom = nil
    carry = nil
    readFailures = 0
  }

  /// Whether a conversation was deleted everywhere: its pieces are refused.
  public func isRemoved(_ conversation: UUID?) -> Bool {
    removal(conversation) == .deleted
  }

  /// Where the removal of a conversation stands, nil when it was not removed.
  public func removal(_ conversation: UUID?) -> Removed.How? {
    guard let conversation else { return nil }
    return removed.last { $0.conversation == conversation }?.how
  }

  /// Whether a confirmed piece of the conversation must leave the phone's conversations as
  /// they are: the user removed it from them.
  public func isHidden(_ conversation: UUID?) -> Bool {
    [.deleted, .phoneOnly].contains(removal(conversation))
  }

  /// The pieces the queue may send: all those waiting but the ones of a conversation being
  /// deleted on the server.
  public var sendable: [Piece] {
    let deleting = Set(removed.filter { $0.how == .deleting }.map(\.conversation))
    return pieces.filter { $0.conversation.map { !deleting.contains($0) } ?? true }
  }

  /// The conversations whose deletion on the server is still to do.
  public var deletionsDue: [Removed] {
    removed.filter { $0.how == .deleting || $0.how == .deleteWhenSent }
  }

  /// Records where the removal of a conversation stands.
  public mutating func mark(_ conversation: UUID, _ how: Removed.How, at date: Date) {
    if let i = removed.lastIndex(where: { $0.conversation == conversation }) {
      removed[i].how = how
      removed[i].at = date
    } else {
      removed.append(Removed(conversation: conversation, at: date, how: how))
    }
  }

  /// A deletion on the server did not go through: the conversation is as it was, and its pieces
  /// go again.
  public mutating func unmark(_ conversation: UUID) {
    removed.removeAll { $0.conversation == conversation }
  }

  /// The conversation is deleted everywhere: its pieces leave the manifest, and the ones that
  /// come later are refused. Returns the pieces taken out, whose audio files go too.
  public mutating func remove(conversation: UUID, at date: Date) -> [Piece] {
    let gone = pieces.filter { $0.conversation == conversation }
    pieces.removeAll { $0.conversation == conversation }
    mark(conversation, .deleted, at: date)
    return gone
  }

  /// Forgets the removals older than `removedDays` that have nothing left to do, and the links
  /// not touched for as long whose conversation has no piece left.
  public mutating func pruneRemoved(now: Date) {
    let limit = now.addingTimeInterval(-Double(Self.removedDays) * 86400)
    let waiting = Set(pieces.compactMap(\.conversation))
    removed.removeAll {
      $0.at < limit && [.deleted, .phoneOnly].contains($0.how)
        && !waiting.contains($0.conversation)
    }
    links.removeAll { $0.updated < limit && !waiting.contains($0.conversation) }
  }

  /// The link of a conversation.
  public func link(_ conversation: UUID) -> Link? {
    links.first { $0.conversation == conversation }
  }

  private mutating func update(_ conversation: UUID, at date: Date, _ change: (inout Link) -> Void)
  {
    if let i = links.firstIndex(where: { $0.conversation == conversation }) {
      change(&links[i])
      links[i].updated = date
    } else {
      var new = Link(conversation: conversation, updated: date)
      change(&new)
      links.append(new)
    }
  }

  /// The server named the submission of a conversation: the first name stays, since a later
  /// piece it could not fold made a conversation of its own.
  public mutating func named(_ conversation: UUID, _ submission: Submission, at date: Date) {
    update(conversation, at: date) { if $0.submission == nil { $0.submission = submission } }
  }

  /// A segment of a live conversation became a piece, or was opened: the next one starts after
  /// it, never before.
  public mutating func used(_ header: LiveSegment.Header, frames: Int, end: Date?, at date: Date) {
    update(header.conversation, at: date) { link in
      link.nextIndex = max(link.nextIndex, header.index + 1)
      link.nextFrame = max(link.nextFrame, header.seqFirst + UInt64(frames))
      if let end { link.lastEnd = max(link.lastEnd ?? end, end) }
    }
  }

  /// The header of the next segment of a live conversation: after every piece the manifest
  /// knows of it, and after `opened` with its `frames`, a segment of it this launch opened and
  /// has not kept yet.
  public func nextSegment(
    of conversation: UUID, after opened: LiveSegment.Header? = nil, frames: Int = 0,
    piece: UUID = UUID()
  ) -> LiveSegment.Header {
    let link = link(conversation)
    var index = link?.nextIndex ?? 0
    var frame = link?.nextFrame ?? 0
    if let opened, opened.conversation == conversation {
      index = max(index, opened.index + 1)
      frame = max(frame, opened.seqFirst + UInt64(frames))
    }
    return LiveSegment.Header(
      piece: piece, conversation: conversation, index: index, seqFirst: frame)
  }

  /// The upload's view of the conversations: the log's (`ConversationLog.targets`), with the
  /// submissions this manifest keeps, which win, and the conversations only it still knows. The
  /// conversation of the tail kept for the next read is still going: more of it comes with that
  /// read, so its last piece waits instead of closing it, and the tail does not reopen it.
  public func targets(_ log: [UUID: PieceTarget]) -> [UUID: PieceTarget] {
    var out = log
    for link in links {
      let known = out[link.conversation]
      out[link.conversation] = PieceTarget(
        submission: link.submission?.id ?? known?.submission, streams: known?.streams ?? false,
        going: known?.going ?? false)
    }
    if let c = carry?.conversation {
      let known = out[c]
      out[c] = PieceTarget(
        submission: known?.submission, streams: known?.streams ?? false, going: true)
    }
    return out
  }
}
