import Foundation
import Testing

@testable import PendantKit

@Suite struct SpeechCheckTests {
  /// Mono 16-bit PCM at 16 kHz: `seconds` of silence with a 0.2 s burst of noise every `every`.
  private func clicks(seconds: Double, every: Double) -> Data {
    var samples = [Int16](repeating: 0, count: Int(seconds * 16000))
    var at = 0.5
    var seed: UInt32 = 1
    while at + 0.2 < seconds {
      for i in Int(at * 16000)..<Int((at + 0.2) * 16000) {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        samples[i] = Int16(truncatingIfNeeded: Int(seed >> 16) - 32768) / 2
      }
      at += every
    }
    return samples.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  @Test func findsNoSpeechInSilenceOrClicks() throws {
    let silence = try #require(
      SpeechCheck.reading(pcm: Data(count: 10 * 16000 * 2), confidence: 0.5))
    #expect(silence.seconds == 0 && silence.windows == 19)
    let noise = try #require(
      SpeechCheck.reading(pcm: clicks(seconds: 30, every: 5), confidence: 0.5))
    #expect(noise.seconds == 0 && noise.windows > 0)
  }

  @Test func cannotTellWhenTheFramesDoNotDecode() {
    // Ten seconds of frames that give no audio: no windows is not the same as no speech.
    #expect(
      SpeechCheck.reading(frames: Array(repeating: Data(), count: 500), confidence: 0.5) == nil)
  }
}
