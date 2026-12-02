# Simulated pendant

**Status: done** (2/12/2026). Debug builds only: a Release build carries none of it.

## Why

The capture path (frames in, segments on disk, pieces, the queue, uploads with `more` and
`continues`, retries, the server status) could only be run with the real pendant, someone
speaking near it, and airplane mode for an outage. Defects that only a run of that path shows
reached review instead. A simulated pendant runs the same path in the iOS Simulator against a
real server, from a script, the same way every time.

## Running it

From `app/`:

```
make sim-pendant SERVER_WS=wss://<server>/api/audio-stream/ws TOKEN_FILE=<file with the token>
```

`SCENARIO=<json>` picks another scenario (default `Simulation/outage.json`), `AUDIO=<ogg>`
another recording (default a sample generated with `say` and `ffmpeg` into `app/.simulation/`),
`KEEP=1` keeps the app's state from the last run instead of a fresh install.

The target builds Debug for the simulator, installs, copies scenario, audio and credentials
into the app's container (the app moves the credentials to its keychain and deletes the file),
launches with `-simulate simulation` and follows the log until the run writes its last
`simulation` line, `done` or `failed`. Then it copies the log, `conversations.json` and the
offline manifest to `app/.simulation/runs/<time>/`, and prints what the uploads did and the
submissions the server returned, to find the recordings on the server and delete them. Every
piece's key and metadata carry the simulated pendant's id, `51E0A7ED-0000-4000-8000-000000000001`.

The app speaks only `wss://` and `https://`. A server on the Mac needs a certificate the
simulator trusts: `xcrun simctl keychain <simulator> add-root-cert <ca.pem>`.

## Scenario

JSON with `steps`, run in order, and an optional `drainTimeout` (seconds the run waits at its
end for the audio still on the phone, 900 by default). Only `play` and `wait` take time, so
"network down while playing" is `network down`, `play`, `network up`.

| Step | Effect |
|---|---|
| `{"do": "connect"}` | The pendant comes in range: version, battery, an empty memory, ready |
| `{"do": "disconnect"}` | The pendant goes out of range |
| `{"do": "play", "seconds": 70}` | Frames of the audio at real-time pace, from where the last `play` stopped; the audio starts over when it ends |
| `{"do": "wait", "seconds": 15}` | No frames: a silence while connected, since the firmware sends nothing in silence |
| `{"do": "tap", "gesture": "double"}` | A gesture, `double` or `single`, then the release |
| `{"do": "network", "state": "down"}` | Every request fails, as in airplane mode; `up` brings it back |

The audio is Ogg Opus as the pendant sends it: mono, 16 kHz, one 20 ms frame per packet. Any
other file is refused with the reason. Never a recording of a real voice in the repository.

## How it plugs in

- **The pendant.** With `-simulate`, `AppModel` hands `DeviceLink` a `SimulatedFirmware` before
  anything asks the link for its pendant: the link then never creates its central manager.
  The run feeds the link the bytes the radio would deliver (audio notifications with their
  counter and piece index, button events) through the same handler as CoreBluetooth's
  callbacks, and the firmware answers the link's writes and reads a radio's moment later, as
  3.0.21 does, with a memory that is always empty. Packet parsing, frame assembly, the gesture
  map and everything after are the app's code (`PendantKit/Simulation.swift`,
  `Pendant/SimulatedPendant.swift`).
- **The network.** Every URLSession is made in one place, `Network.session`. In a simulated
  run the sessions carry `SimulatedOutage`, a `URLProtocol` that, while the network is down,
  takes every request (uploads, `Hello`, submission reads, WebSocket upgrades) and fails it
  with `notConnectedToInternet`, the error iOS gives in airplane mode, before anything leaves
  the phone; going down also cancels what is in flight. While the network is up the protocol
  declines every request and the system's stack carries it. No business logic knows.
- **The start.** The run waits for the first answer about the `Hello` over HTTP before its
  first step, as a phone in use would have had it long before: it decides whether the first
  conversation travels in pieces.

## Not covered

- **Bluetooth**: no lost packets, stalls or bursts, no MTU negotiation, no reconnection by iOS.
- **The pendant's memory**: always empty. Audio played while disconnected is dropped and
  logged, where the real pendant would keep it and the app would read it on return.
- **iOS**: the app stays in the foreground; background suspension, state restoration, an app
  killed mid-conversation are not scripted.
- **The real radio and network**: an outage is an instant, total one. A request cut in flight
  fails as cancelled, not as a reset connection; slow, lossy or switching networks are not
  simulated.
- LED and vibration writes are taken and do nothing; battery and charging stay fixed.
