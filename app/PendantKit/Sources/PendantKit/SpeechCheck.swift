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

  /// What the classifier heard in a piece, or why it could not tell.
  public struct Reading: Equatable, Sendable {
    /// Seconds of speech: the windows that reached the confidence, times the hop.
    public let seconds: Double
    /// Windows classified, and those the audio holds: far fewer back means the classifier did
    /// not hear it all.
    public let windows: Int
    public let expected: Int
    /// The highest speech confidence among the windows, for the log.
    public let maxConfidence: Double
    /// Why the classifier failed, when it did: domain, code and description of its error.
    public let error: String?

    /// Whether the reading can be trusted: no error, and at least half the windows back.
    public var judged: Bool { error == nil && windows * 2 >= expected }

    /// The reading as the log records it.
    public var summary: String {
      var text =
        "\(seconds) s of speech in \(windows) of \(expected) windows, highest "
        + String(format: "%.2f", maxConfidence)
      if let error { text += ", error \(error)" }
      return judged ? text : "could not tell: " + text
    }
  }

  /// What the classifier heard in the pendant's Opus frames. When it could not tell (no
  /// decoder or classifier, an error, far fewer windows than the audio holds, as when frames do
  /// not decode) the reading is not `judged`, and the caller then sends the piece rather than
  /// lose speech.
  public static func reading(frames: [Data], confidence: Double) -> Reading {
    let seconds = Double(frames.count) * OfflinePlan.frameSeconds
    guard let decoder = OpusDecoder() else {
      return failed(seconds: seconds, error: "no Opus decoder")
    }
    return reading(seconds: seconds, confidence: confidence) { feed in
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
  static func reading(pcm: Data, confidence: Double) -> Reading {
    reading(seconds: Double(pcm.count / 2) / 16000, confidence: confidence) { $0(pcm) }
  }

  /// Windows a piece of `seconds` holds.
  static func expectedWindows(_ seconds: Double) -> Int {
    seconds < window ? 0 : Int((seconds - window) / hop) + 1
  }

  private static func failed(seconds: Double, error: String) -> Reading {
    Reading(
      seconds: 0, windows: 0, expected: expectedWindows(seconds), maxConfidence: 0, error: error)
  }

  static func describe(_ error: Error) -> String {
    let e = error as NSError
    return "\(e.domain) \(e.code): \(e.localizedDescription)"
  }

  /// `seconds` is how long the audio should be: the windows it holds are expected back.
  private static func reading(
    seconds: Double, confidence: Double, source: ((Data) -> Void) -> Void
  ) -> Reading {
    let format = OpusDecoder.pcmFormat
    let analyzer = SNAudioStreamAnalyzer(format: format)
    let request: SNClassifySoundRequest
    do {
      request = try SNClassifySoundRequest(classifierIdentifier: .version1)
    } catch {
      return failed(seconds: seconds, error: "no classifier, " + describe(error))
    }
    request.windowDuration = CMTime(seconds: window, preferredTimescale: 1000)
    request.overlapFactor = 1 - hop / window
    let counter = SpeechCounter(confidence: confidence)
    do {
      try analyzer.add(request, withObserver: counter)
    } catch {
      return failed(seconds: seconds, error: "request refused, " + describe(error))
    }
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
    return Reading(
      seconds: Double(result.speech) * hop, windows: result.windows,
      expected: expectedWindows(seconds), maxConfidence: result.maxConfidence,
      error: result.error)
  }
}

/// Counts the windows the classifier judges, and those it judges as speech; it reports on its
/// own queue.
private final class SpeechCounter: NSObject, SNResultsObserving, @unchecked Sendable {
  struct Result {
    var windows = 0
    var speech = 0
    var maxConfidence = 0.0
    /// The classifier's error, described, when it failed.
    var error: String?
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
    let text = SpeechCheck.describe(error)
    lock.withLock { state.error = text }
  }
}
