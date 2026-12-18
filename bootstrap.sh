#!/bin/zsh
# One-time setup: build whisper.cpp with Metal and fetch the model.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"

git submodule update --init --recursive

echo "== Building whisper.cpp (Metal) =="
cmake -S vendor/whisper.cpp -B vendor/whisper.cpp/build \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_BLAS=ON \
  -DWHISPER_BUILD_EXAMPLES=OFF \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_SERVER=OFF >/dev/null
cmake --build vendor/whisper.cpp/build --config Release -j "$(sysctl -n hw.ncpu)"

MODEL="models/ggml-large-v3-turbo-q5_0.bin"
if [[ ! -f "$MODEL" ]]; then
  mkdir -p models
  # Reuse a local copy if one exists, otherwise download once.
  LOCAL=$(find "$HOME/repos" -maxdepth 3 -name ggml-large-v3-turbo-q5_0.bin -not -path "$ROOT/*" 2>/dev/null | head -1 || true)
  if [[ -n "$LOCAL" ]]; then
    echo "== Copying model from $LOCAL =="
    cp "$LOCAL" "$MODEL"
  else
    echo "== Downloading model (574 MB) =="
    curl -L --fail -o "$MODEL" \
      "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
  fi
fi

echo "== Building Parlez =="
scripts/build.sh
echo "Done. Run: open build/Parlez.app"
