import Foundation

#if DEBUG
  import Synchronization
#endif

/// Where the app's requests leave it: every URLSession the app opens is made here, for the
/// stream, the `Hello`, the uploads, the submissions and the connection test.
///
/// In a Debug build launched with `-simulate`, it is also where the simulated network goes down
/// (docs/features/simulated-pendant.md): the sessions carry `SimulatedOutage`, which fails every
/// request while the network is down, and nothing else in the app knows.
@MainActor
enum Network {
  /// A session with this configuration.
  static func session(
    _ configuration: URLSessionConfiguration, delegate: (any URLSessionDelegate)? = nil,
    delegateQueue: OperationQueue? = nil
  ) -> URLSession {
    #if DEBUG
      if PendantSimulation.requested != nil {
        configuration.protocolClasses =
          [SimulatedOutage.self] + (configuration.protocolClasses ?? [])
        let session = URLSession(
          configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
        SimulatedOutage.watch(session)
        return session
      }
    #endif
    return URLSession(
      configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
  }
}

#if DEBUG
  /// The phone's network as the simulated pendant's scenario sets it.
  ///
  /// While it is down, every request the app starts fails before anything leaves the phone,
  /// with the error iOS gives in airplane mode (`notConnectedToInternet`): uploads, `Hello`,
  /// submission reads and WebSocket upgrades alike. Going down also cancels what is in flight,
  /// so an upload or an open stream fails as one cut by a real outage does. While it is up the
  /// protocol declines every request and the system's own stack carries it.
  final class SimulatedOutage: URLProtocol, @unchecked Sendable {
    private static let down = Mutex(false)
    @MainActor private static var sessions: [Weak] = []

    private struct Weak {
      weak var session: URLSession?
    }

    /// Whether the simulated network is down now.
    static var isDown: Bool { down.withLock { $0 } }

    /// Takes the network down or brings it back.
    @MainActor static func set(down value: Bool) {
      down.withLock { $0 = value }
      guard value else { return }
      sessions.removeAll { $0.session == nil }
      for session in sessions.compactMap(\.session) {
        session.getAllTasks { tasks in
          for task in tasks { task.cancel() }
        }
      }
    }

    /// Follows a session, to cut what it has in flight when the network goes down.
    @MainActor static func watch(_ session: URLSession) {
      sessions.append(Weak(session: session))
    }

    override class func canInit(with request: URLRequest) -> Bool { isDown }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
  }
#endif
