#!/usr/bin/env bash
# Checks a helper against yt-dlp/ejs test vectors and YouTube's live players.
# Usage: verify.sh <helper.js> [ejs-ref]
set -euo pipefail

HELPER="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
REF="${2:-main}"
TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git clone --quiet https://github.com/yt-dlp/ejs.git "$WORK/ejs"
git -C "$WORK/ejs" checkout --quiet "$REF"
# Since ejs 5af8de3 the sig vectors are hex-encoded; the helper takes raw strings.
HEX_SIG=false
grep -q fromHex "$WORK/ejs/src/yt/solver/solvers.test.ts" && HEX_SIG=true
cat > "$WORK/dump.ts" <<EOF
import { tests } from "$WORK/ejs/src/yt/solver/test/tests.ts";
const raw = (v: string) => $HEX_SIG ? v.match(/../g)!.map((b) => String.fromCharCode(parseInt(b, 16))).join("") : v;
console.log(JSON.stringify(tests
  .filter((test) => !test.variants || test.variants.includes("main"))
  .map((test) => ({
    player: test.player,
    n: test.n ?? [],
    sig: (test.sig ?? []).map((step) => ({ input: raw(step.input), expected: raw(step.expected) })),
  }))));
EOF
bun "$WORK/dump.ts" > "$WORK/tests.json"

# Live players differ by account and region, so sample a few watch pages, in parallel.
for video in dQw4w9WgXcQ jNQXAC9IVRw 9bZkp7q19f0; do
  curl -s -A "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" \
    "https://www.youtube.com/watch?v=$video" > "$WORK/watch-$video.html" &
done
wait
LIVE=$(for page in "$WORK"/watch-*.html; do
  grep -oE '/s/player/[0-9a-f]+/' "$page" | head -1 | cut -d/ -f4
done | sort -u)

cp "$TOOLS/verify.swift" "$WORK/main.swift"
swiftc -O "$WORK/main.swift" "$TOOLS/../../Cathode/Models/Streaming/YouTubeSignatureSolver.swift" -o "$WORK/verify" \
  > "$WORK/swiftc.log" 2>&1 || { cat "$WORK/swiftc.log" >&2; exit 1; }
"$WORK/verify" "$HELPER" "$WORK/tests.json" $LIVE
