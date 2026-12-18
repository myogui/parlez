# Parley

A macOS meeting recorder that runs entirely on your machine. It notices when a call starts, records
your microphone and the call audio as two separate tracks, transcribes both with whisper.cpp, writes a
Markdown note and summarises it with a local ollama model.

Requires macOS 14.2 or later (process taps), Xcode command line tools, cmake, and ollama.

## Setup

```
./bootstrap.sh          # builds whisper.cpp with Metal, fetches the model, builds the app
open build/Parley.app
```

On first launch macOS asks for Microphone access, and for System Audio Recording the first time a
call is recorded. The app is ad-hoc signed, so every rebuild is a new app to macOS and permissions
reset.

Settings live in `~/.config/parley/config.json` and reload from the menu. By default Parley asks before recording a detected call and stops when the call ends; both are toggles in the menu ("Auto-record Calls", "Auto-stop When Call Ends") and `autoRecord` / `autoStopOnCallEnd` in the config. Notes go to
`~/Documents/Parley`, audio and segments to `~/Documents/Parley/Recordings/<session>/`.

To record something you play rather than a call, such as a Teams meeting recap or a video, pick **Record Audio Output** in the menu. Parley then records everything the Mac plays, leaves the microphone off so the sound from your speakers is not picked up twice, and keeps going until you stop it from the menu or the overlay. **Import Recording…** takes a file recorded elsewhere, such as on a phone, and Parley also picks up any folder in Recordings that holds an audio file and no `session.json`.

Parley does not start ollama; run it as a service (`brew services start ollama`) so it survives a reboot. If the summariser cannot be reached, a warning appears at launch, when a recording starts, and when a note finishes without a summary, and it stays in the menu until a check passes. A note without a summary is not filed into the vault. Once ollama is back, "Retry Missing Summaries" in the menu summarises and files every finished recording that has none; `Parley --check` reports the same from a terminal.

## CLI

```
Parley --selftest [seconds]      record both tracks briefly, report peak levels
Parley --taptest <file.wav>      play a file through afplay, tap it, compare audible seconds
Parley --transcribe <file.wav>   transcribe any wav
Parley --process <folder>        redo everything from the audio in a recording folder
Parley --summarize <folder>      redo just the summary
Parley --identify <folder>       redo speaker identification and the summary
Parley --file <folder>           redo just the filing into the vault
Parley --live <folder>           replay a recording through the live transcript, chunk by chunk
Parley --overlay [seconds]       preview the recording capsule
Parley --endtest                 record with a watched app idle, check the detector sees the call end
```

The binary is `build/Parley.app/Contents/MacOS/Parley`. Run it from anywhere; the checkout path is
written into the bundle at build time so the model is found without a working directory.

## Speaker identification

Far-end voices are split and recognised only when `speakers.embedderCommand` is set. The helper in
`helpers/embed_speakers.py` implements the contract (JSON in, JSON out) with a WeSpeaker ONNX model:

```
python3 -m pip install onnxruntime numpy
python3 helpers/embed_speakers.py --download
```

then set `"embedderCommand": ["python3", "/absolute/path/to/helpers/embed_speakers.py"]`.

## Filing into an Obsidian vault

With a `vault` section in the config, a finished summary is filed into your meeting notes instead of staying in `~/Documents/Parley`. A panel lists the notes from the same day (the one you edited during the call is preselected) and the projects to link; "New note" creates one named `YYYY-MM-DD - <title>` in the vault's Meeting Note shape, filed under `YYYY/MM/` in the meetings folder the way the vault's template does it. Same-day notes are looked for in that month folder and loose at the top. Your hand-written lines are kept word for word; the model only says which generated bullets they already cover, and the rest is appended under Discussion, Decisions and Action items. Speakers become `[[Contact]]` links when a note of that name exists in the contacts folder, action owners too, and the full transcript moves to `Transcripts/` next to the notes, linked from the `transcript` field.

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

Both post-call questions arrive as macOS notifications rather than windows: "N unknown voices" with **Name Voices…** (opens the naming panel) or **Dismiss**, and "File <title>?" with **Save** (files into the preselected note and project shown in the notification), **Choose…** (opens the filing panel) or **Dismiss**. Clicking the notification itself opens the panel. If you leave the filing notification for 14 minutes, Parley saves into the suggested note and project; an unanswered voices notification keeps the placeholders. **Unfiled Notes…** in the menu lists every summarised meeting that never reached the vault, newest first: **File…** opens the filing panel for it, **Hide** takes it off the list for good. Set Parley to "Alerts" in System Settings › Notifications to keep them on screen until answered. When notifications are not allowed, the panels open directly as before.

`askBeforeFiling: false` files silently into the preselected note, or a new one. `Parley --file <folder>` redoes the filing for a recording whose summary exists; it offers the note it was filed into before, and filing twice does not duplicate anything.

## Live transcript

Tick **Live Transcript** in the menu (`live.enabled`) and Parley also transcribes the call while it is on: every 20 seconds it takes what each track gained, cuts it at a pause, and appends the lines to `~/Documents/Parley/Live/<session>.jsonl`, about half a minute behind the conversation. `~/Documents/Parley/Live/current` holds the path of the file being written while a call is recorded. The note after the call is made exactly as before, from the full recording.

`helpers/live_follow.sh` waits for a call, prints `[HH:MM:SS] Speaker: text` per line, and exits when the call ends. A Claude Code session runs it under its Monitor tool (the `call-assist` skill in `~/.claude/skills/`) to check what is said against the vault during the call. `Parley --live <folder>` replays a finished recording the same way, to test the cut points or a smaller `live.modelPath`.

```json
"live": {
  "enabled": true,
  "intervalSeconds": 20,
  "directory": "~/Documents/Parley/Live",
  "modelPath": ""
}
```

## Layout

See `RECREATE.md` for the full specification, including the list of silent failures the code guards
against. Source files follow the layout given there.
