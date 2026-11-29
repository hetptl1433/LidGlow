# LidGlow — notes for Claude

Native macOS menu bar app (SwiftUI, Swift 5.9 language mode, macOS 15+, arm64) that drives the
illuminated Apple logo on PROLED MacBook Pros via **private CoreBrightness APIs**, and shows
Claude Code / Codex task status through lifecycle hooks. No third-party dependencies. MIT.
Originally written with Codex/GPT; version 0.2.0 (build 6) alpha.

## Run the checks (same as CI, `.github/workflows/ci.yml`)

`swift test` is NOT the check command — the tests are standalone executable runners.

```sh
mkdir -p .build/module-cache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
F=(-debug-info-format none --scratch-path .build --cache-path .build/cache --config-path .build/config --security-path .build/security --disable-sandbox)
swift run "${F[@]}" LidGlowChecks          # core: 76 cases
swift run "${F[@]}" LidGlowAppChecks       # production AppModel, headless: 20 cases
swift build -c release --product LidGlowSignal "${F[@]}"
LIDGLOW_SIGNAL_BINARY="$PWD/.build/release/LidGlowSignal" /usr/bin/python3 -m unittest discover -s Tests -p 'test_hooks.py'   # 38 tests
./scripts/build.sh /some/out/dir           # ad-hoc signed LidGlow.app
```

- The shell is zsh: keep flags in an array (`"${F[@]}"`); a plain string variable is not word-split.
- Without `LIDGLOW_SIGNAL_BINARY`, 9 Python tests silently skip.
- Baseline (2026-11-10, Swift 6.4.2): all pass, zero compiler warnings on clean debug and release builds.

## Layout

| Target | Role |
| --- | --- |
| `LidGlowCore` | Pure logic, no UI: `HardwareControl` (hardware state machine behind a backend protocol), `HardwareRecoveryFile`, `Effects`/`Patterns`, `CoreAgentRules` (per-provider signal rules + renderer), `Activity`/`AgentActivity` (event spool reader), `DirectoryObserver` (kqueue watcher), `ProcessRunner`, `RuntimePolicy` (frame-rate decisions), updates (`UpdateManifest`, `UpdateVerifier`, `UpdateService`/`UpdateStager`/`UpdateInstaller`/`UpdateCleanup`, `UpdateTransport`), `FeedbackLinks` |
| `LidGlowUI` | SwiftUI app: `AppModel` (central state, timers, persistence, hook management), `LogoHardware` (the real CoreBrightness bridge, `BrightnessBridge`), `ContentView` (large, ~1250 lines), `SetupGuide`, `LoginItem`, `UpdateSupport`/`UpdateViews` (banner, preferences row, feedback window) |
| `LidGlow` | `@main` shim |
| `LidGlowSignal` | Tiny native CLI the agent hooks call; writes one JSON snapshot per session to the events spool |
| `LidGlowChecks` (`Tests/LidGlowCoreTests`) / `LidGlowAppChecks` | Assertion runners using fake hardware backends and in-memory settings |
| `Resources/lidglow-install-update.sh` | Detached update installer (swap, rollback), bundled; `scripts/{make-update-key,sign-update}.swift`, `publish-update.sh` release tooling |
| `Resources/lidglow-hook.py` | Python installer/uninstaller/status for hooks in `~/.claude/settings.json` and `~/.codex/hooks.json`; also a legacy event writer |

Data: `~/Library/Application Support/LidGlow/` (`events/`, `hardware-recovery.json`, `hardware-owner.lock`,
installed `lidglow-signal` + `lidglow-hook.py`). Settings: UserDefaults domain `local.lidglow.mac`.

## Rules that must hold

- **Never touch real agent settings or real hardware in tests.** Use `LIDGLOW_HOME` + `LIDGLOW_DATA_DIR`
  (disposable absolute dirs) and `--preview` (`LidGlow.app/Contents/MacOS/LidGlow --preview`) for UI work.
- Hook commands must always exit 0, never print, never block (0.5 s stdin deadline, 2 s hook timeout).
  A status light must never interfere with an agent.
- Privacy: snapshots hold only `source`, 24-hex SHA-256 prefix of the session id, `state`, `timestamp`.
  Never store prompts, tool input, paths, or raw session ids.
- Installer must preserve unrelated settings/handlers, back up before writing, write atomically, reject
  symlinks/hard links/malformed JSON, and stay idempotent. Ownership = `--lidglow-hook` marker + managed path.
- Hardware: save the recovery record *before* the first write; verify restoration by reading back mode/factor;
  a recovery record found at launch blocks automatic re-acquisition (user clicks Reset lighting); one left
  by a failed release in the same run is repaired automatically by the reconnect loop. Keyboard backlight
  must be corrected after each `DisplayLogicalState` write. Changes here need manual evidence on real hardware.
- Keep idle cost near zero: no timers when nothing animates; static output does no controller polling.

## Updates and feedback (0.2.0)

- Only network use: the optional update check (`LGUpdateFeedURL` in Info.plist, env `LIDGLOW_UPDATE_FEED` overrides). Ed25519 key in `LGUpdatePublicKey`;
  a missing/invalid key disables updates. Manifest, trust rules and install flow: DISTRIBUTION.md "Shipping an update". Never loosen the
  accept rules (https, build > running, OS, length <= 200 MB, sha256, signature, DMG contents, codesign).
- `AppModel` only gets an `UpdateEnvironment` when `startServices && !preview` (or in preview when `LIDGLOW_UPDATE_FEED` is set, for manual
  checks against a test feed); tests inject one with fakes. Headless/preview = no timer, no automatic request.
  One one-shot timer (30 s after launch, then 24 h after each check). Settings keys: `autoCheckUpdates`, `skippedUpdateBuild`, `lastUpdateCheck`.
- Install quits through `requestQuit` -> `quitCompletely()` (never `.terminateCancel`). The installer script is copied to `<data>/updates/install-*.sh`
  before launch; env `LIDGLOW_UPDATE_NO_RELAUNCH=1` / `LIDGLOW_UPDATE_WAIT_SECONDS` are test hooks. Leftovers are removed at next launch (`UpdateCleanup`).
- Release key lives at `~/Library/Application Support/LidGlow-Release/update-signing-key` (outside the repo, never print or commit it).
- Feedback (`FeedbackLinks`) opens GitHub issue drafts with only version/build, macOS version and `hw.model`, or the contact page. Nothing is sent by the app.
- Not yet verified: a real over-the-air install on a live feed (needs the manifest and DMG published on the Folio site), and the update UI on screen.

## Hook mapping (verified against both vendors' docs on 2026-11-10)

Claude: UserPromptSubmit/PreToolUse/PostToolUse → working; PermissionRequest and Notification
(`permission_prompt|idle_prompt`) → attention; Stop → complete; StopFailure → error; SessionEnd → idle (`--preserve-finish`).
Codex: same, minus Notification/StopFailure, plus Interrupt → idle. Codex requires the user to trust hooks in `/hooks`.
Note: Claude's `idle_prompt` fires ~60 s after a finished turn, so a completed task turns into "Needs you".

## Known state / caveats

- Dev and CI builds are ad-hoc signed. `zsh scripts/release.sh` makes a notarized, stapled DMG locally; it needs a
  Developer ID Application cert in the keychain and a notarytool profile `lidglow-notary` (see DISTRIBUTION.md).
  Private APIs can break on any macOS update.
- Sleep/wake (0.1.2): real lid-open order on Mac17,13 is display-wake notice ~250 ms *before* CoreBrightness moves
  `DisplayLogicalState` Unpowered(0) -> Unblank(2); the system uses 3 = Dim before idle sleep. `HardwareControl` waits
  `wakeReadinessWindow` (10 s) instead of dropping an early resume; lid-closed logical/keyboard writes are best effort.
  `AppModel.evaluateReconnect` retries on `ReconnectSchedule` while the switch is On; only same-run recovery records
  are auto-repaired (`recoveryFromEarlierSession` = launch record, waits for Reset). Logs: subsystem `local.lidglow.mac`;
  read them with `/usr/bin/log` (zsh has a `log` builtin that silently swallows the query).
- `AppModel.isProducingLight` (switch On and light on) gates render output and `desiredFrameInterval`: Off rests
  the preview at 0 with no frame timer in every mode. `LogoHardware.connect()` re-probes when the logo was not ready
  at launch (`logoPresent`); the reconnect loop treats such a Mac as reachable. The recovery record is written 0600
  from creation (temp + rename). SIGTERM/SIGHUP/SIGINT route to `quitCompletely()`.
- Untested physically: the 0.1.2 lid close/reopen fix (fake-hardware tests + real wake ordering only), the late
  logo re-probe, signal-driven quit, forced-exit recovery, real end-to-end agent lifecycles.
- The Command-Shift-L toggle is a menu shortcut, so it only works while LidGlow is the active app.
- `refreshHookStatus` only runs at launch and after install/remove from the app.
- Quitting is split (`QuitPolicy`, `AppDelegate`): Command-Q / Dock / scripted quit only closes windows and
  drops to the menu bar (accessory policy, no Dock icon until a window opens). The real exit that restores
  lighting is **Quit LidGlow** (menu bar popover, Option-Command-Q) or logout/restart/shutdown, detected via
  `NSWorkspace.willPowerOffNotification` and the quit event's `kAEQuitReason`. Never make a session-ending quit
  return `.terminateCancel`: that blocks logout. Live-checked on a `--preview` build; not yet on real hardware.
