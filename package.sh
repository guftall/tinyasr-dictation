#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="${APP_DIR:?Set APP_DIR to the build output directory}/TinyASR Dictation.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
if [[ "${GITHUB_REF_TYPE:-}" == tag && "$GITHUB_REF_NAME" != "v$version" ]]; then
  echo "Release tag must match v$version" >&2
  exit 1
fi
base="TinyASR-Dictation-$version"
mkdir -p dist
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ditto -c -k --keepParent --norsrc "$app" "dist/$base-macOS-arm64.zip"
ditto -x -k "dist/$base-macOS-arm64.zip" "$tmp/test"
bundle="$tmp/test/TinyASR Dictation.app/Contents"
bin="$bundle/MacOS/TinyASRDictation"
codesign --verify --strict "$tmp/test/TinyASR Dictation.app"
lipo "$bin" -verify_arch arm64
"$bin" --test-model-import models/en-ru-uk.tzf.gz
for file in LICENSE LICENSE-SILERO THIRD_PARTY_NOTICES.md; do
  cmp "$file" "$bundle/Resources/$file"
done
say -o "$tmp/speech.aiff" "Please add a search button to the dashboard."
"$bin" --stream-file "$tmp/speech.aiff" en -selectedModel en-ru-uk.tzf.gz > "$tmp/result.jsonl"
python3 - "$tmp/result.jsonl" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    updates = [json.loads(line) for line in f]
assert updates[-1]["final"] and "search" in updates[-1]["text"].lower(), updates
assert any(u["text"] and not u["final"] for u in updates), updates
PY
src="$tmp/$base"
mkdir -p "$src/engine" "$src/models"
git archive HEAD | tar -xf - -C "$src"
engine="${TINYASR_ENGINE:-$PWD/.build/tinyasr}"
git -C "$engine" ls-files -z -- Cargo.toml LICENSE README.md include src | git -C "$engine" checkout-index --prefix="$src/engine/" -z --stdin
git -C "$engine" rev-parse HEAD > "$src/ENGINE_REVISION"
cp models/en-ru-uk.tzf.gz models/silero_vad.onnx.gz "$src/models/"
COPYFILE_DISABLE=1 tar -czf "dist/$base-corresponding-source.tar.gz" -C "$tmp" "$base"
cd dist
shasum -a 256 "$base-macOS-arm64.zip" "$base-corresponding-source.tar.gz" > SHA256SUMS
