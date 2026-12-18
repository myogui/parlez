# AGENTS.md

Guidance for coding agents working in this repository. README.md is the user's view (requirements, setup, menu, config); RECREATE.md is the specification the app was built from, and its "Traps" section is the most important thing to read before changing any audio, transcription or summary code.

## What this is

Parlez is a macOS menu bar app in Swift and AppKit that records calls as two tracks (your microphone, and the call app's audio through a Core Audio process tap), transcribes them with whisper.cpp, writes a Markdown note, summarises it with ollama and can file it into an Obsidian vault. Everything runs on the machine; the only network traffic is ollama on localhost and the one-time model download.

## Build

- There is no Xcode project and no Swift package. `scripts/build.sh` compiles every file under `Sources/` in one `swiftc` call, links the whisper.cpp static libraries and bundles an ad-hoc signed `build/Parlez.app`. A new source file is picked up on its own; a new framework goes on the `swiftc` line.
- `./bootstrap.sh` is the one-time setup: it initialises the `vendor/whisper.cpp` submodule, builds it with Metal and fetches the model into `models/`. After that, `scripts/build.sh` alone rebuilds the app in a few seconds.
- The linker warns that the whisper.cpp objects were built for a newer macOS than the 14.2 target. That is expected and harmless.
- The build writes the checkout's path into the bundle (`ParlezRootPath` in `Info.plist`), and `Config.rootDirectory` uses it to find `models/` from an installed copy. `PARLEZ_ROOT` overrides it. Do not copy the model into the bundle.
- The app is ad-hoc signed, so every rebuild is a new app to macOS: microphone, system audio and notification permissions are asked again after installing a new build.

## Checking a change

There is no unit test suite. Changes are checked through the CLI modes of the binary, `build/Parlez.app/Contents/MacOS/Parlez` (the full list is in README.md):

- `--transcribe <file.wav>` and `--process <folder>` for transcription and the pipeline.
- `--summarize`, `--identify` and `--file <folder>` to redo one stage on an existing recording.
- `--live <folder>` replays a recording through the live transcript.
- `--taptest`, `--selftest` and `--endtest` exercise the capture and the call-end detector. They record real audio and play sound through the speakers, so only run them when the user is not on a call.
- `--check` says whether ollama is reachable.

RECREATE.md's "What to verify before trusting it" lists the checks that caught the bugs which mattered: compare audible seconds rather than length, test the rate correction against a bursty source, and test a device change mid-recording.

## Careful with the user's data

The CLI and the app read and write the real settings and data; there is no test home to redirect them to.

- Settings, saved voices and the log are in `~/.config/parlez/` (`config.json`, `voiceprints.json`, `parlez.log`). Notes are in `~/Documents/Parlez`, recordings in `~/Documents/Parlez/Recordings/<session>/`, live transcripts in `~/Documents/Parlez/Live/`.
- `--process`, `--summarize`, `--identify` and `--file` rewrite the recording folder they are given, and `--file` writes into the user's Obsidian vault. Work on a copy of a recording folder, placed outside `Recordings/` so the app does not adopt it, unless the user asks otherwise.
- `session.json` stores absolute paths. Moving the data folders means rewriting them.
- Recordings are private meetings. Do not quote transcripts or notes outside the conversation, and never commit audio, notes, `config.json` or voiceprints. `.gitignore` already keeps `build/`, models, wavs, `.venv/` and `.onnx` files out.
- Before quitting or replacing the running app, check that it is not recording: `~/Documents/Parlez/Live/current` exists while a call is being recorded with the live transcript on, and the log's last lines say whether a session is open.

## Layout

```
Sources/main.swift            the CLI modes, else the menu bar app
Sources/AppDelegate.swift     menu and wiring
Sources/Core/                 config, call detection, sessions, the pipeline, the live transcript
Sources/Audio/                microphone and process tap recorders, wav files, import
Sources/Transcribe/           the whisper.cpp bridge
Sources/Speakers/             voiceprints and clustering
Sources/Notes/                Markdown note, summariser, vault filing
Sources/UI/                   panels, overlay, notifications
helpers/embed_speakers.py     speaker embeddings, called as a command (JSON in, JSON out)
helpers/live_follow.sh        prints the live transcript of the call being recorded
```

## Conventions

- Every config struct decodes key by key with a fallback to its default. Keep that pattern for any new setting: the synthesised decoder throws on the first missing key, and every config already on disk would then fall back to defaults without a word. Add the setting to the table in RECREATE.md and, if it is user-facing, to README.md.
- Never do Core Audio or `AVAudioEngine` setup or teardown on the main thread, and never allocate or block in an IOProc. RECREATE.md explains the freezes and deadlocks this prevents.
- Write `session.json` after each state change, and write the note before summarising, so a crash or a dead ollama never costs a transcript.
- The summariser's output is cleaned up after the fact (owners, checkboxes, titles). When the model misbehaves, prefer a cleanup rule or a narrower question over a longer prompt; the vault merge asks the model only which bullets are already covered and assembles the note itself.
- Python and ONNX stay in `helpers/`, behind a command, so the Swift build never depends on them.
- Keep RECREATE.md in step with the code: it is meant to rebuild the app from scratch, so a new trap goes in its "Traps" section.
