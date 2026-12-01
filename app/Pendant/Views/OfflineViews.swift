import PendantKit
import SwiftUI

/// The offline audio as the screens show it: what is in the pendant, what waits on the phone,
/// what the app is doing (docs/PROTOCOL.md, `offline`).
struct OfflineStatus: Equatable {
  var activity: OfflineSync.Activity = .idle
  /// Seconds still in the pendant's memory, about; nil without the pendant.
  var inPendant: Double?
  /// Share of the pendant's memory in use, 0 to 1; nil without the pendant.
  var memoryUsed: Double?
  /// Pieces on the phone waiting to be sent.
  var toSend: [OfflineSync.Piece] = []
  /// Pieces recorded when the app did not know what it was doing: the user decides.
  var asking: [OfflineSync.Piece] = []
  /// Pieces the server refused for good, with its reason: the user deletes them.
  var rejected: [OfflineSync.Piece] = []
  /// Why the last upload failed.
  var problem: String?
  var lastSync: Date?
  /// Seconds recorded in pause and deleted, in total.
  var deletedSeconds: Double = 0
  /// Seconds deleted because they had no speech, in total.
  var speechlessSeconds: Double = 0
  /// Seconds dropped because too much audio waited on the phone, in total.
  var droppedSeconds: Double = 0
  /// Audio kept apart on the phone, as files and bytes: set aside as unreadable, or left by a
  /// manifest set aside. Recovering it is manual for now.
  var setAsideFiles = 0
  var setAsideBytes = 0
  /// Audio was set aside in this run and the home has not been dismissed yet.
  var setAsideNews = false
  /// Pieces without speech kept on the phone, and for how many days.
  var speechless: [OfflineSync.Piece] = []
  var speechlessDays: Double = 7
  /// The server declares `offline`.
  var serverTakesOffline: Bool

  var toSendSeconds: Double { toSend.reduce(0) { $0 + $1.seconds } }
  var askingSeconds: Double { asking.reduce(0) { $0 + $1.seconds } }
}

/// The home's line about the offline audio: downloading, sending, waiting, or a question.
struct OfflineCard: View {
  let status: OfflineStatus
  @Environment(AppModel.self) private var model

  /// Whether there is something to say.
  static func shows(_ s: OfflineStatus) -> Bool {
    s.activity != .idle || !s.asking.isEmpty || !s.rejected.isEmpty || s.setAsideNews
      || (!s.toSend.isEmpty && s.problem != nil)
  }

  var body: some View {
    switch status.activity {
    case .reading(let done, let total):
      NoticeCard(
        kind: .busy, title: "Downloading the pendant’s memory",
        text: "\(minutes(done)) of \(minutes(total))")
    case .sending(let done, let total):
      NoticeCard(
        kind: .busy, title: "Sending the pendant’s memory to the server",
        text: "\(minutes(seconds: done)) of \(minutes(seconds: total))")
    case .idle:
      if !status.asking.isEmpty {
        NoticeCard(
          kind: .problem,
          title: "\(DurationFormat.words(status.askingSeconds)) recorded when the app wasn’t there",
          text:
            "The pendant has it in its memory, but the app doesn’t know whether it was recording or paused."
        ) {
          HStack(spacing: 8) {
            CapsuleButton(title: "Send") {
              model.decideOffline(status.asking.map(\.id), send: true)
            }
            CapsuleButton(title: "Delete") {
              model.decideOffline(status.asking.map(\.id), send: false)
            }
          }
          .padding(.top, 8)
        }
      } else if let refused = status.rejected.first {
        // A refused piece holds the rest of a conversation it would open: the user sees it
        // here, not only on the Offline audio page.
        NoticeCard(
          kind: .problem,
          title:
            "The server refused \(DurationFormat.words(status.rejected.reduce(0) { $0 + $1.seconds })) of audio",
          text:
            "\(refused.lastError ?? String(localized: "No reason given.")) It stays on the phone: send it again or delete it in Offline audio."
        ) {
          CapsuleButton(title: "Open Offline audio") {
            model.tab = .settings
            model.settingsPath = [.offline]
          }
          .padding(.top, 8)
        }
      } else if status.setAsideNews {
        NoticeCard(
          kind: .problem, title: "Audio kept apart on the phone",
          text:
            "\(Self.megabytes(status.setAsideBytes)) the app couldn’t read is kept on the phone, apart from the rest. Nothing was deleted; getting it back is manual for now."
        ) {
          CapsuleButton(title: "Got it") { model.dismissSetAside() }
            .padding(.top, 8)
        }
      } else if !status.toSend.isEmpty, let problem = status.problem {
        NoticeCard(
          kind: .problem, title: "The pendant’s memory waits on the phone",
          text:
            "\(DurationFormat.words(status.toSendSeconds)) in \(status.toSend.count) pieces. \(problem)"
        ) {
          CapsuleButton(title: "Try again") { model.retryOffline() }
            .padding(.top, 8)
        }
      }
    }
  }

  /// Bytes as the screens show them.
  static func megabytes(_ bytes: Int) -> String {
    Measurement(value: Double(bytes) / 1_000_000, unit: UnitInformationStorage.megabytes)
      .formatted(
        .measurement(
          width: .abbreviated, usage: .asProvided,
          numberFormatStyle: .number.precision(.fractionLength(1))))
  }

  private func minutes(_ packets: UInt64) -> String {
    minutes(seconds: Double(packets) * StoredPackets.packetSeconds)
  }

  /// Audio time in whole minutes, rounded up: the download and the upload count the same way.
  private func minutes(seconds: Double) -> String {
    DurationFormat.words((seconds / 60).rounded(.up) * 60)
  }
}

/// Audio offline: what to do with the pendant's memory, what is there and what waits.
struct OfflinePage: View {
  @Environment(AppModel.self) private var model
  @State private var deciding: OfflineSync.Piece?
  @State private var rejecting: OfflineSync.Piece?
  @State private var decidingSpeechless = false

  var body: some View {
    @Bindable var model = model
    let s = model.offlineStatus
    let c = model.config
    ScrollView {
      VStack(spacing: 0) {
        CellGroup(footer: policyFooter(c.offlinePolicy, server: s.serverTakesOffline)) {
          PickerRow(
            label: "When it’s back nearby", title: "When the pendant is back nearby",
            choices: Choices.offline, selection: $model.config.offlinePolicy)
        }
        if c.offlinePolicy == .send {
          CellGroup(
            header: "Recorded in pause",
            footer: c.offlineDropPaused
              ? "With firmware 3.0.21 the pendant records to its memory even when the app is paused: that audio never reaches the server."
              : "The app asks you what to do with it, as for audio recorded when it wasn’t there."
          ) {
            ToggleRow(label: "Delete it", isOn: $model.config.offlineDropPaused)
          }
          CellGroup(
            header: "Conversations",
            footer:
              "Audio from the memory with a longer silence in between becomes a new conversation on the server."
          ) {
            PickerRow(
              label: "New after a silence of", title: "New conversation after a silence of",
              choices: including(Choices.pieceGap, c.offlinePieceGap, label: DurationFormat.words),
              selection: $model.config.offlinePieceGap)
          }
          CellGroup(
            header: "Downloading",
            footer:
              "Downloading also takes the pendant’s radio: while recording, the live audio could lose pieces. Off, the app downloads when you pause."
          ) {
            ToggleRow(label: "Also while recording", isOn: $model.config.offlineReadWhileRecording)
          }
        }
        CellGroup(
          header: "In the pendant now",
          footer: s.inPendant == nil ? "Shown when the pendant is connected." : nil
        ) {
          Row("To download", value: s.inPendant.map { .verbatim(DurationFormat.words($0)) } ?? "–")
          Row(
            "Memory in use",
            value: s.memoryUsed.map {
              .verbatim($0.formatted(.percent.precision(.fractionLength(0...1))))
            }
              ?? "–")
          Row(label: readLabel(s)) {
            CapsuleButton(
              title: "Download",
              disabled: s.inPendant == nil || !s.serverTakesOffline || s.activity != .idle
                || c.offlinePolicy != .send
            ) {
              model.readOfflineNow()
            }
          }
        }
        CellGroup(header: "On the phone", footer: s.problem.map { .verbatim($0) }) {
          Row(
            "To send",
            value: s.toSend.isEmpty
              ? "nothing"
              : "\(DurationFormat.words(s.toSendSeconds)) in \(s.toSend.count) pieces")
          ForEach(s.rejected) { piece in
            Button {
              rejecting = piece
            } label: {
              Row(
                .verbatim("\(Clock.time(piece.startedAt)) – \(Clock.time(piece.endedAt))"),
                subtitle: .verbatim(piece.lastError ?? ""),
                value: "refused", warn: true, chevron: true)
            }
            .buttonStyle(.plain)
            // Anchored to its row: on iOS 26 the dialog is a popover pointing at the view that
            // carries it (CONVENTIONS, iOS app).
            .confirmationDialog(
              "The server refused this piece",
              isPresented: Binding(
                get: { rejecting?.id == piece.id }, set: { if !$0 { rejecting = nil } }),
              titleVisibility: .visible
            ) {
              Button("Send it again") { model.decideOffline([piece.id], send: true) }
              Button("Delete it", role: .destructive) { model.discardOffline(piece.id) }
              Button("Cancel", role: .cancel) {}
            } message: {
              Text(verbatim: piece.lastError ?? "")
            }
          }
          ForEach(s.asking) { piece in
            Button {
              deciding = piece
            } label: {
              Row(
                .verbatim("\(Clock.time(piece.startedAt)) – \(Clock.time(piece.endedAt))"),
                subtitle: "Recorded when the app wasn’t there",
                value: .verbatim(DurationFormat.words(piece.seconds)), chevron: true)
            }
            .buttonStyle(.plain)
            .confirmationDialog(
              "Recorded when the app wasn’t there",
              isPresented: Binding(
                get: { deciding?.id == piece.id }, set: { if !$0 { deciding = nil } }),
              titleVisibility: .visible
            ) {
              Button("Send to the server") { model.decideOffline([piece.id], send: true) }
              Button("Delete", role: .destructive) { model.decideOffline([piece.id], send: false) }
              Button("Cancel", role: .cancel) {}
            } message: {
              Text("The app doesn’t know whether it was recording or paused at that time.")
            }
          }
          if !s.speechless.isEmpty {
            Button {
              decidingSpeechless = true
            } label: {
              Row(
                "No speech heard",
                subtitle: "Deleted after \(Int(s.speechlessDays)) days",
                value:
                  "\(DurationFormat.words(s.speechless.reduce(0) { $0 + $1.seconds })) in \(s.speechless.count) pieces",
                chevron: true)
            }
            .buttonStyle(.plain)
            .confirmationDialog(
              "No speech heard", isPresented: $decidingSpeechless, titleVisibility: .visible
            ) {
              Button("Send to the server") {
                model.decideOffline(s.speechless.map(\.id), send: true)
              }
              Button("Delete", role: .destructive) {
                model.decideOffline(s.speechless.map(\.id), send: false)
              }
              Button("Cancel", role: .cancel) {}
            } message: {
              Text(
                "The phone heard no speech in these pieces, so it didn’t send them. They stay here for \(Int(s.speechlessDays)) days."
              )
            }
          }
          Row("Last sent", value: s.lastSync.map { .verbatim(Clock.time($0)) } ?? "never")
          Row(
            "Deleted, recorded in pause",
            value: s.deletedSeconds > 0
              ? .verbatim(DurationFormat.words(s.deletedSeconds)) : "nothing")
          Row(
            "Deleted, no speech",
            value: s.speechlessSeconds > 0
              ? .verbatim(DurationFormat.words(s.speechlessSeconds)) : "nothing")
          if s.setAsideFiles > 0 {
            Row(
              "Kept apart",
              value: .verbatim(OfflineCard.megabytes(s.setAsideBytes)), warn: true)
          }
          if s.droppedSeconds > 0 {
            Row(
              "Lost, too much waiting", value: .verbatim(DurationFormat.words(s.droppedSeconds)),
              warn: true)
          }
        }
      }
      .padding(.top, 8)
      .padding(.bottom, 32)
    }
    .page("Offline audio")
  }

  private func readLabel(_ s: OfflineStatus) -> LocalizedStringResource {
    switch s.activity {
    case .reading(let done, let total):
      "Downloading, \(Int((Double(done) / Double(max(1, total)) * 100).rounded()))%"
    case .sending(let done, let total):
      "Sending, \(DurationFormat.words((done / 60).rounded(.up) * 60)) of \(DurationFormat.words((total / 60).rounded(.up) * 60))"
    case .idle: "Download now"
    }
  }

  private func policyFooter(_ policy: OfflinePolicy, server: Bool) -> LocalizedStringResource {
    switch policy {
    case .send:
      server
        ? "Away from the phone the pendant records to its memory. When it’s back, the app downloads it, sends what you recorded while recording, at its real time, and deletes the rest from the pendant only once the server has it."
        : "The server doesn’t take offline audio yet: it stays in the pendant until it does."
    case .keep:
      "The audio stays in the pendant: when the memory is full, the oldest is overwritten."
    case .clear:
      "The pendant’s memory is cleared at every connection: what it recorded away is lost."
    }
  }
}
