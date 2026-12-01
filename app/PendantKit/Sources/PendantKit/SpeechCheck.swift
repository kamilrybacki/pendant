import AVFoundation
import SoundAnalysis

/// How much of a piece of offline audio is speech, by the system's sound classifier
/// (SoundAnalysis, on the phone): the pendant writes to its memory at any sound, so a night of
/// clicks would otherwise reach the server as dozens of conversations (DECISIONS, "Speech check
/// on offline audio").
public enum SpeechCheck {
  /// The classifier's window and how often a new one starts, in seconds: each window that
  /// reaches the confidence counts as `hop` seconds of speech.
  static let window = 1.0
  static let hop = 0.5

  /// What the classifier heard in a piece.
  public struct Reading: Equatable, Sendable {
    /// Seconds of speech: the windows that reached the confidence, times the hop.
    public let seconds: Double
    /// Windows classified, and the highest speech confidence among them, for the log.
    public let windows: Int
    public let maxConfidence: Double
  }

  /// What the classifier heard in the pendant's Opus frames; nil when it could not tell (no
  /// classifier, an error, or far fewer windows than the audio holds, as when frames do not
  /// decode), and the caller then sends the piece rather than lose speech.
  public static func reading(frames: [Data], confidence: Double) -> Reading? {
    guard let decoder = OpusDecoder() else { return nil }
    return reading(
      seconds: Double(frames.count) * OfflinePlan.frameSeconds, confidence: confidence
    ) { feed in
      var chunk = Data()
      for frame in frames {
        chunk.append(decoder.decode(frame))
        // About two seconds at a time, so a long piece never sits whole as PCM.
        if chunk.count >= 64000 {
          feed(chunk)
          chunk = Data()
        }
      }
      if !chunk.isEmpty { feed(chunk) }
    }
  }

  /// The same for 16-bit PCM, mono, 16 kHz.
  static func reading(pcm: Data, confidence: Double) -> Reading? {
    reading(seconds: Double(pcm.count / 2) / 16000, confidence: confidence) { $0(pcm) }
  }

  /// `seconds` is how long the audio should be: the windows it holds are expected back.
  private static func reading(
    seconds: Double, confidence: Double, source: ((Data) -> Void) -> Void
  ) -> Reading? {
    let format = OpusDecoder.pcmFormat
    let analyzer = SNAudioStreamAnalyzer(format: format)
    guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else {
      return nil
    }
    request.windowDuration = CMTime(seconds: window, preferredTimescale: 1000)
    request.overlapFactor = 1 - hop / window
    let counter = SpeechCounter(confidence: confidence)
    guard (try? analyzer.add(request, withObserver: counter)) != nil else { return nil }
    var position: AVAudioFramePosition = 0
    source { pcm in
      let count = pcm.count / 2
      guard count > 0,
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
        let samples = buffer.int16ChannelData
      else { return }
      buffer.frameLength = AVAudioFrameCount(count)
      pcm.withUnsafeBytes { raw in
        samples[0].update(from: raw.bindMemory(to: Int16.self).baseAddress!, count: count)
      }
      analyzer.analyze(buffer, atAudioFramePosition: position)
      position += AVAudioFramePosition(count)
    }
    // Returns once every window has been classified.
    analyzer.completeAnalysis()
    let result = counter.result
    let expected = seconds < window ? 0 : Int((seconds - window) / hop) + 1
    guard !result.failed, result.windows * 2 >= expected else { return nil }
    return Reading(
      seconds: Double(result.speech) * hop, windows: result.windows,
      maxConfidence: result.maxConfidence)
  }
}

/// Counts the windows the classifier judges, and those it judges as speech; it reports on its
/// own queue.
private final class SpeechCounter: NSObject, SNResultsObserving, @unchecked Sendable {
  struct Result {
    var windows = 0
    var speech = 0
    var maxConfidence = 0.0
    var failed = false
  }

  private let confidence: Double
  private let lock = NSLock()
  private var state = Result()

  init(confidence: Double) { self.confidence = confidence }

  var result: Result { lock.withLock { state } }

  func request(_ request: SNRequest, didProduce result: SNResult) {
    guard let result = result as? SNClassificationResult else { return }
    let speech = result.classification(forIdentifier: "speech")?.confidence ?? 0
    lock.withLock {
      state.windows += 1
      state.maxConfidence = max(state.maxConfidence, speech)
      if speech >= confidence { state.speech += 1 }
    }
  }

  func request(_ request: SNRequest, didFailWithError error: Error) {
    lock.withLock { state.failed = true }
  }
}
