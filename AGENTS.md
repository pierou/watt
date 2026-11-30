This is a fork of `ZimengXiong/watt` (FORK.md); the audit lives at `docs/AUDIT-2026-11-14.md`.
`/tmp/watt_powermetrics.plist` is root `powermetrics` daemon output; it grows unbounded (~3 GB/day)
if the LaunchDaemon runs without the patched app (Phase 0(b) of `~/bagent/docs/finops-mac-meter.md`).
Installing or patching the LaunchDaemon requires `sudo` — no agent can run it.
No agent may execute `launchctl`; only the user may start/stop/reload daemons.
Build the patched app with `make build-release SIGN_IDENTITY=` then `make install` (no agent `xcodebuild`).
Never run `make build` or `xcodebuild` without the user's approval (GPU contention on this Mac).
