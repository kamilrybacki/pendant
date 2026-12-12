<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon.dark.png">
    <img src="docs/images/icon.light.png" width="112" alt="">
  </picture>
</p>

<h1 align="center">pendant</h1>

<p align="center">An iOS app for the Omi CV1 pendant that streams what it hears to your own server instead of the Omi cloud.</p>

<p align="center">

**English** · [Italiano](README.it.md)

</p>

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/home.rec.dark.en.png">
        <img src="docs/images/home.rec.light.en.png" width="250" alt="Now: the recorder display while recording">
      </picture>
      <br><sub><b>Now</b>: the recorder, its level and the day so far</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/today.dark.en.png">
        <img src="docs/images/today.light.en.png" width="250" alt="Today: the day’s conversations and their state">
      </picture>
      <br><sub><b>Today</b>: every conversation of the day, with its bookmarks</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/transcript.dark.en.png">
        <img src="docs/images/transcript.light.en.png" width="250" alt="Transcript: speakers, times, search and timeline">
      </picture>
      <br><sub><b>Transcript</b>: read back from the server, with search</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/ob.welcome.dark.en.png">
        <img src="docs/images/ob.welcome.light.en.png" width="250" alt="First launch: the welcome screen">
      </picture>
      <br><sub><b>First launch</b>: Bluetooth, pendant, server and notifications, step by step</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/home.offline.dark.en.png">
        <img src="docs/images/home.offline.light.en.png" width="250" alt="Now, paused, while the pendant’s memory downloads">
      </picture>
      <br><sub><b>Pendant’s memory</b>: what it recorded away from the phone reaches the server too</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/page.controls.dark.en.png">
        <img src="docs/images/page.controls.light.en.png" width="250" alt="Outside the app: the Live Activity and the shortcuts">
      </picture>
      <br><sub><b>Outside the app</b>: Dynamic Island, lock screen, Action button</sub>
    </td>
  </tr>
</table>

<p align="center"><sub>Screenshots from the simulator's demo scenes, in the Casio theme.</sub></p>

## Why

The Omi pendant is a good microphone to wear, but its app sends every conversation to Omi's
cloud. pendant replaces that app: it talks to the pendant over Bluetooth, decodes the audio on
the phone and sends it to a server you choose, where it is kept and transcribed. The phone
keeps audio only until the server has it.

- Recording only on request: every connection starts paused, a double tap on the pendant
  starts and stops a conversation, a single tap marks a moment.
- Pause, resume and bookmarks also from the Action button, Control Center, the lock screen and
  a Live Activity in the Dynamic Island.
- Transcripts come back from the server and are read on the phone, with the speakers, the
  bookmarks in place and a search.
- What the pendant records away from the phone is downloaded when it comes back and sent to
  the server; what it recorded while you had paused is deleted.
- With a server that takes them, conversations travel in pieces of about a minute, each kept
  on the phone until the server confirms it: a network that drops loses nothing and splits
  nothing.
- A warning when the pendant is on without recording, since that drains its battery.
- Themes for the recorder display, light and dark.

The interface is in English and Italian, following the phone's language.

## How it works

```mermaid
flowchart LR
  P["Omi CV1 pendant"] -- "Bluetooth, Opus" --> A["pendant app<br>on the iPhone"]
  A -- "WebSocket, PCM<br>or pieces, HTTP" --> S["your server"]
  S -- "transcripts" --> A
  P -. "its memory, back in range" .-> A
  A -. "offline pieces, HTTP" .-> S
```

Each copy of the audio is deleted only once the next one holds it: the pendant's memory once
the bytes are on the phone, the phone's once the server has them. Without network the live
audio waits on the phone: in a queue of configurable length when it streams, in files until
the server confirms each piece when it travels in pieces. Details in the
[architecture](docs/ARCHITECTURE.md).

## Requirements

- An Omi CV1 pendant on firmware 3.0.21, forgotten in the Omi app (iOS shares a pendant
  between apps, and the Omi app would get the audio too).
- An iPhone on iOS 26 and a Mac with Xcode; a free Apple account is enough, but the app then
  expires after 7 days.
- A server that speaks [the protocol](docs/PROTOCOL.md): at the least PCM frames over a
  WebSocket with a token and `CloseStream` to end a conversation; transcripts back, deletion,
  the pendant's offline audio and conversations in pieces are additions a server declares.
  The maintainer runs it on Nexus, a personal data platform.

## Install

From `app/`:

```sh
brew install xcodegen
make run          # the first time it creates Local.xcconfig and stops
# set DEVELOPMENT_TEAM in Local.xcconfig, then
make run          # generate the project, build, install and launch on the connected iPhone
```

The Team ID is the OU of the "Apple Development" certificate in the keychain. The first launch
walks through Bluetooth, pairing the pendant, the server address and token, and notifications.

Other commands: `make help`. Without an iPhone, `make sim SCENE=home.rec` opens the app in the
simulator on a demo scene (`THEME=casio.orange` and `LANG=en` pick theme and language,
`SIMULATOR=<name>` the simulator), `make readme-images` shoots the screenshots above,
`make sim-pendant SERVER_WS=<url> TOKEN_FILE=<file>` plays a scenario with a simulated pendant
in the simulator against a server ([simulated pendant](docs/features/simulated-pendant.md)),
and `make test` runs the logic tests.

## Status

In daily use since November 2026 (milestone M7). The pendant's offline memory (M9) is done on
both sides and being checked on real downloads; conversations in confirmed pieces (M9b) are
done in the app and wait for the server's side; next, the pendant's state reported to the
server (M8). See the [roadmap](docs/ROADMAP.md).

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Server protocol](docs/PROTOCOL.md)
- [Decisions](docs/DECISIONS.md)
- [Conventions](docs/CONVENTIONS.md)
- [Roadmap](docs/ROADMAP.md)
- [Archived DIY pendant](docs/archive/ARCHITECTURE-diy.md), in Italian: the ESP32-S3 project
  this one replaced

## License

MIT, see [LICENSE](LICENSE). The Archivo typeface keeps the SIL Open Font License, and the
Omi Bluetooth protocol is credited to Based Hardware under their MIT license.
