#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
revision=70ba462fabf7683f1da0252f8223a94396aca4f6
repo=https://github.com/dkaraush/tinyasr
engine="${TINYASR_ENGINE:-$PWD/.build/tinyasr}"
mkdir -p .build models
temp=$(mktemp -d .build/prepare.XXXXXXXX)
trap 'rm -rf "$temp"' EXIT
if [[ ! -e "$engine" ]]; then
  git init -q "$temp/engine"
  git -C "$temp/engine" remote add origin "$repo.git"
  git -C "$temp/engine" sparse-checkout init --cone
  git -C "$temp/engine" sparse-checkout set src include
  git -C "$temp/engine" fetch -q --depth=1 --filter=blob:none origin "$revision"
  git -C "$temp/engine" checkout -q --detach FETCH_HEAD
  mv "$temp/engine" "$engine"
fi
if [[ "$(git -C "$engine" rev-parse HEAD)" != "$revision" ]] || ! git -C "$engine" diff --quiet HEAD -- Cargo.toml src include LICENSE; then
  echo "Expected an unmodified TinyASR checkout at $revision" >&2
  exit 1
fi
while read -r hash file; do
  if [[ ! -f "models/$file" ]]; then
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/dkaraush/tinyasr/$revision/models/$file" -o "$temp/$file"
    echo "$hash  $temp/$file" | shasum -a 256 -c -
    mv "$temp/$file" "models/$file"
  fi
  echo "$hash  models/$file" | shasum -a 256 -c -
done <<'MODELS'
5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53 en-ru-uk.tzf.gz
4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13 silero_vad.onnx.gz
MODELS
