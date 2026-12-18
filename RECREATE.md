# Prompt: build Parley from scratch

Paste everything below the line into a fresh session.

The value here is not the feature list. It is the section called "Traps". Every item in it is a
bug that shipped, ran silently, and cost a real recording before anyone noticed. A build that
skips that section will reproduce all of them.

---

Build me a macOS meeting recorder called Parley. It runs entirely on my machine. No cloud, no
subscription, no bot joining the call.

It notices when a call starts, records my microphone and the call audio as two separate tracks,
transcribes both with Whisper, writes a Markdown note, and summarises it in the background.

## Platform and stack

- macOS 14.2 or later. Process taps need 14.2.
- Swift, AppKit, menu bar app with no Dock icon. No Xcode project. One `swiftc` invocation in a
  shell script, linking whisper.cpp static libraries.
- whisper.cpp vendored as a git submodule under `vendor/`, built with Metal.
- ollama on localhost for summaries.
- Nothing talks to the network except ollama and the one-time model download.

## Pipeline

```
call detected ──► record ──► transcribe ──► identify ──► note ──► summarise
  power           mic.wav     whisper.cpp   voiceprints  Markdown  ollama
  assertion    +  call.wav    (Metal)       + your names           (async)
  + CoreAudio     (process tap)
```

Two tracks is the whole trick for speaker attribution. Everything on the mic track is me, by
construction, with no model and no error. Only the far end needs identifying.

## Source layout

```
bootstrap.sh                  clone and build whisper.cpp, fetch the model
scripts/build.sh              the single swiftc invocation, ad-hoc codesign
Sources/
  main.swift                  menu bar app, plus the CLI modes below
  AppDelegate.swift           wiring and menu
  Core/
    Config.swift              settings, tolerant decoding
    CallDetector.swift        the three detection signals
    AudioWatcher.swift        CoreAudio device listeners
    PowerAssertions.swift     IOKit signals and PID attribution
    Session.swift             one call, on disk, resumable
    Pipeline.swift            transcribe, identify, write, summarise
  Audio/
    MicRecorder.swift         the "you" track
    ProcessTapRecorder.swift  the "them" track
    Recorder.swift            both, and the time offset between them
    WavWriter.swift           16 kHz mono in and out
    LevelMeter.swift
    ClipTrimmer.swift         voiced parts of a sample clip
  Transcribe/Whisper.swift    whisper.cpp bridge
  Speakers/
    Voiceprints.swift
    Diarizer.swift            clustering and matching
  Notes/
    MarkdownWriter.swift
    Summarizer.swift          ollama, command, prompt, cleanup
    Vault.swift               filing into an Obsidian vault, frontmatter as text
  UI/
    ActionPanel.swift         the prompt and toasts
    RecordingOverlay.swift    the capsule and its meters
    SpeakerNamingPanel.swift
    FileNotePanel.swift       which vault note to merge into
helpers/embed_speakers.py     the embedding contract
```

## Detection

Three signals, none of which need a permission:

1. CoreAudio says some input device is running (`kAudioDevicePropertyDeviceIsRunningSomewhere`).
2. NSWorkspace says a known meeting app is running.
3. IOKit lists a power assertion named something like "Microsoft Teams Call in progress".

Signals 1 and 2 together, held for `debounceSeconds`, is the ordinary path. Signal 3 alone is
enough, because only a conferencing app names an assertion that way.

`coreaudiod` takes out one power assertion per active audio context and tags it with
`AssertionOnBehalfOfPID`. That is the only way macOS tells you which process is using the
microphone. Use it to attribute audio to an app.

Signal 1 is useless for deciding that a call has ended, because the recorder's own microphone capture keeps the input device "running" for the whole recording. With it, a call lasts until the app quits. Instead read `ResourcesUsed` on the coreaudiod assertions: an entry of `audio-in` names a process holding a microphone context. The call is live while one of those belongs to the call's app, either by a bundle id prefixed with the app's (Teams records in `com.microsoft.teams2.modulehost`) or by a parent chain that reaches the app's pid, or while a call assertion exists. The recorder itself appears in that list whenever its mic engine is up, which doubles as a check that the OS reports resources at all; when it does not, fall back to the device flag. `Parley --endtest` exercises this path without a call. The same list guards detection: a microphone held only by Parley processes (a `--selftest`, a second copy of the app) must not start a recording in a copy that is watching, or the stray recording then never ends.

## Traps

These are the failures that cost real recordings. Each one was silent.

### Microphone capture

Touching `AVAudioEngine.inputNode` or calling `start()` blocks, sometimes for many minutes, when
the input is a Bluetooth headset still negotiating. One build froze the whole app for 37 minutes.
Do setup on a background queue with a deadline, never on the main thread.

Ask for microphone permission at launch, not mid-call. `inputNode` blocks until the prompt is
answered, so asking during a call freezes the recording.

Changing the input device mid-call, which is what happens when someone puts headphones on,
invalidates the input node. The tap stops firing and never resumes. Nothing reports it and the
recording carries on empty. One mic track died 10.9 seconds into a 21-minute call. Listen for
`AVAudioEngineConfigurationChange` and rebuild.

Restarting the same engine does not fix it. `AVAudioEngine` binds to one concrete device when
created and never follows the system default, so every restart fails with `-10868`, format not
supported, for the rest of the call. Re-pointing the AUHAL with
`kAudioOutputUnitProperty_CurrentDevice` does not work either, because the unit is already
initialised. Build a whole new engine.

Installing the tap with an explicit format crashes the app. After two device changes the node's
real format has moved on and `installTap` raises an Objective-C exception Swift cannot catch. Pass
nil and build the converter from the buffers that arrive.

Fill the gap left by a rebuild with silence, so the two tracks stay on one clock. Expect to lose
0.5 to 1 second of your own voice per device change.

### App audio capture

Use `CATapDescription(stereoMixdownOfProcesses:)`, private, `muteBehavior = .unmuted`. Muting
would stop the user hearing the call. Wrap the tap in a private aggregate device whose main
sub-device is the default output, and run an IOProc on the aggregate.

Tap every process belonging to the app, not one. Teams plays call audio from a helper
(`…teams2.modulehost`) while other helpers handle notification sounds, and which one is live
changes during a call.

**`kAudioTapPropertyFormat` lies.** It reports a fixed 48 kHz no matter what hardware is behind
the tap. The IOProc runs on the aggregate device, which runs at the default output's rate. Put on
a Bluetooth headset and hands-free mode drops that whole chain to 16 kHz while the tap still says
48 kHz. Resampling 3:1 audio that is already at the target rate squeezes every 3 seconds of call
into 1 second, and the gap-filling code pads the rest with digital silence. The result transcribes
as fluent, confident nonsense. One 67-minute client meeting came out as "I'm going to check out
the video." repeated 200 times.

The aggregate device's own `kAudioDevicePropertyStreamFormat` also reports 48 kHz, so reading a
property is not enough. Count frames against the clock for the first second and build the
converter from that. Then keep measuring, because hands-free mode engages when the microphone
opens, which is the moment recording starts, and a headset connected mid-call changes the rate
again. Require two consecutive measurement windows to agree before rebuilding, or a tap that
delivers in bursts will trigger a correction to a rate nothing is running at.

Read the buffer layout rather than assuming it. Core Audio delivers stereo either interleaved in
one buffer or planar as one buffer per channel, depending on the device behind the aggregate.
Assuming interleaved and getting planar means striding by two through a mono buffer: every other
sample of the left channel, which writes a file at double speed. It is loud, it looks fine in a
level meter, and it transcribes as confident nonsense.

The IOProc must not allocate or block. Park samples in a lock-protected ring buffer and let a
timer on a separate queue do the conversion and file writing. Count dropped frames and report
them, because a drop shifts every later timestamp on that track.

Core Audio teardown deadlocks against the main run loop. `AudioDeviceStop` round-trips to
coreaudiod, and coreaudiod can need the client's main run loop to answer before it replies.
Stopping from a blocked main thread hangs both sides. Close the wav before the HAL calls.

`withUnsafePointer(to:) { $0 }` lets the pointer escape, so `AVAudioFormat` reads a dangling
address and reports 0 Hz. Build the format inside the closure.

When padding a hole to match wall clock, subtract audio already drained and waiting to be
written. Otherwise the padding writes silence over the moment that audio belongs to and pushes
the whole track late.

Watch for the tap going quiet in the "no buffers at all" sense. A process tap is bound to the
audio objects that existed when it was created. When the app restarts the helper doing the audio,
the tap stops delivering and says nothing: no error, no callback, no notification. Rebuild the
Core Audio side without touching the file, so one recording stays one continuous timeline.

### Transcription

Pass `"auto"` as the language string to transcribe and detect in one pass. Setting
`params.detect_language = true` makes whisper detect the language and return without decoding
anything, which looks exactly like a silent recording.

Use `large-v3-turbo-q5_0`. Measured on an M2 Pro with 32 GB against a real 21-minute Teams call,
where "repeats" is the share of 6-word sequences occurring more than once:

| Model | Size | Peak RAM | Speed | Repeats |
|---|---|---|---|---|
| large-v3-turbo-q5_0 | 574 MB | 1.0 GB | 10.9x | 0.8% |
| large-v3-turbo-q8_0 | 874 MB | 1.2 GB | 12.4x | 20.7% |
| large-v3 (f16) | 3.1 GB | 3.9 GB | 6.2x | 82.9% |

RAM is not the constraint. Full large-v3 degenerated on real conversation, repeating one sentence
34 times and losing two thirds of the transcript. Short clean clips said the opposite and were
wrong. Long-form audio with silence, crosstalk and hesitation is a different problem from read
speech, and only a real recording exposes it.

Whisper picks one language per call from the opening seconds and applies it to everything after.
Both failure modes are silent. French detected with English spoken drops the English sentences
entirely. English forced with French spoken translates the French and rewords it on the way.
Measured 30.8% word error on a clip alternating the two. Transcribe in chunks of about 25 seconds,
cut at the quietest point near each boundary, and detect the language per chunk. That cut repeats
on the real call from 3.7% to 0.8%.

Keep silence away from the model rather than cleaning up after it. Handing whisper an empty chunk
makes it invent content and pick a language at random to do it in. A mostly quiet microphone track
produced "I love you" 44 times and a detected language of German. Derive a speech threshold from
the track itself so a quiet recording is not written off and a noisy one is not treated as speech
throughout.

Filter the output three ways. A fixed list of stock phrases ("thanks for watching", "sous-titrage
société radio-canada") that are never real meeting content. A long stretch that produced almost no
words, which is line noise rather than speech. And repetition loops, which the stock list cannot
catch because the looped sentence differs every time. Collapse a phrase repeated back to back
within a segment, and runs of identical consecutive segments, keeping the first two of each.

`no_context` keeps the previous window's text as the decoder prompt, and whisper stores that on
the context, not the call. If you reuse one context across chunks it carries between them, and
across both tracks of a call, so the far side starts primed with the last thing you said in your
language. Start each track clean.

### Notes and summarising

Write the note before summarising. A slow or dead model must never cost the transcript.

Cap how long one speaker block runs, around 60 seconds, even when nobody else speaks. Without it a
seven-person far side labelled with one name produces a 5,987-word paragraph under a single
timestamp, which is unreadable and unsearchable.

Ask the summariser to open with a one-line title, lift it out, and rename the file. Until the
summary lands, name the file after the app and the time.

Clean up after the model. It writes "(Unassigned)" onto actions that already name an owner, drops
the closing bracket on checkboxes, writes "None" where an owner goes, and copies the example title
out of its own instructions verbatim onto an unrelated meeting.

Reasoning models burn thousands of tokens thinking before answering. For summarising a transcript
that is mostly latency, so default it off and make it a setting.

Summarise transcripts longer than about 24,000 characters in chunks and merge.

### Filing into a vault

A meeting note often exists before the summary does, typed during the call. Offer the same-day notes and preselect the one modified during the call window, or the one this session was filed into before; two meetings on one day are common, so never pick silently unless asked to.

Handle frontmatter as lines, not YAML. The notes use scalars and one-level lists and nothing else, and keys you do not know about must come back byte for byte. Split the body at `## ` headings and touch only Discussion, Decisions and Action items; everything else in the note, including the user's own `## ` topics, is theirs.

Do not let the model rewrite hand-written notes. Asked to merge, qwen3 rewords, translates and invents bullets that were in neither input. Ask it only which generated bullets the hand-written notes already cover, as numbers, and assemble the note mechanically. Dedupe by a folded line key (no bullet, checkbox, case, accents or spacing) so filing twice is a no-op.

Match speakers and action owners to contact notes case- and accent-insensitively, a first name alone only when it is unique. Keep unmatched names as plain text, the way the user does.

### Session handling and packaging

Write `session.json` after every state change, so a crash mid-transcription is recoverable. On the
next launch, adopt anything not marked done. A session still marked recording belongs to a process
that is gone.

Decode every settings struct key by key with a fallback to the default. The synthesised decoder
throws on the first missing key, which means adding one setting makes every config file already on
disk fail to load and silently revert everything to defaults.

Do not copy the 574 MB model into the app bundle. Write the build directory's path into the bundle
at build time so an installed copy can find the model in the checkout. A relative path resolves
against the working directory, and an app launched at login has no useful one.

The app is ad-hoc signed, so every rebuild is a new app to macOS and permissions reset.

## Settings

`~/.config/parley/config.json`, created on first launch, reloadable from the menu.

| Key | Default |
|---|---|
| `watchedApps` | Teams, Zoom, Webex, Slack, Discord, FaceTime, Skype, Chime, and browsers off by default |
| `autoRecord` | `false`, on purpose; a menu toggle |
| `autoStopOnCallEnd` | `true`; a menu toggle |
| `showOverlay` | `true` |
| `minimumCallSeconds` | `45` |
| `keepAudio` | `true` |
| `notesDirectory` | `~/Documents/Parley` |
| `whisper.modelPath` | `models/ggml-large-v3-turbo-q5_0.bin` |
| `whisper.language` | `auto` |
| `whisper.multilingual` | `true` |
| `whisper.chunkSeconds` | `25`, where `0` means sentence mode |
| `summarizer.backend` | `ollama`, or `command`, or `none` |
| `summarizer.model` | `qwen3:8b` |
| `summarizer.allowThinking` | `false` |
| `speakers.yourName` | `You` |
| `speakers.matchThreshold` | `0.65` |
| `speakers.embedderCommand` | empty, which leaves the far side unsplit |
| `vault.enabled` | `false`; set `meetingsDirectory`, `projectsDirectory`, `contactsDirectory` to file into an Obsidian vault |
| `vault.askBeforeFiling` | `true`, shows the panel; `false` files into the preselected note |
| `live.enabled` | `false`; a menu toggle ("Live Transcript") |
| `live.intervalSeconds` | `20` |
| `live.directory` | `~/Documents/Parley/Live` |
| `live.modelPath` | empty, which uses `whisper.modelPath` |

### Live transcript

With `live.enabled`, `LiveTranscriber` follows the recording while it runs, for another program to read. It never touches the recorder. Every `intervalSeconds` it reads what each wav gained on disk, after the 44-byte header and by file size, since the header is only patched on close. It cuts at the end when the last 300 ms are quiet, else at the quietest 200 ms of the last 4 s, else waits, and cuts a monologue anyway once it is two and a half intervals long. Each cut is transcribed with its own whisper model in one call, cleaned by `TranscriptFilter`, and appended to `<live.directory>/<session id>.jsonl` as `{t, end, clock, track, speaker, text, language}`, between a `start` and an `end` event line. `current` in that directory holds the path of the file being written; it is removed at the end only if it still points at that file. When the recording stops, the remainder is transcribed after the recorder has closed the wavs. The post-call pipeline does not read any of it. `helpers/live_follow.sh` waits for `current`, prints one line per segment and exits on the `end` event.

## Output

```markdown
# Review of ICE and Fund Management BRDs

- Date: 2026-09-25 10:34
- Duration: 30:44
- Source: Microsoft Teams
- Speakers: You, Erkut Bocek, Kajal Kothari

## Summary

### Decisions

- Keep Iris as a monolith, but create a satellite system to handle specific API calls

### Actions

- [ ] Erkut — Upload ICE and fund management BRDs to Renault Link by end of day

## Transcript

**You** [00:00]
Right, let's do the RCA.
```

Audio and the raw segment list stay in `~/Documents/Parley/Recordings/<session>/`.

## Speaker identification

Keep the embedding model behind a command so Python and ONNX stay out of the Swift build. JSON in,
JSON out:

```
stdin   {"wav": "/path/call.wav", "segments": [[0.0, 6.04], [6.04, 10.2]]}
stdout  {"embeddings": [[...], [...]]}
```

One embedding per segment, in order, null when a segment is too short to tell. Cluster the far-end
voices, match against saved voiceprints by cosine similarity, and ask about the rest after the
call. Name someone once and recognise them in every later call. Name people before summarising,
so the model has something to attribute actions to.

The sample played for an unknown voice must be trimmed to what is audible. Whisper stretches a segment's end over the pause that follows it, and clamps it to the chunk end, so the longest segments of a cluster are the ones with the most silence: an 8-second clip cut from them can hold half a second of speech. Gate on 20 ms frames against the clip's own peak, keep a short hangover and the gaps under 300 ms, and take segments until 8 seconds of voiced audio are gathered.

## CLI

```
Parley --selftest [seconds]      record both tracks briefly, report peak levels
Parley --taptest <file.wav>      play a file through afplay, tap it, compare
Parley --transcribe <file.wav>   transcribe any 16 kHz mono wav
Parley --process <folder>        redo everything from the audio
Parley --summarize <folder>      redo just the summary
Parley --identify <folder>       redo speaker identification and the summary
Parley --file <folder>           redo just the filing into the vault
Parley --live <folder>           replay a recording through the live transcript, chunk by chunk
Parley --overlay [seconds]       preview the recording capsule
Parley --endtest                 record with a watched app idle, check the detector sees the call end
```

## What to verify before trusting it

Every bug above was silent, so the tests matter more than usual.

`--taptest` must compare how much audible sound came through against how much went in, not just
the length. A capture running fast is also short, and the padding makes up the difference, so the
length ratio reads 1.00 over a track that is two thirds silence. Measuring raw silence share
instead fails any source with pauses in it, and a meeting is mostly pauses. Count seconds above an
amplitude threshold on both sides and compare. A healthy capture keeps over 90%. The rate-mismatch
bug kept 34%.

Test the rate correction against a deliberately bursty source, 30 seconds that is 80% silence, and
confirm it does not fire.

Test a device change mid-recording, more than once in a call, and confirm 100% of wall clock is
captured with real audio after each switch.

Test that old session files still decode after new config fields are added.

Test that the installed app runs from any working directory.
