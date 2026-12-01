import Foundation
import PendantKit

/// Asks the server's `Hello` over HTTP (`GET /api/audio-stream/hello`, docs/PROTOCOL.md,
/// `Hello`), so the app knows the additions without opening a conversation: whether the next
/// conversation travels in pieces is decided by them.
///
/// It asks at launch and when the credentials change, and again after a failure, waiting longer
/// each time up to `helloRetryMax`. Only a `200` with a `Hello` in it is an answer; any other
/// answer means the server introduces itself only on the WebSocket, and says nothing about the
/// token or the server's health: a server without this route answers 401 from its
/// authentication layer (Nexus before `pieces`), 404, or a web page. While the server cannot be
/// reached the app keeps the last `Hello` it stored.
@MainActor
final class HelloClient {
  /// What the attempt found.
  enum Outcome: Equatable {
    /// The server answered with its `Hello`.
    case answered
    /// The server has no `Hello` over HTTP: it gives it only on the WebSocket.
    case absent
    /// The server could not be asked, or answered in a way the probe classifies.
    case failed(ServerProbeOutcome)
  }

  /// Called with the `Hello` the server answered.
  var onHello: ((ServerInfo) -> Void)?
  /// Called with how each attempt went, for the server's status.
  var onOutcome: ((Outcome) -> Void)?

  /// The settings, kept current by the model.
  var config: Configuration
  private let log: ProbeLog
  private let session = URLSession(configuration: .ephemeral)
  private var task: Task<Void, Never>?
  private var failures = 0
  /// Seconds an attempt may take before it counts as unanswered.
  private static let timeout: TimeInterval = 20

  init(log: ProbeLog, config: Configuration) {
    self.log = log
    self.config = config
  }

  /// Asks now, dropping any attempt or retry in progress: the credentials may have changed.
  func refresh() {
    task?.cancel()
    failures = 0
    task = Task { [weak self] in await self?.run() }
  }

  private func run() async {
    while !Task.isCancelled {
      guard let credentials = Credentials.load(), let base = credentials.httpBase,
        let url = URL(string: ServerInfo.helloPath, relativeTo: base)?.absoluteURL
      else { return }
      let outcome = await ask(url, credentials: credentials)
      guard !Task.isCancelled, Credentials.load() == credentials else { return }
      onOutcome?(outcome)
      guard case .failed = outcome else { return }
      let delay = reconnectDelay(attempt: failures, maximum: config.helloRetryMax)
      failures += 1
      try? await Task.sleep(for: .seconds(delay))
    }
  }

  private func ask(_ url: URL, credentials: Credentials) async -> Outcome {
    do {
      let (data, response) = try await session.data(
        for: credentials.get(url, timeout: Self.timeout))
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      switch status {
      case 200:
        guard let info = ServerInfo.hello(body: data) else {
          log.record("helloHTTP", "200 without a Hello: it comes only on the stream")
          return .absent
        }
        log.record(
          "helloHTTP",
          "protocol \(info.protocolVersion.map(String.init) ?? "?"), "
            + info.features.sorted().joined(separator: " "))
        onHello?(info)
        return .answered
      case 500...599:
        log.record("helloHTTP", "HTTP \(status)")
        return .failed(.unreachable)
      default:
        log.record("helloHTTP", "HTTP \(status): the Hello comes only on the stream")
        return .absent
      }
    } catch {
      if Task.isCancelled { return .answered }
      log.record("helloHTTP", error.localizedDescription)
      return .failed(.unreachable)
    }
  }
}
