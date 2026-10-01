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

## Layout

See `RECREATE.md` for the full specification, including the list of silent failures the code guards
against. Source files follow the layout given there.
