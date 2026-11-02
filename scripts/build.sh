#!/bin/zsh
# One swiftc invocation, then an ad-hoc signed .app bundle in build/.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
WC="$ROOT/vendor/whisper.cpp"
OUT="$ROOT/build"
APP="$OUT/Parley.app"
mkdir -p "$OUT"

for lib in "$WC/build/src/libwhisper.a" "$WC/build/ggml/src/libggml.a"; do
  [[ -f "$lib" ]] || { echo "Missing $lib. Run ./bootstrap.sh first."; exit 1; }
done

SOURCES=(${(f)"$(find Sources -name '*.swift' | sort)"})

echo "== swiftc =="
# A stale binary must not pass the check below when the compile fails.
rm -f "$OUT/Parley"
swiftc "${SOURCES[@]}" \
  -o "$OUT/Parley" \
  -O -swift-version 5 \
  -module-name Parley \
  -target arm64-apple-macosx14.2 \
  -import-objc-header Sources/Transcribe/whisper-bridge.h \
  -I "$WC/include" -I "$WC/ggml/include" \
  -L "$WC/build/src" -L "$WC/build/ggml/src" -L "$WC/build/ggml/src/ggml-metal" -L "$WC/build/ggml/src/ggml-blas" \
  -lwhisper -lggml -lggml-base -lggml-cpu -lggml-metal -lggml-blas -lc++ \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework AudioToolbox \
  -framework IOKit -framework UserNotifications -framework Metal -framework MetalKit -framework Accelerate -framework Foundation \
  -Xlinker -no_warn_duplicate_libraries 2>&1 | grep -v '^$' || true
[[ -x "$OUT/Parley" ]] || { echo "Build failed"; exit 1; }

echo "== bundle =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/Parley" "$APP/Contents/MacOS/Parley"
# The checkout path goes into the bundle so an installed copy finds the model without copying 574 MB.
sed "s|@ROOT@|$ROOT|g" scripts/Info.plist > "$APP/Contents/Info.plist"
echo -n 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --sign - --identifier com.parley.app "$APP" 2>&1 | grep -v 'replacing existing signature' || true
echo "Built $APP"
