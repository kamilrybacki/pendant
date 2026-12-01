import Foundation
import Testing

@testable import PendantKit

/// The state files as older builds wrote them: dates as seconds since 2001, the default of
/// `JSONEncoder`. Ids and keys are made up.
private let manifestOfDecember1 = """
  {
    "pieces": [
      {
        "id": "11111111-2222-3333-4444-555555555555",
        "key": "PENDANT:1796034169:1000-1499",
        "seqFirst": 1000, "seqLast": 1499,
        "startedAt": 817726969.88, "endedAt": 817727970.66, "seconds": 52.34,
        "spans": [{"at": 817726969.88, "frames": 2377}, {"at": 817727020.92, "frames": 240}],
        "state": "asking", "attempts": 0
      },
      {
        "id": "66666666-7777-8888-9999-AAAAAAAAAAAA",
        "key": "PENDANT:1796035169:1500-1999",
        "seqFirst": 1500, "seqLast": 1999,
        "startedAt": 817727969.9, "endedAt": 817728625.22, "seconds": 40.79,
        "spans": [{"at": 817727969.9, "frames": 2040}],
        "continues": "sub-1", "after": "PENDANT:1796034169:1000-1499",
        "state": "speechless", "attempts": 2, "lastError": "timeout", "keptAt": 817728700
      }
    ],
    "carry": {"from": 2000, "file": "carry-ABC.bin"},
    "readingFrom": 2600, "cursor": 2600,
    "deletedSeconds": 0, "speechlessSeconds": 6585
  }
  """

/// The first manifest (30 November): no read in progress, no carry, no speech check.
private let manifestOfNovember30 = """
  {
    "pieces": [
      {
        "id": "11111111-2222-3333-4444-555555555555",
        "key": "PENDANT:1796034169:1000-1499",
        "seqFirst": 1000, "seqLast": 1499,
        "startedAt": 817726969.88, "endedAt": 817727970.66, "seconds": 52.34,
        "spans": [{"at": 817726969.88, "frames": 2617}],
        "continues": null, "state": "pending", "attempts": 1, "lastError": "offline"
      }
    ],
    "cursor": 1500, "lastSync": 817700000, "deletedSeconds": 12.5
  }
  """

@Suite struct SavedStateTests {
  @Test func loadsTheManifestOfDecember1WithoutLoss() throws {
    let m = try JSONDecoder().decode(OfflineManifest.self, from: Data(manifestOfDecember1.utf8))
    #expect(m.pieces.count == 2)
    #expect(m.pieces.map(\.state) == [.asking, .speechless])
    #expect(m.pieces[0].spans.count == 2 && m.pieces[0].seconds == 52.34)
    #expect(m.pieces[1].continues == "sub-1")
    // The piece that went on from the first joins its conversation; `after` is not kept.
    #expect(m.pieces[0].conversation == m.pieces[0].id)
    #expect(m.pieces[1].conversation == m.pieces[0].id && m.pieces[1].after == nil)
    #expect(m.pieces.allSatisfy { $0.origin == .offline } && m.removed.isEmpty)
    #expect(m.pieces[1].attempts == 2 && m.pieces[1].keptAt != nil)
    #expect(m.carry == OfflineManifest.Carry(from: 2000, file: "carry-ABC.bin"))
    #expect(m.readingFrom == 2600 && m.cursor == 2600 && m.speechlessSeconds == 6585)
    // What this build writes reads back the same.
    let again = try JSONDecoder().decode(OfflineManifest.self, from: JSONEncoder().encode(m))
    #expect(again == m)
  }

  @Test func loadsTheFirstManifest() throws {
    let m = try JSONDecoder().decode(OfflineManifest.self, from: Data(manifestOfNovember30.utf8))
    #expect(m.pieces.count == 1 && m.pieces[0].state == .pending && m.pieces[0].after == nil)
    #expect(m.pieces[0].conversation == m.pieces[0].id && m.droppedSeconds == 0)
    #expect(m.cursor == 1500 && m.readingFrom == nil && m.carry == nil)
    #expect(m.deletedSeconds == 12.5 && m.speechlessSeconds == 0 && m.lastSync != nil)
  }

  @Test func joinsAPieceToTheConversationOfOneAlreadySent() throws {
    // The piece it went on from reached the server: its submission is already in `continues`.
    let json = """
      {"pieces": [{"id": "11111111-2222-3333-4444-555555555555", "key": "k2",
        "seqFirst": 1, "seqLast": 2, "startedAt": 0, "endedAt": 10,
        "spans": [{"at": 0, "frames": 100}], "after": "k1", "continues": "sub-1",
        "state": "pending"}]}
      """
    let m = try JSONDecoder().decode(OfflineManifest.self, from: Data(json.utf8))
    #expect(m.pieces[0].conversation == m.pieces[0].id && m.pieces[0].continues == "sub-1")
    let written = String(decoding: try JSONEncoder().encode(m), as: UTF8.self)
    #expect(!written.contains("\"after\""))
  }

  @Test func sweepsOnlyWhatAManifestReadFromDiskProvesLeftOver() throws {
    var m = try JSONDecoder().decode(OfflineManifest.self, from: Data(manifestOfDecember1.utf8))
    let t = Date(timeIntervalSince1970: 1_796_148_670)
    func file(_ name: String, _ created: Date? = t) -> OfflineManifest.File {
      OfflineManifest.File(name: name, created: created)
    }
    let named = file("11111111-2222-3333-4444-555555555555.ogg")
    let orphan = file("AAAAAAAA-0000-0000-0000-000000000000.ogg")
    let files = [
      named, orphan, file("carry-ABC.bin"), file("carry-OLD.bin"), file("read.bin"),
      file("manifest.json"), file("manifest.unreadable-20261201-181110.json"),
      file("read.unreadable-20261201-181110.bin"), file("carry-X.unreadable-20261201-181110.bin"),
      file("BBBBBBBB-0000-0000-0000-000000000000.ogg", nil),
    ]
    #expect(OfflineManifest.leftovers(files, manifest: m) == [orphan.name, "carry-OLD.bin"])
    // No manifest read from disk: every file may be the only copy of its audio.
    #expect(OfflineManifest.leftovers(files, manifest: nil).isEmpty)
    // A manifest set aside earlier: what was on disk then is never swept, whatever happened.
    m.keepFilesBefore = t.addingTimeInterval(1)
    #expect(OfflineManifest.leftovers(files, manifest: m).isEmpty)
    #expect(
      Set(OfflineManifest.keptApart(files, manifest: m))
        == Set([
          orphan.name, "carry-OLD.bin", "read.unreadable-20261201-181110.bin",
          "carry-X.unreadable-20261201-181110.bin", "BBBBBBBB-0000-0000-0000-000000000000.ogg",
        ]))
    // Made after it: swept as usual.
    let later = file("CCCCCCCC-0000-0000-0000-000000000000.ogg", t.addingTimeInterval(60))
    #expect(OfflineManifest.leftovers(files + [later], manifest: m) == [later.name])
  }

  @Test func givesUpAReadItCannotReadAfterItsTries() throws {
    var m = try JSONDecoder().decode(OfflineManifest.self, from: Data(manifestOfDecember1.utf8))
    #expect(m.readFailures == 0 && m.readingFrom == 2600)
    let first = m.readFailed(limit: 3)
    let second = m.readFailed(limit: 3)
    #expect(!first && !second)
    // The count survives a launch.
    m = try JSONDecoder().decode(OfflineManifest.self, from: JSONEncoder().encode(m))
    let third = m.readFailed(limit: 3)
    #expect(third)
    m.giveUpRead()
    #expect(m.readingFrom == nil && m.carry == nil && m.readFailures == 0)
    #expect(m.cursor == 2600 && m.pieces.count == 2)
  }

  @Test func asksAboutAPieceInAStateItDoesNotKnow() throws {
    let json = """
      {"pieces": [{"id": "11111111-2222-3333-4444-555555555555", "key": "k",
        "seqFirst": 1, "seqLast": 2, "startedAt": 0, "endedAt": 10,
        "spans": [{"at": 0, "frames": 100}], "state": "parked"}]}
      """
    let m = try JSONDecoder().decode(OfflineManifest.self, from: Data(json.utf8))
    #expect(m.pieces[0].state == .asking && m.pieces[0].attempts == 0)
    // No seconds saved: the frames say how long it is.
    #expect(abs(m.pieces[0].seconds - 2) < 0.001)
  }

  @Test func refusesAPieceWithoutItsId() {
    let json = #"{"pieces": [{"key": "k", "seqFirst": 1, "seqLast": 2}]}"#
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(OfflineManifest.self, from: Data(json.utf8))
    }
  }

  @Test func loadsConversationsFromBeforeOfflineAudioAndExpiries() throws {
    let json = """
      {"conversations": [
        {"id": "11111111-2222-3333-4444-555555555555", "start": 817700000, "end": 817700300,
         "status": "sent", "bookmarks": [817700100],
         "submission": {"id": "sub-1", "url": null, "status": "done"}},
        {"id": "66666666-7777-8888-9999-AAAAAAAAAAAA", "start": 817600000, "status": "paused"}
      ]}
      """
    let log = try JSONDecoder().decode(ConversationLog.self, from: Data(json.utf8))
    let first = log.conversations[0]
    #expect(first.bookmarks.count == 1 && first.origin == nil && first.offlineSeconds == nil)
    #expect(first.submission?.status == .done && first.submission?.checks == 0)
    #expect(first.submission?.gaveUp == false && first.submission?.expiresAt == nil)
    #expect(first.transport == nil && !first.travelsInPieces)
    #expect(log.conversations[1].status == .interrupted && log.conversations[1].bookmarks == [])
  }

  @Test func loadsAwayWindowsFromBeforeTheirConversation() throws {
    let json = #"{"windows": [{"from": 817700000, "to": 817700600, "recording": true}]}"#
    let log = try JSONDecoder().decode(AwayLog.self, from: Data(json.utf8))
    #expect(log.windows.count == 1 && log.windows[0].recording && log.windows[0].submission == nil)
  }

  @Test func refusesAnAwayWindowThatDoesNotSayIfItRecorded() {
    // Read as paused it would delete what the pendant recorded: the file is set aside instead.
    let json = #"{"windows": [{"from": 817700000}]}"#
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(AwayLog.self, from: Data(json.utf8))
    }
  }

  @Test func setsAsideAFileItCannotReadAndLeavesTheRest() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "saved-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "manifest.json")
    let audio = dir.appending(path: "piece.ogg")
    #expect(isAbsent(SavedFile.load(OfflineManifest.self, from: file)))

    try Data(#"{"pieces": [{"key": 3}]}"#.utf8).write(to: file)
    try Data([1, 2, 3]).write(to: audio)
    let now = Date(timeIntervalSince1970: 1_796_148_670)
    guard
      case .setAside(let error, let moved) = SavedFile.load(
        OfflineManifest.self, from: file, now: now)
    else {
      Issue.record("an unreadable file must be set aside")
      return
    }
    #expect(error.contains("key"))
    #expect(moved?.lastPathComponent == "manifest.unreadable-20261201-181110.json")
    #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    #expect(FileManager.default.fileExists(atPath: moved?.path(percentEncoded: false) ?? ""))
    #expect(FileManager.default.fileExists(atPath: audio.path(percentEncoded: false)))
  }

  private func isAbsent<Value>(_ loaded: SavedFile.Loaded<Value>) -> Bool {
    if case .absent = loaded { true } else { false }
  }
}
