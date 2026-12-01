import Foundation
import Observation
import PendantKit

/// The server as the app last saw it, whatever way the audio travels: the stream, the uploads
/// of pieces and the `Hello` over HTTP all report here, and the screens and the notification
/// "server unreachable while audio waits" read only this (DECISIONS 2026-12-01, "Conversations
/// in confirmed pieces").
@MainActor @Observable
final class ServerHealth {
  /// The server as the last attempt saw it.
  enum State: Equatable {
    /// No attempt yet in this run, or since new credentials.
    case unknown
    /// The server answered.
    case online
    /// The last attempt failed in a way the probe classifies.
    case failing(ServerProbeOutcome)
  }

  private(set) var state: State = .unknown
  /// When the server last answered this app.
  private(set) var lastContact: Date?
  /// Since when the server has failed while audio waited for it.
  private(set) var unreachableSince: Date?

  private let notifier: Notifier
  private let config: () -> Configuration

  init(notifier: Notifier, config: @escaping () -> Configuration) {
    self.notifier = notifier
    self.config = config
  }

  /// The server answered: an upgrade, a frame sent, a piece confirmed or refused, a `Hello`.
  func reached() {
    state = .online
    lastContact = Date()
    if unreachableSince != nil {
      unreachableSince = nil
      notifier.cancel(.uplinkUnreachable)
    }
  }

  /// An attempt failed. With audio waiting for the server, the first failure schedules the
  /// notification, which says how long the phone keeps it (`keptFor`, seconds).
  func failed(_ outcome: ServerProbeOutcome, audioWaits: Bool, keptFor: Double) {
    state = .failing(outcome)
    guard audioWaits, unreachableSince == nil else { return }
    unreachableSince = Date()
    let config = config()
    guard config.notifyUplink else { return }
    let host = Credentials.load()?.host ?? String(localized: "the server")
    notifier.schedule(
      .uplinkUnreachable, after: config.uplinkNotifyAfter,
      title: String(
        localized:
          "The server hasn’t responded for \(DurationFormat.words(config.uplinkNotifyAfter))"),
      body: String(
        localized:
          "The audio waits on the phone, for up to \(DurationFormat.words(keptFor)). It goes out by itself when \(host) is back online."
      ),
      timeSensitive: true)
  }

  /// New credentials: what the old ones met no longer says anything.
  func reset() {
    state = .unknown
    if unreachableSince != nil {
      unreachableSince = nil
      notifier.cancel(.uplinkUnreachable)
    }
  }
}
