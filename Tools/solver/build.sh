#!/usr/bin/env bash
# Builds yt_ejs_helper.js from yt-dlp/ejs as one JavaScriptCore-ready file.
# Usage: build.sh [ejs-ref] [output]   (defaults: main, ./yt_ejs_helper.js)
set -euo pipefail

REF="${1:-main}"
OUTPUT="$(cd "$(dirname "${2:-./yt_ejs_helper.js}")" && pwd)/$(basename "${2:-yt_ejs_helper.js}")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git clone --quiet https://github.com/yt-dlp/ejs.git "$WORK/ejs"
git -C "$WORK/ejs" checkout --quiet "$REF"
COMMIT="$(git -C "$WORK/ejs" rev-parse --short HEAD)"
cd "$WORK/ejs"
bun install --frozen-lockfile >/dev/null
MERIYAH="$(node -p 'require("./node_modules/meriyah/package.json").version')"
ASTRING="$(node -p 'require("./node_modules/astring/package.json").version')"

# meriyah 7 calls structuredClone, which a bare JSContext lacks. It only
# clones plain identifier and string literal nodes, so a JSON copy is exact.
./node_modules/.bin/esbuild src/yt/solver/main.ts \
  --bundle --format=iife --global-name=jsc --target=es2020 --legal-comments=inline \
  --banner:js="/*! Built from https://github.com/yt-dlp/ejs @ $COMMIT (Unlicense) with meriyah $MERIYAH and astring $ASTRING (MIT) bundled. */
if (typeof structuredClone === \"undefined\") { globalThis.structuredClone = (value) => JSON.parse(JSON.stringify(value)); }" \
  --footer:js="jsc = jsc.default;" \
  --outfile="$OUTPUT" --log-level=warning

echo "Built $OUTPUT from ejs $COMMIT"
