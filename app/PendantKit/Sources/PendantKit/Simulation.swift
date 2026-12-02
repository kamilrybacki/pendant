#if DEBUG
  import Foundation

  /// The simulated pendant of a `-simulate` run (docs/features/simulated-pendant.md): the
  /// scenario it follows, the audio it plays and the bytes its radio and memory would send.
  /// Debug builds only: a Release build has none of it.

  /// A scripted run: what the pendant, the wearer and the network do, one step after the other.
  ///
  /// The file is JSON: `{"steps": [{"do": "connect"}, {"do": "play", "seconds": 70}, …]}`, with
  /// an optional `drainTimeout`, the seconds the run waits at its end for the audio on the phone
  /// to reach the server.
  public struct SimulationScenario: Equatable, Sendable {
    /// One thing that happens. Steps run in order, and only `play` and `wait` take time: the
    /// network goes down, the pendant plays, the network comes back.
    public enum Step: Equatable, Sendable, CustomStringConvertible {
      /// The pendant comes in range and connects.
      case connect
      /// The pendant goes out of range.
      case disconnect
      /// Someone speaks for so many seconds: frames arrive at real-time pace.
      case play(seconds: Double)
      /// Time passes with no frames: a silence while connected, as the firmware sends nothing in
      /// silence.
      case wait(seconds: Double)
      /// A gesture on the button, as the firmware reports it.
      case tap(ButtonEvent)
      /// The phone's network goes down or comes back.
      case network(up: Bool)

      public var description: String {
        switch self {
        case .connect: "connect"
        case .disconnect: "disconnect"
        case .play(let s): "play \(Self.seconds(s))"
        case .wait(let s): "wait \(Self.seconds(s))"
        case .tap(let event): "tap \(event == .doubleTap ? "double" : "single")"
        case .network(let up): up ? "network up" : "network down"
        }
      }

      private static func seconds(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s)) s" : String(format: "%.2f s", s)
      }
    }

    /// Why a scenario file cannot be run.
    public struct Invalid: Error, Equatable, CustomStringConvertible {
      public let description: String
    }

    public var steps: [Step]
    /// Seconds the run waits at its end for the audio still on the phone.
    public var drainTimeout: Double

    /// The end's wait when the file gives none.
    public static let defaultDrainTimeout: Double = 900

    public init(steps: [Step], drainTimeout: Double = Self.defaultDrainTimeout) {
      self.steps = steps
      self.drainTimeout = drainTimeout
    }

    /// The scenario in a JSON file.
    public init(json: Data) throws {
      guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
        throw Invalid(description: "not a JSON object")
      }
      guard let raw = root["steps"] as? [[String: Any]], !raw.isEmpty else {
        throw Invalid(description: "no steps")
      }
      steps = try raw.enumerated().map { i, step in try Self.step(step, number: i + 1) }
      if let timeout = root["drainTimeout"] {
        guard let value = timeout as? Double, value >= 0 else {
          throw Invalid(description: "drainTimeout is not a number of seconds")
        }
        drainTimeout = value
      } else {
        drainTimeout = Self.defaultDrainTimeout
      }
    }

    /// Seconds the steps take, the end's wait left out.
    public var duration: Double {
      steps.reduce(0) { total, step in
        switch step {
        case .play(let s), .wait(let s): total + s
        default: total
        }
      }
    }

    private static func step(_ s: [String: Any], number: Int) throws -> Step {
      func invalid(_ why: String) -> Invalid { Invalid(description: "step \(number): \(why)") }
      func seconds() throws -> Double {
        guard let value = s["seconds"] as? Double, value > 0 else {
          throw invalid("needs \"seconds\", a number above 0")
        }
        return value
      }
      switch s["do"] as? String {
      case "connect": return .connect
      case "disconnect": return .disconnect
      case "play": return .play(seconds: try seconds())
      case "wait": return .wait(seconds: try seconds())
      case "tap":
        switch s["gesture"] as? String {
        case "double": return .tap(.doubleTap)
        case "single": return .tap(.singleTap)
        default: throw invalid("\"gesture\" is \"double\" or \"single\"")
        }
      case "network":
        switch s["state"] as? String {
        case "down": return .network(up: false)
        case "up": return .network(up: true)
        default: throw invalid("\"state\" is \"down\" or \"up\"")
        }
      case let other:
        throw invalid(
          "unknown \"do\" \(other.map { "\"\($0)\"" } ?? "(missing)"): connect, disconnect, play, "
            + "wait, tap, network")
      }
    }
  }

  extension OggOpus {
    /// Why an audio file cannot be played by the simulated pendant.
    public struct Unplayable: Error, Equatable, CustomStringConvertible {
      public let description: String
    }

    /// The Opus frames of an Ogg Opus file of the pendant's kind: mono, recorded at 16 kHz, one
    /// frame of 20 ms per packet. The header packets are left out.
    public static func frames(in data: Data) throws -> [Data] {
      let packets = try Self.packets(in: data)
      guard packets.count > 2 else { throw Unplayable(description: "no audio packets") }
      let head = [UInt8](packets[0])
      guard head.count >= 19, Data(head[0..<8]) == Data("OpusHead".utf8) else {
        throw Unplayable(description: "not Opus")
      }
      guard head[9] == 1 else { throw Unplayable(description: "\(head[9]) channels, not mono") }
      let rate = (12..<16).reduce(UInt32(0)) { $0 | UInt32(head[$1]) << (8 * UInt32($1 - 12)) }
      guard rate == 16000 else {
        throw Unplayable(description: "recorded at \(rate) Hz, not 16 kHz")
      }
      let frames = Array(packets.dropFirst(2))
      if let i = frames.firstIndex(where: { frameMilliseconds($0) != 20 }) {
        throw Unplayable(description: "packet \(i + 1) is not one frame of 20 ms")
      }
      return frames
    }

    /// The length in milliseconds of a packet holding one Opus frame, nil when it holds more
    /// than one (RFC 6716, 3.1: the TOC byte).
    public static func frameMilliseconds(_ packet: Data) -> Double? {
      guard let toc = packet.first, toc & 0x03 == 0 else { return nil }
      let config = Int(toc >> 3)
      switch config {
      case 0...11: return [10, 20, 40, 60][config % 4]
      case 12...15: return [10, 20][config % 2]
      default: return [2.5, 5, 10, 20][config % 4]
      }
    }

    /// The packets of the first logical stream of an Ogg file (RFC 3533), in order.
    static func packets(in data: Data) throws -> [Data] {
      let b = [UInt8](data)
      var packets: [Data] = []
      var partial = Data()
      var serial: [UInt8]?
      var at = 0
      while at < b.count {
        guard at + 27 <= b.count, Data(b[at..<at + 4]) == Data("OggS".utf8) else {
          throw Unplayable(description: "not an Ogg file, or cut short at byte \(at)")
        }
        let segments = Int(b[at + 26])
        let lacing = at + 27
        guard lacing + segments <= b.count else {
          throw Unplayable(description: "cut short at byte \(at)")
        }
        let pageSerial = Array(b[at + 14..<at + 18])
        if serial == nil { serial = pageSerial }
        var body = lacing + segments
        let ours = pageSerial == serial
        for size in b[lacing..<lacing + segments].map(Int.init) {
          guard body + size <= b.count else { throw Unplayable(description: "cut short") }
          if ours {
            partial.append(contentsOf: b[body..<body + size])
            if size < 255 {
              packets.append(partial)
              partial = Data()
            }
          }
          body += size
        }
        at = body
      }
      return packets
    }
  }

  /// The bytes the simulated pendant's radio sends, as firmware 3.0.21 builds them.
  public enum SimulatedRadio {
    /// The audio notifications of one frame: pieces of at most `maxPiece` bytes, each after a
    /// header with the notification counter (uint16 little-endian, never reset) and its index in
    /// the frame (`transport.c:1060-1099`). The counter moves on by one per notification.
    public static func notifications(of frame: Data, counter: inout UInt16, maxPiece: Int)
      -> [Data]
    {
      var out: [Data] = []
      var rest = frame[...]
      var index: UInt8 = 0
      repeat {
        let piece = rest.prefix(maxPiece)
        rest = rest.dropFirst(piece.count)
        out.append(Bytes.littleEndian(UInt64(counter), width: 2) + Data([index]) + piece)
        counter &+= 1
        index &+= 1
      } while !rest.isEmpty
      return out
    }

    /// A button event: its code as the first of two int32 little-endian (`button.c:80-84`).
    public static func button(_ event: ButtonEvent) -> Data {
      let code: UInt64 =
        switch event {
        case .singleTap: 1
        case .doubleTap: 2
        case .longPress: 3
        case .press: 4
        case .release: 5
        case .unknown(let raw): UInt64(UInt32(bitPattern: raw))
        }
      return Bytes.littleEndian(code, width: 4) + Bytes.littleEndian(0, width: 4)
    }
  }

  /// The simulated pendant's memory: always empty, so the app finds nothing to read. The
  /// answers are those of firmware 3.0.21 to its storage commands (`storage.c`).
  public enum SimulatedMemory {
    /// Packets the ring holds, as measured on the CV1 (ARCHITECTURE, "Pendant checks").
    public static let capacityPackets: UInt64 = 1_115_064
    /// Bytes of one stored packet: 4 of timestamp and 440 of audio.
    public static let packetBytes: UInt64 = 444

    /// The notifications that answer a command written to the storage control characteristic,
    /// with the read and write pointers both at `seq`.
    public static func answers(to command: Data, seq: UInt64) -> [Data] {
      switch command.first {
      case 0x10:
        return [
          Data([0x02]) + Bytes.bigEndian(seq, width: 8) + Bytes.bigEndian(seq, width: 8)
            + Bytes.bigEndian(capacityPackets, width: 4) + Bytes.bigEndian(0, width: 8)
            + Bytes.bigEndian(packetBytes, width: 2)
        ]
      // Stop, advance and clear are acknowledged; with nothing past the read pointer a read is
      // out of range, and refused with no data.
      case 0x03, 0x12, 0x13: return [Data([0x01, 0])]
      case 0x11: return [Data([0x01, 10])]
      default: return [Data([0x01, 6])]
      }
    }

    /// The storage status characteristic of an empty memory with a valid clock.
    public static var status: Data {
      Bytes.littleEndian(0, width: 4) + Bytes.littleEndian(0, width: 4)
        + Bytes.littleEndian(capacityPackets * packetBytes, width: 4)
        + Bytes.littleEndian(1, width: 4)
    }
  }
#endif
