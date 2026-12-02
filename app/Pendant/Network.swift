import Foundation

/// Where the app's requests leave it: every URLSession the app opens is made here, for the
/// stream, the `Hello`, the uploads, the submissions and the connection test.
@MainActor
enum Network {
  /// A session with this configuration.
  static func session(
    _ configuration: URLSessionConfiguration, delegate: (any URLSessionDelegate)? = nil,
    delegateQueue: OperationQueue? = nil
  ) -> URLSession {
    URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
  }
}
