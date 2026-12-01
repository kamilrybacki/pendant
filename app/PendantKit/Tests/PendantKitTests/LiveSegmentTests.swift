import Foundation
import Testing

@testable import PendantKit

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// Frames of 20 ms received from `seconds` on, one every 20 ms.
private func frames(from seconds: Double, count: Int) -> [TimedFrame] {
  (0..<count).map { i in
    TimedFrame(
      at: t0.addingTimeInterval(seconds + Double(i + 1) * 0.02),
      frame: Data([0xF8, UInt8(i & 0xFF), 0xFE]))
  }
}

@Suite struct LiveSegmentTests {
  @Test func recoversTheFramesOfASegmentCutByACrash() {
    let header = LiveSegment.Header(piece: UUID(), conversation: UUID(), index: 3, seqFirst: 9000)
    let written = frames(from: 0, count: 120)
    var file = LiveSegment.header(header)
    for f in written { file.append(LiveSegment.record(f)) }
    // The app died in the middle of a record: the frames before it are all there.
    file.append(LiveSegment.record(TimedFrame(at: t0.addingTimeInterval(9), frame: Data([1, 2]))))
    file.removeLast(1)
    guard let (read, back) = LiveSegment.read(file) else {
      Issue.record("the segment must be readable")
      return
    }
    #expect(read == header)
    #expect(back.count == 120 && back.map(\.frame) == written.map(\.frame))
    #expect(abs(back[5].at.timeIntervalSince(written[5].at)) < 0.000_01)
    #expect(LiveSegment.read(Data("not a segment".utf8)) == nil)
  }

  @Test func cutsSpansAtSilencesAsTheMemoryIs() throws {
    let header = LiveSegment.Header(piece: UUID(), conversation: UUID(), index: 0, seqFirst: 0)
    // Two seconds of speech, four of silence (the pendant sends nothing), one of speech.
    let all = frames(from: 0, count: 100) + frames(from: 6, count: 50)
    let piece = try #require(LiveSegment.piece(header, frames: all))
    #expect(piece.spans.count == 2)
    #expect(piece.spans.map(\.frames.count) == [100, 50])
    #expect(piece.startedAt == t0)
    #expect(abs(piece.spans[1].at.timeIntervalSince(t0.addingTimeInterval(6))) < 0.001)
    #expect(abs(piece.endedAt.timeIntervalSince(t0.addingTimeInterval(7))) < 0.001)
    #expect(piece.seqFirst == 0 && piece.seqLast == 149)
    #expect(piece.action == .send(continues: nil, conversation: header.conversation))
    #expect(LiveSegment.piece(header, frames: []) == nil)
  }

  @Test func keepsSpansApartAfterABurst() throws {
    let header = LiveSegment.Header(piece: UUID(), conversation: UUID(), index: 1, seqFirst: 0)
    // One second of speech, a stall of 1.5 s, then the 3 s held meanwhile arrive at once.
    var all = frames(from: 0, count: 50)
    all += (0..<150).map { i in
      TimedFrame(at: t0.addingTimeInterval(2.5 + Double(i) * 0.000_1), frame: Data([1]))
    }
    // Then the next speech, two seconds after the burst arrived.
    all += frames(from: 4.6, count: 50)
    // The previous piece of the conversation ended a little after this one's first frame.
    let notBefore = t0.addingTimeInterval(0.01)
    let piece = try #require(LiveSegment.piece(header, frames: all, notBefore: notBefore))
    #expect(piece.spans.count == 3)
    #expect(piece.startedAt == notBefore)
    for (a, b) in zip(piece.spans, piece.spans.dropFirst()) {
      #expect(b.at >= a.at.addingTimeInterval(a.seconds))
    }
    let last = piece.spans[2]
    #expect(abs(piece.endedAt.timeIntervalSince(last.at.addingTimeInterval(last.seconds))) < 0.001)
    #expect(piece.endedAt.timeIntervalSince(piece.startedAt) >= piece.seconds - 0.001)
  }

  @Test func closesASegmentAfterItsDurationOrWhenTheClockGoesBack() {
    let first = t0
    let last = t0.addingTimeInterval(30)
    #expect(!LiveSegment.startsNew(first: first, last: last, at: last, seconds: 60))
    #expect(
      LiveSegment.startsNew(first: first, last: last, at: t0.addingTimeInterval(60), seconds: 60))
    #expect(
      LiveSegment.startsNew(first: first, last: last, at: t0.addingTimeInterval(10), seconds: 60))
  }

  @Test func neverReusesAKeyWhenAConversationResumes() {
    let c = UUID()
    let h0 = LiveCounter(conversation: c).next(for: c)
    #expect(h0.index == 0 && h0.seqFirst == 0)
    // The index is taken when the segment opens, the frames when it closes.
    var counter = LiveCounter.opened(h0)
    counter = counter.closed(h0, frames: 3000)
    let h1 = counter.next(for: c)
    #expect(h1.index == 1 && h1.seqFirst == 3000)
    // A segment that opened and was never closed (the app died) leaves its index taken; the
    // recovery of its file brings the frames.
    counter = LiveCounter.opened(h1)
    #expect(counter.next(for: c).index == 2)
    counter = counter.closed(h1, frames: 400)
    #expect(counter.next(for: c).seqFirst == 3400)
    // A closing never moves the counter back.
    #expect(counter.closed(h0, frames: 10) == counter)
    // Another conversation starts from the start.
    let other = counter.next(for: UUID())
    #expect(other.index == 0 && other.seqFirst == 0)
    #expect(
      LiveSegment.key(device: "PENDANT", header: h1) == "PENDANT:live:\(c.uuidString):1")
  }
}
