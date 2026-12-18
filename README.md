# Parlez

A macOS meeting recorder that runs entirely on your machine. It notices when a call starts, records your microphone and the call audio as two separate tracks, transcribes both with whisper.cpp, writes a Markdown note and summarises it with a local ollama model.

## Requirements

- An Apple Silicon Mac on macOS 14.2 or later. The call audio is captured with a process tap, which first appeared in 14.2, and the build targets arm64.
- The Xcode command line tools, for `swiftc` and `codesign`: `xcode-select --install`.
- cmake, to build whisper.cpp: `brew install cmake`.
- ollama, running as a service, with the summary model pulled. Parlez talks to it on `http://127.0.0.1:11434` and never starts it itself.
- About 600 MB for the whisper model, and 5 GB for the default summary model (`qwen3:8b`).
- Optional: Python 3 with onnxruntime and numpy, to tell the voices on the far side apart (see Speaker identification below).
- Optional: ffmpeg, to import recordings in formats macOS cannot read on its own.

Transcription works without ollama. Without it, though, a note has no title, no summary and is never filed into the vault, so treat it as part of the install.

## Setup

First install ollama, start it as a service so it comes back after a reboot, and pull the model Parlez uses by default:

```
brew install ollama
brew services start ollama
ollama pull qwen3:8b
```

Then clone the repo with its whisper.cpp submodule and run the bootstrap. It builds whisper.cpp with Metal, downloads the whisper model (574 MB) into `models/` and builds the app into `build/Parlez.app`:

```
git clone --recursive https://github.com/myogui/parlez.git
cd parlez
./bootstrap.sh
```

To keep the app somewhere stable, copy it to `~/Applications` and open it from there. It finds the whisper model through the checkout's path, which the build writes into the bundle, so leave the checkout where it is:

```
ditto build/Parlez.app ~/Applications/Parlez.app
open ~/Applications/Parlez.app
```

Parlez lives in the menu bar and has no Dock icon. On first launch macOS asks for Microphone access, and for System Audio Recording the first time a call is recorded. The app is ad-hoc signed, so every rebuild is a new app to macOS and these permissions are asked again. Allow notifications too, and set Parlez to "Alerts" in System Settings › Notifications, since the questions after a call arrive that way.

To check the summariser from a terminal, run `build/Parlez.app/Contents/MacOS/Parlez --check`. It says whether ollama answers and has the model, and what to run if not. If you would rather use a bigger model, pull it and set `summarizer.model` in the config; `summarizer.backend` can also be `command`, to summarise through any program that reads a prompt (such as `claude -p`), or `none`.

If the summariser cannot be reached while the app runs, a warning appears at launch, when a recording starts, and when a note finishes without a summary, and it stays in the menu until a check passes. Once ollama is back, "Retry Missing Summaries" in the menu summarises and files every finished recording that has none.

Settings live in `~/.config/parlez/config.json` and reload from the menu. By default Parlez asks before recording a detected call and stops when the call ends; both are toggles in the menu ("Auto-record Calls", "Auto-stop When Call Ends") and `autoRecord` / `autoStopOnCallEnd` in the config. Notes go to
`~/Documents/Parlez`, audio and segments to `~/Documents/Parlez/Recordings/<session>/`.

To record something you play rather than a call, such as a Teams meeting recap or a video, pick **Record Audio Output** in the menu. Parlez then records everything the Mac plays, leaves the microphone off so the sound from your speakers is not picked up twice, and keeps going until you stop it from the menu or the overlay. **Import Recording…** takes a file recorded elsewhere, such as on a phone, and Parlez also picks up any folder in Recordings that holds an audio file and no `session.json`.

## CLI

```
Parlez --selftest [seconds]      record both tracks briefly, report peak levels
Parlez --taptest <file.wav>      play a file through afplay, tap it, compare audible seconds
Parlez --transcribe <file.wav>   transcribe any wav
Parlez --process <folder>        redo everything from the audio in a recording folder
Parlez --import <file|folder>    transcribe a recording made elsewhere, such as on a phone
Parlez --summarize <folder>      redo just the summary
Parlez --identify <folder>       redo speaker identification and the summary
Parlez --file <folder>           redo just the filing into the vault
Parlez --live <folder>           replay a recording through the live transcript, chunk by chunk
Parlez --check                   is the summariser (ollama) reachable, and which recordings lack a summary
Parlez --overlay [seconds]       preview the recording capsule
Parlez --endtest                 record with a watched app idle, check the detector sees the call end
```

The binary is `build/Parlez.app/Contents/MacOS/Parlez`. Run it from anywhere; the checkout path is
written into the bundle at build time so the model is found without a working directory.

## Speaker identification

Far-end voices are split and recognised only when `speakers.embedderCommand` is set. The helper in `helpers/embed_speakers.py` does it with a WeSpeaker ONNX model, taking JSON in and giving JSON out. Homebrew's Python refuses a global `pip install`, so give the helper a virtual environment of its own and download the model next to it:

```
python3 -m venv helpers/.venv
helpers/.venv/bin/pip install onnxruntime numpy
helpers/.venv/bin/python3 helpers/embed_speakers.py --download
```

Then point the config at both, with absolute paths:

```json
"speakers": {
  "embedderCommand": ["/path/to/parlez/helpers/.venv/bin/python3", "/path/to/parlez/helpers/embed_speakers.py"]
}
```

## Filing into an Obsidian vault

With a `vault` section in the config, a finished summary is filed into your meeting notes instead of staying in `~/Documents/Parlez`. A panel lists the notes from the same day (the one you edited during the call is preselected) and the projects to link; "New note" creates one named `YYYY-MM-DD - <title>` in the vault's Meeting Note shape, filed under `YYYY/MM/` in the meetings folder the way the vault's template does it. Same-day notes are looked for in that month folder and loose at the top. Your hand-written lines are kept word for word; the model only says which generated bullets they already cover, and the rest is appended under Discussion, Decisions and Action items. Speakers become `[[Contact]]` links when a note of that name exists in the contacts folder, action owners too, and the full transcript moves to `Transcripts/` next to the notes, linked from the `transcript` field.

```json
"vault": {
  "enabled": true,
  "meetingsDirectory": "~/Documents/Notes/05 Meetings",
  "projectsDirectory": "~/Documents/Notes/02 Projects",
  "contactsDirectory": "~/Documents/Notes/03 Contacts",
  "transcriptsDirectory": "",
  "askBeforeFiling": true
}
```

Both post-call questions arrive as macOS notifications rather than windows: "N unknown voices" with **Name Voices…** (opens the naming panel) or **Dismiss**, and "File <title>?" with **Save** (files into the preselected note and project shown in the notification), **Choose…** (opens the filing panel) or **Dismiss**. Clicking the notification itself opens the panel. If you leave the filing notification for 14 minutes, Parlez saves into the suggested note and project; an unanswered voices notification keeps the placeholders. **Unfiled Notes…** in the menu lists every summarised meeting that never reached the vault, newest first: **File…** opens the filing panel for it, **Hide** takes it off the list for good. Set Parlez to "Alerts" in System Settings › Notifications to keep them on screen until answered. When notifications are not allowed, the panels open directly as before.

`askBeforeFiling: false` files silently into the preselected note, or a new one. `Parlez --file <folder>` redoes the filing for a recording whose summary exists; it offers the note it was filed into before, and filing twice does not duplicate anything.

## Live transcript

Tick **Live Transcript** in the menu (`live.enabled`) and Parlez also transcribes the call while it is on: every 20 seconds it takes what each track gained, cuts it at a pause, and appends the lines to `~/Documents/Parlez/Live/<session>.jsonl`, about half a minute behind the conversation. `~/Documents/Parlez/Live/current` holds the path of the file being written while a call is recorded. The note after the call is made exactly as before, from the full recording.

`helpers/live_follow.sh` waits for a call, prints `[HH:MM:SS] Speaker: text` per line, and exits when the call ends. A Claude Code session runs it under its Monitor tool (the `call-assist` skill in `~/.claude/skills/`) to check what is said against the vault during the call. `Parlez --live <folder>` replays a finished recording the same way, to test the cut points or a smaller `live.modelPath`.

```json
"live": {
  "enabled": true,
  "intervalSeconds": 20,
  "directory": "~/Documents/Parlez/Live",
  "modelPath": ""
}
```

## Layout

See `RECREATE.md` for the full specification, including the list of silent failures the code guards
against. Source files follow the layout given there.

## License

MIT, see `LICENSE`. whisper.cpp, vendored as a submodule, is MIT as well. The models are downloaded separately and keep their own licenses: the Whisper weights are MIT, Qwen3 is Apache 2.0, and the WeSpeaker model comes from the WeSpeaker project on Hugging Face.
