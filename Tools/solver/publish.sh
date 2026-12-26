#!/usr/bin/env bash
# Signs a helper and deploys it to the solver host, where installed apps pick
# it up within six hours, or immediately when their own helper fails.
# Usage: publish.sh <helper.js> <version>   (version: YYYYMMDDNN, above the live one)
set -euo pipefail

HELPER="$1"
VERSION="$2"
TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE="$TOOLS/site"

[[ "$VERSION" =~ ^[0-9]{10}$ ]] || { echo "error: version must be YYYYMMDDNN" >&2; exit 2; }
LIVE=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$SITE/manifest.json" 2>/dev/null || echo 0)
(( VERSION > LIVE )) || { echo "error: version $VERSION is not above live $LIVE" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swiftc -O "$TOOLS/sign.swift" -o "$WORK/sign" > "$WORK/swiftc.log" 2>&1 || { cat "$WORK/swiftc.log" >&2; exit 1; }

KEY=(security find-generic-password -s cathode-solver-signing -a ed25519 -w)
PUBLIC=$("${KEY[@]}" | "$WORK/sign" public)
grep -qF "$PUBLIC" "$TOOLS/../../Cathode/Models/Streaming/YouTubeSolverScriptStore.swift" \
  || { echo "error: the Keychain signing key doesn't match the app's public key" >&2; exit 1; }

SHA=$(shasum -a 256 "$HELPER" | cut -d' ' -f1)
SIGNATURE=$("${KEY[@]}" | "$WORK/sign" sign "$VERSION" "$SHA")

rm -f "$SITE"/[0-9]*.js
cp "$HELPER" "$SITE/$VERSION.js"
cat > "$SITE/manifest.json" <<EOF
{
  "version": $VERSION,
  "script": "$VERSION.js",
  "sha256": "$SHA",
  "signature": "$SIGNATURE"
}
EOF

cd "$TOOLS"
npx -y wrangler@latest deploy
echo "Published solver $VERSION"
