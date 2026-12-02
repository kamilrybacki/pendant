#!/usr/bin/env python3
"""
Runs the simulated pendant in the iOS Simulator (docs/features/simulated-pendant.md).

Usage, through the Makefile (`make sim-pendant`):
  simulate.py audio OUT
      Generates a sample recording with `say` and `ffmpeg`: Ogg Opus, mono, 16 kHz, 20 ms
      frames, as the pendant sends it. A synthetic voice, never a person's.
  simulate.py run --sim UDID --bundle ID --server URL --token-file FILE --scenario FILE
                  --audio FILE --out DIR
      Gives the installed app the server credentials, the scenario and the audio, launches it
      with `-simulate`, follows its log until the run writes its `simulation done` (or
      `failed`) line, then copies the log and the app's state to a folder under DIR and prints
      what the uploads did and the submissions the server returned.

Standard library only; the app must already be installed on the booted simulator.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

# The folder in the app's Documents that `-simulate` names.
FOLDER = "simulation"
# Log kinds worth following live.
FOLLOWED = {
    "simulation", "capture", "connected", "disconnected", "button", "helloHTTP", "offlineUpload",
    "offlineRejected", "livePiece", "liveSegmentFailed", "uplink", "uplinkOpen", "uplinkFailed",
    "uplinkStop", "transport", "credentials", "submission", "submissionFailed",
}
# Seconds the run may take past its scenario and drain, for the app's launch and the last
# upload, before the wait gives up.
MARGIN = 180

SAMPLE_TEXT = (
    "Questa è una conversazione simulata, registrata da una voce sintetica per provare il "
    "percorso dell'audio dal ciondolo al server. Il ciondolo manda l'audio al telefono, il "
    "telefono lo tiene in pezzi da un minuto e li carica uno alla volta, finché il server non "
    "li conferma. Se la rete cade, i pezzi aspettano sul telefono e partono quando torna. Se "
    "il ciondolo si allontana per poco, la conversazione riprende dove si era fermata. Adesso "
    "contiamo fino a dieci, così si capisce dove siamo: uno, due, tre, quattro, cinque, sei, "
    "sette, otto, nove, dieci. Poi una frase sul tempo: oggi a Milano il cielo è coperto e fa "
    "freddo, ma nel pomeriggio dovrebbe uscire il sole. Fine del testo, si ricomincia da capo."
)


def generate_audio(out: Path) -> None:
    """Writes the sample recording to `out`."""
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        aiff = Path(tmp) / "sample.aiff"
        voices = subprocess.run(["say", "-v", "?"], capture_output=True, text=True).stdout
        voice = ["-v", "Alice"] if any(v.startswith("Alice ") for v in voices.splitlines()) else []
        subprocess.run(["say", *voice, "-o", str(aiff), SAMPLE_TEXT], check=True)
        subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(aiff), "-ac", "1", "-ar", "16000",
             "-c:a", "libopus", "-b:a", "32k", "-application", "voip", "-frame_duration", "20",
             str(out)],
            check=True)
    print(f"Sample audio in {out}")


def container(sim: str, bundle: str) -> Path:
    """The app's data container on the simulator."""
    out = subprocess.run(
        ["xcrun", "simctl", "get_app_container", sim, bundle, "data"],
        capture_output=True, text=True, check=True).stdout.strip()
    return Path(out)


def events(log: Path, offset: int) -> tuple[list[dict], int]:
    """The whole log lines after `offset`, and the offset after them."""
    if not log.exists():
        return [], offset
    with log.open("rb") as f:
        f.seek(offset)
        data = f.read()
    end = data.rfind(b"\n") + 1
    lines = [json.loads(line) for line in data[:end].splitlines() if line.strip()]
    return lines, offset + end


def follow(log: Path, offset: int, pid: int, timeout: float) -> tuple[list[dict], str | None]:
    """Prints the followed log lines until the run's last line; returns every line seen and
    that last line, None when the app died or the time ran out."""
    seen: list[dict] = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        lines, offset = events(log, offset)
        for e in lines:
            seen.append(e)
            if e["kind"] in FOLLOWED:
                print(f"  {e['at'][11:19]}  {e['kind']:<16} {e['detail']}", flush=True)
            if e["kind"] == "simulation" and e["detail"].startswith(("done", "failed")):
                return seen, e["detail"]
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            print("The app is no longer running.", file=sys.stderr)
            return seen, None
        time.sleep(1)
    print(f"No end of the run after {int(timeout)} s.", file=sys.stderr)
    return seen, None


def report(seen: list[dict], last: str | None) -> None:
    """What the uploads did, from the log."""
    uploads = [e["detail"] for e in seen if e["kind"] == "offlineUpload"]
    answered = [u for u in uploads if ", HTTP " in u]
    failed = [u for u in uploads if ", HTTP " not in u]
    by_status: dict[str, int] = {}
    for u in answered:
        status = u.split(", HTTP ")[1].split(",")[0]
        by_status[status] = by_status.get(status, 0) + 1
    print()
    print(f"Uploads: {len(uploads)} attempts, answered " + (
        ", ".join(f"HTTP {s} x{n}" for s, n in sorted(by_status.items())) or "never"
    ) + f", {len(failed)} failed without an answer")
    print(f"  with more true: {sum(', more true' in u for u in answered)}, "
          f"with continues: {sum(', continues ' in u for u in answered)}")
    if last and last.startswith("done"):
        ids = last.split("submissions ", 1)[1].split(",")[0].split()
        ids = [] if ids == ["none"] else ids
        print("Submissions: " + (" ".join(ids) if ids else "none"))
    else:
        print(f"Run ended without its done line: {last or 'see the log'}")


def run(args: argparse.Namespace) -> int:
    scenario = json.loads(Path(args.scenario).read_text())
    steps_seconds = sum(s.get("seconds", 0) for s in scenario["steps"]
                        if s.get("do") in ("play", "wait"))
    timeout = steps_seconds + scenario.get("drainTimeout", 900) + MARGIN

    data = container(args.sim, args.bundle)
    documents = data / "Documents"
    folder = documents / FOLDER
    folder.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(args.scenario, folder / "scenario.json")
    shutil.copyfile(args.audio, folder / "audio.ogg")
    # The app moves the credentials to its keychain at launch and deletes the file.
    token = Path(args.token_file).read_text().strip()
    (documents / "bootstrap.json").write_text(json.dumps({"url": args.server, "token": token}))

    log = documents / "probe.jsonl"
    offset = log.stat().st_size if log.exists() else 0
    launched = subprocess.run(
        ["xcrun", "simctl", "launch", "--terminate-running-process", args.sim, args.bundle,
         "-simulate", FOLDER],
        capture_output=True, text=True, check=True).stdout
    pid = int(launched.strip().rsplit(":", 1)[1])
    print(f"Launched (pid {pid}); the run takes about {int(steps_seconds)} s, "
          f"then waits for the uploads.", flush=True)
    seen, last = follow(log, offset, pid, timeout)
    subprocess.run(["xcrun", "simctl", "terminate", args.sim, args.bundle], capture_output=True)

    out = Path(args.out) / datetime.now().strftime("%Y%m%d-%H%M%S")
    out.mkdir(parents=True, exist_ok=True)
    support = data / "Library" / "Application Support"
    for source, name in [
        (log, "probe.jsonl"),
        (support / "conversations.json", "conversations.json"),
        (support / "offline" / "manifest.json", "manifest.json"),
    ]:
        if source.exists():
            shutil.copyfile(source, out / name)
    report(seen, last)
    print(f"Log and state in app/{out}")
    return 0 if last and last.startswith("done") else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    sub = parser.add_subparsers(dest="command", required=True)
    audio = sub.add_parser("audio")
    audio.add_argument("out")
    r = sub.add_parser("run")
    for name in ("sim", "bundle", "server", "token-file", "scenario", "audio", "out"):
        r.add_argument(f"--{name}", required=True)
    args = parser.parse_args()
    if args.command == "audio":
        generate_audio(Path(args.out))
        return 0
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
