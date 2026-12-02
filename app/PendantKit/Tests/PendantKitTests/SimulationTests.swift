#if DEBUG
  import Foundation
  import Testing

  @testable import PendantKit

  /// A frame of 20 ms (TOC 0xF8: CELT, one frame) with `size` bytes in all.
  private func frame(_ i: Int, size: Int = 60) -> Data {
    Data([0xF8]) + Data((1..<size).map { UInt8(truncatingIfNeeded: $0 &+ i) })
  }

  @Suite struct SimulationTests {
    @Test func readsAScenarioInOrder() throws {
      let json = Data(
        """
        {"drainTimeout": 300, "steps": [
          {"do": "connect"}, {"do": "tap", "gesture": "double"}, {"do": "play", "seconds": 70},
          {"do": "network", "state": "down"}, {"do": "wait", "seconds": 2.5},
          {"do": "network", "state": "up"}, {"do": "disconnect"}, {"do": "tap", "gesture": "single"}
        ]}
        """.utf8)
      let scenario = try SimulationScenario(json: json)
      #expect(
        scenario.steps == [
          .connect, .tap(.doubleTap), .play(seconds: 70), .network(up: false), .wait(seconds: 2.5),
          .network(up: true), .disconnect, .tap(.singleTap),
        ])
      #expect(scenario.drainTimeout == 300)
      #expect(scenario.duration == 72.5)
      let bare = try SimulationScenario(json: Data(#"{"steps": [{"do": "connect"}]}"#.utf8))
      #expect(bare.drainTimeout == SimulationScenario.defaultDrainTimeout)
    }

    @Test func namesTheStepAScenarioCannotRun() {
      let cases: [(String, String)] = [
        (#"{"steps": []}"#, "no steps"),
        (#"{"steps": [{"do": "connect"}, {"do": "play"}]}"#, "step 2: needs \"seconds\""),
        (#"{"steps": [{"do": "play", "seconds": -1}]}"#, "step 1: needs \"seconds\""),
        (#"{"steps": [{"do": "tap", "gesture": "long"}]}"#, "step 1: \"gesture\""),
        (#"{"steps": [{"do": "fly"}]}"#, "step 1: unknown \"do\" \"fly\""),
        ("[1, 2]", "not a JSON object"),
      ]
      for (json, reason) in cases {
        do {
          _ = try SimulationScenario(json: Data(json.utf8))
          Issue.record("\(json) must not be accepted")
        } catch let error as SimulationScenario.Invalid {
          #expect(error.description.hasPrefix(reason), "\(error.description)")
        } catch {
          Issue.record("unexpected \(error)")
        }
      }
    }

    @Test func readsBackTheFramesOfAnOggFile() throws {
      // Sizes around the lacing limit of 255 bytes, and enough frames for several pages.
      let frames = (0..<130).map { i in frame(i, size: [60, 255, 256, 510, 3][i % 5]) }
      #expect(try OggOpus.frames(in: OggOpus.file(frames: frames)) == frames)
    }

    @Test func refusesAudioThePendantWouldNotSend() throws {
      var stereo = OggOpus.file(frames: [frame(0)])
      let head = try #require(stereo.firstRange(of: Data("OpusHead".utf8)))
      stereo[head.lowerBound + 9] = 2
      #expect(throws: OggOpus.Unplayable.self) { try OggOpus.frames(in: stereo) }
      #expect(throws: OggOpus.Unplayable.self) {
        try OggOpus.frames(in: OggOpus.file(frames: [frame(0)], sampleRate: 48000))
      }
      // TOC 0xF0: CELT, 10 ms.
      #expect(throws: OggOpus.Unplayable.self) {
        try OggOpus.frames(in: OggOpus.file(frames: [Data([0xF0, 1, 2])]))
      }
      #expect(throws: OggOpus.Unplayable.self) { try OggOpus.frames(in: Data("RIFF....".utf8)) }
      #expect(OggOpus.frameMilliseconds(Data([0x08])) == 20)  // SILK NB, 20 ms
      #expect(OggOpus.frameMilliseconds(Data([0x63])) == nil)  // code 3: several frames
    }

    @Test func theRadioSendsWhatTheAppRebuilds() {
      var counter: UInt16 = 65_534
      var assembler = OpusFrameAssembler()
      let frames = [frame(1, size: 80), frame(2, size: 300), frame(3, size: 120)]
      var rebuilt: [Data] = []
      var tracker = AudioPacketTracker(restartGap: 100)
      for f in frames {
        for n in SimulatedRadio.notifications(of: f, counter: &counter, maxPiece: 244) {
          let packet = AudioPacket(n)!
          tracker.record(packet)
          if let done = assembler.push(packet, maxPiece: 244) { rebuilt.append(done) }
        }
      }
      #expect(rebuilt == frames)
      // Across the counter's wrap, nothing counts as lost.
      #expect(tracker.received == 4 && tracker.lost == 0 && counter == 2)
    }

    @Test func gesturesReadAsTheFirmwareSendsThem() {
      for event in [ButtonEvent.singleTap, .doubleTap, .release] {
        #expect(ButtonEvent(SimulatedRadio.button(event)) == event)
      }
    }

    @Test func theMemoryIsEmptyAndAnswersEveryCommand() throws {
      let info = SimulatedMemory.answers(to: Storage.Command.info, seq: 4200)
      guard case .info(let pointers) = Storage.Notification(try #require(info.first)) else {
        Issue.record("info must answer the pointers")
        return
      }
      #expect(pointers.readSeq == 4200 && pointers.pendingPackets == 0)
      #expect(pointers.packetBytes == 444)
      for command in [Storage.Command.stop, Storage.Command.clear, Storage.Command.advance(to: 1)] {
        #expect(
          SimulatedMemory.answers(to: command, seq: 1).map(Storage.Notification.init)
            == [.ack(.ok)])
      }
      #expect(
        SimulatedMemory.answers(to: Storage.Command.read(from: 1), seq: 1).map(
          Storage.Notification.init) == [.ack(.sequenceOutOfRange)])
      let status = try #require(Storage.Status(SimulatedMemory.status))
      #expect(status.unreadPackets == 0 && status.clockValid)
    }
  }
#endif
