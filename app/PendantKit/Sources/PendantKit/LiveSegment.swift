import Foundation

/// The audio of a live conversation in pieces, on its way to becoming one (docs/PROTOCOL.md,
/// `pieces`; DECISIONS 2026-12-01, "Conversations in confirmed pieces").
///
/// While a conversation that travels in pieces records, each Opus frame is appended with its
/// capture time to an open segment file, so an app death loses only what had not reached the
/// file yet. A segment closes after `livePieceSeconds` from its first frame, when the
/// conversation ends and when the pendant goes; closed, it becomes a piece in the same manifest
/// and queue as the pieces of the pendant's memory, with spans cut as `OfflinePlan` cuts them.
/// A segment left open by a dead process is closed at the next launch. `LiveRecorder` in the
/// app writes the files; this type decides their format and what they become.

/// One Opus frame of 20 ms and when the phone received it.
public struct TimedFrame: Equatable, Sendable {
  public let at: Date
  public let frame: Data

  public init(at: Date, frame: Data) {
    self.at = at
    self.frame = frame
  }
}

/// The open segment file of a live conversation: a header, then one record per frame.
public enum LiveSegment {
  /// What a segment is, written at its start so a segment left by a dead process can be closed
  /// without anything else.
  public struct Header: Equatable, Sendable {
    /// The id of the piece it becomes: closing it twice keeps one piece.
    public let piece: UUID
    /// The app's id of its conversation.
    public let conversation: UUID
    /// Its place among the conversation's pieces, from 0: part of the piece's key.
    public let index: Int
    /// The count of its first frame from the start of the conversation.
    public let seqFirst: UInt64

    public init(piece: UUID, conversation: UUID, index: Int, seqFirst: UInt64) {
      self.piece = piece
      self.conversation = conversation
      self.index = index
      self.seqFirst = seqFirst
    }
  }

  /// The file's first bytes and its version.
  private static let magic = Data("PSEG".utf8)
  private static let version: UInt8 = 1
  /// Bytes of the header: magic, version, two UUIDs, index, first frame.
  public static let headerBytes = 4 + 1 + 16 + 16 + 4 + 8

  /// The bytes that open a segment file.
  public static func header(_ h: Header) -> Data {
    var d = magic
    d.append(version)
    d.append(contentsOf: bytes(h.piece))
    d.append(contentsOf: bytes(h.conversation))
    d.append(contentsOf: be(UInt64(UInt32(clamping: h.index)), 4))
    d.append(contentsOf: be(h.seqFirst, 8))
    return d
  }

  /// The bytes of one frame: its time as microseconds since 1970, its length, the frame.
  public static func record(_ f: TimedFrame) -> Data {
    var d = Data()
    let micros = Int64((f.at.timeIntervalSince1970 * 1_000_000).rounded())
    d.append(contentsOf: be(UInt64(bitPattern: micros), 8))
    d.append(contentsOf: be(UInt64(UInt16(clamping: f.frame.count)), 2))
    d.append(f.frame.prefix(Int(UInt16.max)))
    return d
  }

  /// The header and frames of a segment file; a last record cut by the app's death is left
  /// out. Nil when the header cannot be read: the file is not a segment.
  public static func read(_ data: Data) -> (header: Header, frames: [TimedFrame])? {
    let b = [UInt8](data)
    guard b.count >= headerBytes, Data(b[0..<4]) == magic, b[4] == version,
      let piece = uuid(b, 5), let conversation = uuid(b, 21)
    else { return nil }
    let header = Header(
      piece: piece, conversation: conversation, index: Int(int(b, 37, 4)),
      seqFirst: int(b, 41, 8))
    var frames: [TimedFrame] = []
    var at = headerBytes
    while at + 10 <= b.count {
      let micros = Int64(bitPattern: int(b, at, 8))
      let length = Int(int(b, at + 8, 2))
      guard at + 10 + length <= b.count else { break }
      frames.append(
        TimedFrame(
          at: Date(timeIntervalSince1970: Double(micros) / 1_000_000),
          frame: Data(b[(at + 10)..<(at + 10 + length)])))
      at += 10 + length
    }
    return (header, frames)
  }

  /// Whether a frame received at `at` starts a new segment: the open one began `seconds` or
  /// more before it, or the phone's clock went back, which would put a span before the piece's
  /// start.
  public static func startsNew(first: Date, last: Date, at: Date, seconds: Double) -> Bool {
    at.timeIntervalSince(first) >= seconds || at < last
  }

  /// The piece a segment's frames make, nil without frames. A new span starts after more than
  /// a second without frames: the pendant sends nothing in silence, and the server puts the
  /// silence back from the spans' times. A frame is received at its end, so a span starts one
  /// frame before its first.
  ///
  /// Arrival times are not capture times: after a Bluetooth stall the frames held meanwhile
  /// arrive in a burst. The frames come in order and last 20 ms each, so a span never starts
  /// before the previous one ends, nor before `notBefore` (where the conversation's previous
  /// piece ended): spans never overlap, and the piece's times are those of its frames.
  public static func piece(
    _ header: Header, frames: [TimedFrame], notBefore: Date? = nil
  ) -> OfflinePiece? {
    guard !frames.isEmpty else { return nil }
    var spans: [OfflineSpan] = []
    var run: [TimedFrame] = []
    var end = notBefore ?? .distantPast
    func flush() {
      guard let first = run.first else { return }
      let at = max(first.at.addingTimeInterval(-OfflinePlan.frameSeconds), end)
      let span = OfflineSpan(at: at, frames: run.map(\.frame))
      spans.append(span)
      end = at.addingTimeInterval(span.seconds)
      run = []
    }
    for f in frames {
      if let last = run.last, f.at.timeIntervalSince(last.at) > 1 { flush() }
      run.append(f)
    }
    flush()
    return OfflinePiece(
      seqFirst: header.seqFirst, seqLast: header.seqFirst + UInt64(frames.count) - 1,
      spans: spans, action: .send(continues: nil, conversation: header.conversation))
  }

  /// The idempotency key of a live piece: `<pendant>:live:<conversation id>:<index>`.
  public static func key(device: String, header: Header) -> String {
    "\(device):live:\(header.conversation.uuidString):\(header.index)"
  }

  private static func bytes(_ id: UUID) -> [UInt8] {
    withUnsafeBytes(of: id.uuid) { Array($0) }
  }

  private static func uuid(_ b: [UInt8], _ at: Int) -> UUID? {
    guard b.count >= at + 16 else { return nil }
    let u = Array(b[at..<at + 16])
    return UUID(
      uuid: (
        u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13],
        u[14], u[15]
      ))
  }

  private static func be(_ v: UInt64, _ n: Int) -> [UInt8] {
    (0..<n).map { UInt8((v >> (UInt64(n - 1 - $0) * 8)) & 0xFF) }
  }

  private static func int(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
    (0..<n).reduce(UInt64(0)) { $0 << 8 | UInt64(b[at + $1]) }
  }
}

/// Where the next segment of the last live conversation starts: its index and the count of its
/// first frame. Saved at every segment that opens and closes, so a conversation that resumes,
/// also after the app died, never reuses a key. Every key is needed to load it: a counter that
/// guessed would reuse a key, and the server refuses a key it knows with other metadata.
public struct LiveCounter: Codable, Equatable, Sendable {
  public let conversation: UUID
  public var nextIndex: Int
  public var nextFrame: UInt64

  public init(conversation: UUID, nextIndex: Int = 0, nextFrame: UInt64 = 0) {
    self.conversation = conversation
    self.nextIndex = nextIndex
    self.nextFrame = nextFrame
  }

  /// The header of the next segment of `conversation`: it goes on from this counter when the
  /// conversation is the same, from the start otherwise.
  public func next(for conversation: UUID, piece: UUID = UUID()) -> LiveSegment.Header {
    let same = conversation == self.conversation
    return LiveSegment.Header(
      piece: piece, conversation: conversation, index: same ? nextIndex : 0,
      seqFirst: same ? nextFrame : 0)
  }

  /// The counter once a segment opened: its index is taken.
  public static func opened(_ h: LiveSegment.Header) -> LiveCounter {
    LiveCounter(conversation: h.conversation, nextIndex: h.index + 1, nextFrame: h.seqFirst)
  }

  /// The counter once a segment of `frames` frames closed, never behind what it already says.
  public func closed(_ h: LiveSegment.Header, frames: Int) -> LiveCounter {
    let end = h.seqFirst + UInt64(frames)
    guard h.conversation == conversation else {
      return LiveCounter(conversation: h.conversation, nextIndex: h.index + 1, nextFrame: end)
    }
    return LiveCounter(
      conversation: conversation, nextIndex: max(nextIndex, h.index + 1),
      nextFrame: max(nextFrame, end))
  }

}
