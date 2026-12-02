#if DEBUG
  import Foundation
  import PendantKit

  /// The firmware of the simulated pendant: what `DeviceLink` would hear from the radio.
  ///
  /// It answers the link's writes and reads as firmware 3.0.21 does, a radio's moment later, with
  /// an empty memory (`SimulatedMemory`). Everything the link does with the answers is its own
  /// code.
  @MainActor
  final class SimulatedFirmware {
    /// The id the simulated pendant has on the phone, and on the server in each piece's key and
    /// metadata: what a check on the server looks for.
    let pendantID = "51E0A7ED-0000-4000-8000-000000000001"
    /// The largest audio payload of a notification: the MTU of 498 the firmware asks for, less
    /// the 3 bytes of the header.
    let audioPieceLimit = 495
    /// Whether the pendant is connected: a disconnected one answers nothing.
    var connected = false
    weak var link: DeviceLink?

    /// The values a connection reads (ARCHITECTURE, "Pendant checks").
    var connectionValues: [(uuid: String, value: Data)] {
      [
        (OmiGatt.Standard.firmwareRevision, Data("3.0.21".utf8)),
        (OmiGatt.Standard.modelNumber, Data("Omi CV 1".utf8)),
        (OmiGatt.Features.bitmask, Data([0xEC, 0x01, 0, 0])),
        (OmiGatt.Audio.codec, Data([21])),
        (OmiGatt.Standard.batteryLevel, Data([battery])),
        (OmiGatt.Settings.charging, Data([0])),
        (OmiGatt.Storage.status, SimulatedMemory.status),
      ]
    }

    private let battery: UInt8 = 80
    /// Where the empty memory's read and write pointers stand.
    private let memorySeq: UInt64 = 1000
    /// How long a radio round trip takes: an answer never arrives inside the write that asked.
    private let radioDelay = Duration.milliseconds(30)

    /// A write of the link; true, as the firmware takes every write.
    func written(_ data: Data, to uuid: String) -> Bool {
      if uuid == OmiGatt.Storage.control {
        for answer in SimulatedMemory.answers(to: data, seq: memorySeq) {
          notify(answer, from: uuid)
        }
      }
      return true
    }

    /// A read of the link.
    func read(_ uuid: String) {
      switch uuid {
      case OmiGatt.Standard.batteryLevel: notify(Data([battery]), from: uuid)
      case OmiGatt.Storage.status: notify(SimulatedMemory.status, from: uuid)
      default: break
      }
    }

    /// Delivers a notification now, when the pendant is connected.
    func deliver(_ value: Data, from uuid: String) {
      guard connected else { return }
      link?.simulatedNotification(value, from: uuid)
    }

    private func notify(_ value: Data, from uuid: String) {
      Task { [weak self, radioDelay] in
        try? await Task.sleep(for: radioDelay)
        self?.deliver(value, from: uuid)
      }
    }
  }

  /// A `-simulate <folder>` run: the simulated pendant follows a scenario against the real
  /// server (docs/features/simulated-pendant.md).
  ///
  /// The folder, in the app's Documents, holds `scenario.json` and `audio.ogg`. The pendant
  /// connects, plays the audio's frames at real-time pace as the firmware's notifications,
  /// sends gestures as its button does, and the network goes down and up through
  /// `SimulatedOutage`. Everything after the radio is the app's own code. At the end the run
  /// waits for the audio on the phone to reach the server, and writes a `simulation` line to
  /// the log starting with `done` (or `failed`), with the submissions of its conversations.
  @MainActor
  final class PendantSimulation {
    /// The folder named by `-simulate`, nil in a normal launch.
    nonisolated static let requested: String? = {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.firstIndex(of: "-simulate").flatMap { i in
        arguments.indices.contains(i + 1) ? arguments[i + 1] : nil
      }
    }()

    private let scenario: SimulationScenario
    private let frames: [Data]
    private let firmware: SimulatedFirmware
    private let link: DeviceLink
    private let log: ProbeLog
    private weak var model: AppModel?
    /// The next frame of the audio, which starts over when it ends.
    private var cursor = 0
    /// The audio notification counter: it never resets, also across connections.
    private var counter: UInt16 = 0
    private let started = Date()
    /// Seconds a step may wait for the app to learn the server's `Hello` before the first step.
    private let helloPatience: Double = 30

    /// The run asked by the launch arguments, with the link handed to the simulated pendant;
    /// nil in a normal launch. A folder that cannot be run logs why and leaves the link alone.
    static func prepare(link: DeviceLink, log: ProbeLog) -> PendantSimulation? {
      guard let name = requested else { return nil }
      let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appending(path: name)
      do {
        let scenario = try SimulationScenario(
          json: Data(contentsOf: folder.appending(path: "scenario.json")))
        let frames = try OggOpus.frames(in: Data(contentsOf: folder.appending(path: "audio.ogg")))
        let firmware = SimulatedFirmware()
        firmware.link = link
        link.simulation = firmware
        return PendantSimulation(
          scenario: scenario, frames: frames, firmware: firmware, link: link, log: log)
      } catch {
        log.record("simulation", "failed: \(name): \(error)")
        return nil
      }
    }

    private init(
      scenario: SimulationScenario, frames: [Data], firmware: SimulatedFirmware, link: DeviceLink,
      log: ProbeLog
    ) {
      self.scenario = scenario
      self.frames = frames
      self.firmware = firmware
      self.link = link
      self.log = log
    }

    /// Runs the scenario, from the next turn of the main actor: the model is made by then.
    func start(model: AppModel) {
      self.model = model
      Task { await self.run() }
    }

    private func run() async {
      log.record(
        "simulation",
        "start: \(scenario.steps.count) steps over \(Int(scenario.duration)) s, "
          + "\(String(format: "%.1f", Double(frames.count) * OfflinePlan.frameSeconds)) s of audio, "
          + "pendant \(firmware.pendantID)")
      guard Credentials.load() != nil else {
        log.record("simulation", "failed: no server credentials")
        return
      }
      await waitForHello()
      for (i, step) in scenario.steps.enumerated() {
        log.record("simulation", "step \(i + 1): \(step)")
        await perform(step)
      }
      await drain()
    }

    /// Waits for the first answer about the server's `Hello` over HTTP, which decides how the
    /// first conversation travels, as it would have long before on a phone in use.
    private func waitForHello() async {
      let deadline = Date().addingTimeInterval(helloPatience)
      while Date() < deadline, !log.entries.contains(where: { $0.kind == "helloHTTP" }) {
        try? await Task.sleep(for: .milliseconds(200))
      }
      let pieces = model?.serverInfo.takesPieces == true
      log.record(
        "simulation", "conversations will travel " + (pieces ? "in pieces" : "on the stream"))
    }

    private func perform(_ step: SimulationScenario.Step) async {
      switch step {
      case .connect:
        guard !firmware.connected else { return }
        firmware.connected = true
        link.simulatedConnect(firmware.connectionValues)
      case .disconnect:
        guard firmware.connected else { return }
        firmware.connected = false
        link.simulatedDisconnect()
      case .play(let seconds):
        await play(seconds)
      case .wait(let seconds):
        try? await Task.sleep(for: .seconds(seconds))
      case .tap(let event):
        firmware.deliver(SimulatedRadio.button(event), from: OmiGatt.Button.event)
        // The release follows once the button is idle (`button.c:241-251`).
        try? await Task.sleep(for: .milliseconds(300))
        firmware.deliver(SimulatedRadio.button(.release), from: OmiGatt.Button.event)
      case .network(let up):
        SimulatedOutage.set(down: !up)
      }
    }

    /// Plays the audio for `seconds`, one frame every 20 ms on the clock, so a late wake-up
    /// catches up instead of slowing the run down. Frames go out only while the pendant is
    /// connected and the app takes its audio; otherwise the firmware drops them, or, away, would
    /// write them to its memory, which the simulation leaves empty.
    private func play(_ seconds: Double) async {
      let total = Int((seconds / OfflinePlan.frameSeconds).rounded())
      let clock = ContinuousClock()
      let start = clock.now
      let frame = Duration.milliseconds(Int(OfflinePlan.frameSeconds * 1000))
      var played = 0
      var dropped = 0
      while played < total {
        let due = min(total, Int((clock.now - start) / frame) + 1)
        while played < due {
          if firmware.connected && link.audioWanted {
            for n in SimulatedRadio.notifications(
              of: frames[cursor], counter: &counter, maxPiece: firmware.audioPieceLimit)
            {
              firmware.deliver(n, from: OmiGatt.Audio.data)
            }
          } else {
            dropped += 1
          }
          cursor = (cursor + 1) % frames.count
          played += 1
        }
        try? await Task.sleep(until: start + frame * played, clock: clock)
      }
      if dropped > 0 {
        log.record(
          "simulation",
          "\(String(format: "%.1f", Double(dropped) * OfflinePlan.frameSeconds)) s not delivered: "
            + "pendant away or audio off")
      }
    }

    /// Waits until no audio waits on the phone and no conversation is live, at most the
    /// scenario's `drainTimeout`, then writes the line that ends the run.
    private func drain() async {
      let deadline = Date().addingTimeInterval(scenario.drainTimeout)
      var waiting = 0.0
      while let model {
        waiting = model.waitingSeconds
        if waiting == 0, model.conversations.live == nil { break }
        if Date() >= deadline { break }
        try? await Task.sleep(for: .seconds(1))
      }
      guard let model else { return }
      let ours = model.conversations.conversations.filter { $0.start >= started }
        .sorted { $0.start < $1.start }
      let submissions = ours.compactMap { $0.submission?.id }
      let refused = model.offline.pieces.filter { $0.state == .rejected }.count
      var detail =
        "done: \(ours.count == 1 ? "1 conversation" : "\(ours.count) conversations"), submissions "
        + (submissions.isEmpty ? "none" : submissions.joined(separator: " "))
      if refused > 0 { detail += ", \(refused) pieces refused" }
      if waiting > 0 || model.conversations.live != nil {
        detail +=
          ", stopped waiting after \(Int(scenario.drainTimeout)) s with "
          + "\(String(format: "%.1f", waiting)) s of audio still on the phone"
      }
      log.record("simulation", detail)
    }
  }
#endif
