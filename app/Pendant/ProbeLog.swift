import Foundation
import OSLog
import Observation
import PendantKit

/// The verification log: recent entries for the screen, every entry appended to
/// `Documents/probe.jsonl` so `make logs` can copy it from the iPhone.
@MainActor @Observable
final class ProbeLog {
  /// The most recent entries, newest last.
  private(set) var entries: [ProbeEvent] = []

  private let screenLimit: Int
  /// The log file in Documents.
  let fileURL: URL
  private let logger = Logger(subsystem: "dev.esse.pendant", category: "probe")

  /// A log keeping `screenLimit` entries in memory.
  init(screenLimit: Int) {
    self.screenLimit = screenLimit
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    fileURL = documents.appending(path: "probe.jsonl")
  }

  /// Records an event on screen, in the system log and in the file.
  func record(_ kind: String, _ detail: String = "") {
    let event = ProbeEvent(kind: kind, detail: detail)
    logger.info("\(kind, privacy: .public) \(detail, privacy: .public)")
    entries.append(event)
    if entries.count > screenLimit { entries.removeFirst(entries.count - screenLimit) }
    do {
      try append(event.jsonLine())
    } catch {
      logger.error("log write failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// The state saved at `url`, or `empty` when nothing is saved. A file that cannot be read is
  /// moved aside and recorded with its error, never replaced by an empty state in silence.
  func loadState<Value: Decodable>(_ type: Value.Type, from url: URL, or empty: Value) -> Value {
    switch SavedFile.load(type, from: url) {
    case .absent:
      return empty
    case .value(let value):
      return value
    case .setAside(let error, let movedTo):
      record(
        "stateSetAside",
        "\(url.lastPathComponent) unreadable, "
          + (movedTo.map { "moved to \($0.lastPathComponent)" } ?? "could not be moved")
          + ": \(error)")
      return empty
    }
  }

  private func append(_ line: Data) throws {
    if !FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) {
      try Data().write(to: fileURL)
    }
    let handle = try FileHandle(forWritingTo: fileURL)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: line)
  }
}
