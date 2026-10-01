#!/usr/bin/env python3
"""Speaker embeddings for Parley. JSON in, JSON out.

    stdin   {"wav": "/path/call.wav", "segments": [[0.0, 6.04], [6.04, 10.2]]}
    stdout  {"embeddings": [[...], [...]]}

One embedding per segment, in order, null when a segment is too short to tell (under 1 s of audio).
Embeddings are unit-normalised so cosine similarity is a dot product.

Backend: a WeSpeaker ResNet34 ONNX model (voxceleb, 256-d) run with onnxruntime. Features are 80-bin
log mel filterbanks, 25 ms window, 10 ms hop, with per-segment mean normalisation, matching the model's
training recipe. Python and ONNX stay here so the Swift build never sees them.

Setup:
    python3 -m pip install onnxruntime numpy
    python3 helpers/embed_speakers.py --download        # fetches the model next to this script
Then in ~/.config/parley/config.json:
    "speakers": { "embedderCommand": ["python3", "/absolute/path/helpers/embed_speakers.py"] }
"""
import json
import os
import sys
import wave

MODEL_URL = "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/resolve/main/voxceleb_resnet34_LM.onnx"
MODEL_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "voxceleb_resnet34_LM.onnx")
SAMPLE_RATE = 16000
MIN_SECONDS = 1.0


def download():
    import urllib.request
    print(f"Downloading {MODEL_URL} -> {MODEL_PATH}", file=sys.stderr)
    urllib.request.urlretrieve(MODEL_URL, MODEL_PATH)
    print("Done", file=sys.stderr)


def read_wav(path):
    import numpy as np
    with wave.open(path, "rb") as w:
        assert w.getframerate() == SAMPLE_RATE, f"expected {SAMPLE_RATE} Hz, got {w.getframerate()}"
        assert w.getnchannels() == 1, "expected mono"
        assert w.getsampwidth() == 2, "expected 16-bit"
        data = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
    return data.astype(np.float32)  # kaldi-style scale: raw int16 range, not normalised


def mel_filterbank(n_fft, n_mels, sr, fmin=20.0, fmax=7600.0):
    import numpy as np

    def hz_to_mel(f):
        return 1127.0 * np.log(1.0 + f / 700.0)

    def mel_to_hz(m):
        return 700.0 * (np.exp(m / 1127.0) - 1.0)

    bins = n_fft // 2 + 1
    mels = np.linspace(hz_to_mel(fmin), hz_to_mel(fmax), n_mels + 2)
    hz = mel_to_hz(mels)
    freqs = np.linspace(0, sr / 2, bins)
    fb = np.zeros((n_mels, bins), dtype=np.float32)
    for i in range(n_mels):
        lo, mid, hi = hz[i], hz[i + 1], hz[i + 2]
        up = (freqs - lo) / (mid - lo)
        down = (hi - freqs) / (hi - mid)
        fb[i] = np.maximum(0, np.minimum(up, down))
    return fb


def fbank(samples, fb, n_fft=512, win=400, hop=160):
    """Kaldi-style log mel filterbank: pre-emphasis, povey window, power spectrum, log, mean norm."""
    import numpy as np
    if len(samples) < win:
        return None
    n_frames = 1 + (len(samples) - win) // hop
    idx = np.arange(win)[None, :] + hop * np.arange(n_frames)[:, None]
    frames = samples[idx].copy()
    frames -= frames.mean(axis=1, keepdims=True)                     # remove DC offset
    frames[:, 1:] -= 0.97 * frames[:, :-1]                           # pre-emphasis
    frames[:, 0] *= 1 - 0.97
    window = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(win) / (win - 1))) ** 0.85  # povey
    frames *= window
    spec = np.abs(np.fft.rfft(frames, n=n_fft)) ** 2
    mel = np.maximum(spec @ fb.T, 1.1920929e-07)
    feats = np.log(mel)
    feats -= feats.mean(axis=0, keepdims=True)                       # cepstral mean normalisation
    return feats.astype(np.float32)


def main():
    if "--download" in sys.argv:
        download()
        return
    import numpy as np
    import onnxruntime as ort

    if not os.path.exists(MODEL_PATH):
        sys.exit(f"Model missing. Run: python3 {sys.argv[0]} --download")
    req = json.load(sys.stdin)
    audio = read_wav(req["wav"])
    fb = mel_filterbank(512, 80, SAMPLE_RATE)
    sess = ort.InferenceSession(MODEL_PATH, providers=["CPUExecutionProvider"])
    name = sess.get_inputs()[0].name

    out = []
    for start, end in req["segments"]:
        a, b = int(start * SAMPLE_RATE), int(end * SAMPLE_RATE)
        a, b = max(0, a), min(len(audio), b)
        if b - a < MIN_SECONDS * SAMPLE_RATE:
            out.append(None)
            continue
        feats = fbank(audio[a:b], fb)
        if feats is None or len(feats) < 20:
            out.append(None)
            continue
        emb = sess.run(None, {name: feats[None, :, :]})[0][0]
        emb = emb / (np.linalg.norm(emb) + 1e-9)
        out.append([round(float(x), 6) for x in emb])
    json.dump({"embeddings": out}, sys.stdout)


if __name__ == "__main__":
    main()
