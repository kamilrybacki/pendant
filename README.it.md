<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon.dark.png">
    <img src="docs/images/icon.light.png" width="112" alt="">
  </picture>
</p>

<h1 align="center">pendant</h1>

<p align="center">Un'app iOS per il ciondolo Omi CV1 che manda quello che sente al tuo server, invece che al cloud di Omi.</p>

<p align="center">

[English](README.md) · **Italiano**

</p>

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/home.rec.dark.it.png">
        <img src="docs/images/home.rec.light.it.png" width="250" alt="Adesso: il display del registratore mentre registra">
      </picture>
      <br><sub><b>Adesso</b>: il registratore, il livello e la giornata fin qui</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/today.dark.it.png">
        <img src="docs/images/today.light.it.png" width="250" alt="Oggi: le conversazioni della giornata e il loro stato">
      </picture>
      <br><sub><b>Oggi</b>: ogni conversazione del giorno, coi suoi segnalibri</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/transcript.dark.it.png">
        <img src="docs/images/transcript.light.it.png" width="250" alt="Trascrizione: persone, orari, ricerca e linea del tempo">
      </picture>
      <br><sub><b>Trascrizione</b>: riletta dal server, con la ricerca</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/ob.welcome.dark.it.png">
        <img src="docs/images/ob.welcome.light.it.png" width="250" alt="Primo avvio: la schermata di benvenuto">
      </picture>
      <br><sub><b>Primo avvio</b>: Bluetooth, ciondolo, server e notifiche, un passo alla volta</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/home.offline.dark.it.png">
        <img src="docs/images/home.offline.light.it.png" width="250" alt="Adesso, in pausa, mentre scarica la memoria del ciondolo">
      </picture>
      <br><sub><b>Memoria del ciondolo</b>: anche quello che ha registrato lontano dal telefono arriva al server</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/page.controls.dark.it.png">
        <img src="docs/images/page.controls.light.it.png" width="250" alt="Fuori dall'app: l'attività in tempo reale e le scorciatoie">
      </picture>
      <br><sub><b>Fuori dall'app</b>: Dynamic Island, blocco schermo, tasto Azione</sub>
    </td>
  </tr>
</table>

<p align="center"><sub>Schermate dalle scene demo del simulatore, col tema Casio.</sub></p>

## Perché

Il ciondolo Omi è un buon microfono da indossare, ma la sua app manda ogni conversazione al
cloud di Omi. pendant sostituisce quell'app: parla col ciondolo via Bluetooth, decodifica
l'audio sul telefono e lo manda a un server scelto da te, dove viene conservato e trascritto.
Il telefono tiene l'audio solo finché il server non ce l'ha.

- Registra solo quando lo chiedi: ogni collegamento parte in pausa, un doppio tocco sul
  ciondolo apre e chiude una conversazione, un tocco singolo segna un momento.
- Pausa, ripresa e segnalibri anche dal tasto Azione, dal Centro di Controllo, dal blocco
  schermo e da un'attività in tempo reale nella Dynamic Island.
- Le trascrizioni tornano dal server e si leggono sul telefono, con chi parla, i segnalibri al
  loro posto e la ricerca.
- Quello che il ciondolo registra lontano dal telefono viene scaricato quando torna e mandato
  al server; quello registrato mentre eri in pausa viene cancellato.
- Con un server che le accetta, le conversazioni viaggiano in pezzi di circa un minuto, e
  ognuno resta sul telefono finché il server non lo conferma: se la rete cade non si perde
  niente e la conversazione non si spezza.
- Un avviso quando il ciondolo è acceso senza registrare, perché così consuma batteria.
- Temi per il display del registratore, in chiaro e in scuro.

L'interfaccia è in inglese e in italiano, secondo la lingua del telefono.

## Come funziona

```mermaid
flowchart LR
  P["ciondolo Omi CV1"] -- "Bluetooth, Opus" --> A["app pendant<br>sull'iPhone"]
  A -- "WebSocket, PCM<br>o pezzi, HTTP" --> S["il tuo server"]
  S -- "trascrizioni" --> A
  P -. "la sua memoria, al ritorno" .-> A
  A -. "pezzi offline, HTTP" .-> S
```

Ogni copia dell'audio si cancella solo quando la successiva ce l'ha: la memoria del ciondolo
quando i byte sono sul telefono, quella del telefono quando li ha il server. Senza rete l'audio
dal vivo aspetta sul telefono: in una coda di lunghezza configurabile quando va in streaming, in
file finché il server non conferma ogni pezzo quando viaggia a pezzi. I dettagli sono
nell'[architettura](docs/ARCHITECTURE.md).

## Requisiti

- Un ciondolo Omi CV1 col firmware 3.0.21, dimenticato nell'app Omi (iOS condivide un ciondolo
  fra le app, e anche l'app Omi riceverebbe l'audio).
- Un iPhone con iOS 26 e un Mac con Xcode; basta un account Apple gratuito, ma allora l'app
  scade dopo 7 giorni.
- Un server che parli [il protocollo](docs/PROTOCOL.md): come minimo frame PCM su un
  WebSocket con un token e `CloseStream` per chiudere una conversazione; trascrizioni di
  ritorno, cancellazione, audio offline del ciondolo e conversazioni a pezzi sono aggiunte che
  il server dichiara. Chi mantiene il progetto lo fa girare su Nexus, una piattaforma dati
  personale.

## Installazione

Da `app/`:

```sh
brew install xcodegen
make run          # la prima volta crea Local.xcconfig e si ferma
# imposta DEVELOPMENT_TEAM in Local.xcconfig, poi
make run          # genera il progetto, compila, installa e avvia sull'iPhone collegato
```

Il Team ID è l'OU del certificato "Apple Development" nel portachiavi. Il primo avvio guida
fra Bluetooth, abbinamento del ciondolo, indirizzo e token del server, notifiche.

Gli altri comandi: `make help`. Senza iPhone, `make sim SCENE=home.rec` apre l'app nel
simulatore su una scena demo (`THEME=casio.orange` e `LANG=it` scelgono tema e lingua,
`SIMULATOR=<nome>` il simulatore), `make readme-images` scatta le schermate qui sopra,
`make sim-pendant SERVER_WS=<url> TOKEN_FILE=<file>` fa girare uno scenario con un ciondolo
simulato nel simulatore, contro un server
([ciondolo simulato](docs/features/simulated-pendant.md), in inglese), e `make test` lancia i
test della logica.

## Stato

In uso ogni giorno da novembre 2026 (milestone M7). La memoria offline del ciondolo (M9) è
fatta da entrambe le parti e si sta verificando sugli scaricamenti veri; le conversazioni in
pezzi confermati (M9b) sono fatte nell'app e aspettano la parte del server; il prossimo passo è
lo stato del ciondolo mandato al server (M8). Vedi la [roadmap](docs/ROADMAP.md).

## Documentazione

- [Architettura](docs/ARCHITECTURE.md)
- [Protocollo del server](docs/PROTOCOL.md)
- [Decisioni](docs/DECISIONS.md)
- [Convenzioni](docs/CONVENTIONS.md)
- [Roadmap](docs/ROADMAP.md)
- [Ciondolo fai-da-te archiviato](docs/archive/ARCHITECTURE-diy.md), in italiano: il progetto
  su ESP32-S3 che questo ha sostituito

## Licenza

MIT, vedi [LICENSE](LICENSE). Il carattere Archivo resta con la SIL Open Font License, e il
protocollo Bluetooth di Omi è riconosciuto a Based Hardware con la loro licenza MIT.
