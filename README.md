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

Settings live in `~/.config/parley/config.json` and reload from the menu. Notes go to
`~/Documents/Parley`, audio and segments to `~/Documents/Parley/Recordings/<session>/`.

## CLI

```
Parley --selftest [seconds]      record both tracks briefly, report peak levels
Parley --taptest <file.wav>      play a file through afplay, tap it, compare audible seconds
Parley --transcribe <file.wav>   transcribe any wav
Parley --process <folder>        redo everything from the audio in a recording folder
Parley --summarize <folder>      redo just the summary
Parley --identify <folder>       redo speaker identification and the summary
Parley --file <folder>           redo just the filing into the vault
Parley --overlay [seconds]       preview the recording capsule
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

With a `vault` section in the config, a finished summary is filed into your meeting notes instead of staying in `~/Documents/Parley`. A panel lists the notes from the same day (the one you edited during the call is preselected) and the projects to link; "New note" creates one named `YYYY-MM-DD - <title>` in the vault's Meeting Note shape. Your hand-written lines are kept word for word; the model only says which generated bullets they already cover, and the rest is appended under Discussion, Decisions and Action items. Speakers become `[[Contact]]` links when a note of that name exists in the contacts folder, action owners too, and the full transcript moves to `Transcripts/` next to the notes, linked from the `transcript` field.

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

`askBeforeFiling: false` files silently into the preselected note, or a new one. `Parley --file <folder>` redoes the filing for a recording whose summary exists; it offers the note it was filed into before, and filing twice does not duplicate anything.

## Layout

See `RECREATE.md` for the full specification, including the list of silent failures the code guards
against. Source files follow the layout given there.
