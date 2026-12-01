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

  /// A conversation the user deleted or removed from the phone: none of its pieces is kept or
  /// sent afterwards, also one read later from the pendant's memory.
  public struct Removed: Codable, Equatable, Sendable {
    public let conversation: UUID
    public let at: Date

    public init(conversation: UUID, at: Date) {
      self.conversation = conversation
      self.at = at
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
  public var lastDeleted: Date?
  /// Offline audio recorded in pause and deleted, in total.
  public var deletedSeconds: Double = 0
  /// Offline audio deleted because it had no speech, in total.
  public var speechlessSeconds: Double = 0
  /// The conversations deleted or removed from the phone in the last days.
  public var removed: [Removed] = []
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
    lastDeleted = try c.decodeIfPresent(Date.self, forKey: .lastDeleted)
    deletedSeconds = try c.decodeIfPresent(Double.self, forKey: .deletedSeconds) ?? 0
    speechlessSeconds = try c.decodeIfPresent(Double.self, forKey: .speechlessSeconds) ?? 0
    removed = try c.decodeIfPresent([Removed].self, forKey: .removed) ?? []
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

  /// Whether the user deleted or removed a conversation.
  public func isRemoved(_ conversation: UUID?) -> Bool {
    guard let conversation else { return false }
    return removed.contains { $0.conversation == conversation }
  }

  /// The user deleted or removed a conversation: its pieces leave the manifest, and the ones
  /// that come later are refused. Returns the pieces taken out, whose audio files go too.
  public mutating func remove(conversation: UUID, at date: Date) -> [Piece] {
    let gone = pieces.filter { $0.conversation == conversation }
    pieces.removeAll { $0.conversation == conversation }
    if !isRemoved(conversation) { removed.append(Removed(conversation: conversation, at: date)) }
    return gone
  }

  /// Forgets the removed conversations older than `removedDays`.
  public mutating func pruneRemoved(now: Date) {
    let limit = now.addingTimeInterval(-Double(Self.removedDays) * 86400)
    removed.removeAll { $0.at < limit }
  }
}
