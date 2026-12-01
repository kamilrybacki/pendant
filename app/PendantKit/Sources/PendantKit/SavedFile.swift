import Foundation

/// Loads the app's state files (the offline manifest, the conversations, the away log) so that
/// a file that is there but cannot be read never becomes an empty state in silence: it is moved
/// aside under a dated name, next to where it was, and the caller logs why and starts empty.
/// The files it points to (audio, the read in progress) stay where they are.
public enum SavedFile {
  /// What loading a state file found.
  public enum Loaded<Value> {
    /// No file: nothing saved yet.
    case absent
    case value(Value)
    /// The file could not be read or decoded, for `error`; `movedTo` is where it went, nil when
    /// it could not be moved either.
    case setAside(error: String, movedTo: URL?)
  }

  /// The state in the file at `url`.
  public static func load<Value: Decodable>(
    _ type: Value.Type, from url: URL, now: Date = Date()
  ) -> Loaded<Value> {
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
      return .absent
    }
    do {
      return .value(try JSONDecoder().decode(type, from: Data(contentsOf: url)))
    } catch {
      // The whole error: for a decoding error it names the key and the path to it.
      return .setAside(error: String(describing: error), movedTo: setAside(url, now: now))
    }
  }

  /// Moves a file aside under a dated name in the same folder: `manifest.json` becomes
  /// `manifest.unreadable-20261201-181110.json`. Nil when there is no file or the move failed.
  @discardableResult
  public static func setAside(_ url: URL, now: Date = Date()) -> URL? {
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
      return nil
    }
    let target = asideURL(for: url, now: now)
    do {
      try FileManager.default.moveItem(at: url, to: target)
      return target
    } catch {
      return nil
    }
  }

  /// The dated name `setAside` gives a file, in UTC.
  public static func asideURL(for url: URL, now: Date) -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let ext = url.pathExtension
    let name =
      url.deletingPathExtension().lastPathComponent + ".unreadable-"
      + formatter.string(from: now) + (ext.isEmpty ? "" : ".\(ext)")
    return url.deletingLastPathComponent().appending(path: name)
  }
}
