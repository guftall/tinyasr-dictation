#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ -z "${SIGNING_IDENTITY:-}" && ! -f sign.py ]]; then
  echo "Set SIGNING_IDENTITY to your own macOS code signing identity. See README.md." >&2
  exit 1
fi
./prepare.sh
engine="${TINYASR_ENGINE:-$PWD/.build/tinyasr}"
app="${APP_DIR:-$HOME/Applications}/TinyASR Dictation.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/models"
cargo build --release --features c-api --manifest-path "$engine/Cargo.toml"
swift build --package-path Server -c release --disable-automatic-resolution
transport=$(swift build --package-path Server -c release --show-bin-path)
includes=()
for dir in Server/.build/checkouts/{swift-atomics,swift-nio}/Sources/*/include; do
  includes+=(-I "$dir")
done
swiftc -swift-version 5 -O "${includes[@]}" -I "$transport" -I "$transport/Modules" "$transport/libTransport.a" LocalAPI.swift main.swift ModelLibrary.swift RecordingIndicator.swift DictationTools.swift ChatProvider.swift ChatWindow.swift ChatRequest.swift ChatAPI.swift -import-objc-header "$engine/include/tinyasr.h" \
  "$engine/target/release/libtinyasr.a" -framework AppKit -framework AVFoundation \
  -framework ApplicationServices -framework Carbon -o "$app/Contents/MacOS/TinyASRDictation"
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
mkdir "$icons/AppIcon.iconset"
for size in 16 32 128 256 512; do
  base="$icons/AppIcon.iconset/icon_${size}x${size}"
  sips -Z "$size" AppIcon.png --out "$base.png" >/dev/null
  sips -Z "$((size * 2))" AppIcon.png --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$icons/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
icon_file=$(plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")
test -s "$app/Contents/Resources/$icon_file"
cp LICENSE LICENSE-SILERO THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"
for dep in swift-nio swift-atomics swift-collections swift-system; do
  install -m 644 "Server/.build/checkouts/$dep/LICENSE.txt" "$app/Contents/Resources/$dep-LICENSE.txt"
done
nio=Server/.build/checkouts/swift-nio
install -m 644 "$nio/Sources/CNIOLLHTTP/LICENSE" "$app/Contents/Resources/llhttp-LICENSE.txt"
sed -n '1,/^ \*\//p' "$nio/Sources/CNIOSHA1/c_nio_sha1.c" > "$app/Contents/Resources/SHA1-LICENSE.txt"
install -m 644 Server/.build/checkouts/swift-nio/NOTICE.txt "$app/Contents/Resources/swift-nio-NOTICE.txt"
cp "$engine/LICENSE" "$app/Contents/Resources/TinyASR-LICENSE"
gzip -dc models/en-ru-uk.tzf.gz > "$app/Contents/Resources/models/en-ru-uk.tzf"
gzip -dc models/silero_vad.onnx.gz > "$app/Contents/Resources/models/silero_vad.onnx"
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
  codesign --force --sign "$SIGNING_IDENTITY" --identifier local.guftall.tinyasr-dictation "$app"
else
  python3 sign.py "$app"
fi
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
