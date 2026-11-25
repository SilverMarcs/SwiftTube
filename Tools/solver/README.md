# YouTube solver updates

Cathode solves YouTube's n/sig challenges with yt-dlp/ejs running in JavaScriptCore.
When YouTube ships a player the bundled helper can't handle, playback fails with
"YouTube's media URLs could not be authorized." Publish a fixed helper here and
installed apps pick it up without an App Store release.

The app checks `https://cathode-solver.zabirraihan.workers.dev/manifest.json` at most every
six hours, and right away when every helper it has fails. It only runs a download whose
Ed25519 signature matches the public key in `YouTubeSolverScriptStore.swift`. The private key
is in the login Keychain (`security find-generic-password -s cathode-solver-signing -a ed25519`).
Back it up: if it's lost, a new key needs an app release.

## Hotfix

1. `Tools/solver/build.sh <ejs-commit> /tmp/yt_ejs_helper.js` (needs `bun` and `node`)
2. `Tools/solver/verify.sh /tmp/yt_ejs_helper.js <ejs-commit>`: every line must PASS
3. `Tools/solver/publish.sh /tmp/yt_ejs_helper.js <YYYYMMDDNN>`
4. Commit `Tools/solver/site/manifest.json`, which records what is live

To ship the same helper in the next build, copy it to
`Cathode/Resources/YouTubePlayerSolver/yt_ejs_helper.js` and set
`YouTubeSolverScriptStore.bundledVersion` to the published version.
