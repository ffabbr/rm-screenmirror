# Working on this repo

A macOS app that mirrors a reMarkable 2 over USB or Wi-Fi, plus the Go agent that runs on
the tablet. `README.md` explains *how it works* — the framebuffer hunt, the tile
protocol, the idle strategy — and is worth reading before changing either side.
This file is about working on it.

## Layout

| Path | What |
|---|---|
| `agent/` | Go, cross-compiled to `linux/arm/v7`, runs on the tablet from `/tmp` |
| `mac/Sources/RmMirror/` | The SwiftUI/Metal app (SwiftPM package, no Xcode project) |
| `build.sh` | Debug build: agent → app resources → `swift build` |
| `packaging/package.sh [version]` | Release `.app` + DMG; `SKIP_DMG=1` for just the app |

The agent binary is embedded in the app bundle, so the app always ships a
matching agent and uploads it to the tablet when the md5 differs. Never edit
`mac/Sources/RmMirror/Resources/rm-agent` — it is a build product (gitignored),
overwritten by `build.sh`.

## Commands

```sh
./build.sh                          # both halves, debug
go vet -C agent ./... && go test -C agent ./...
SKIP_DMG=1 packaging/package.sh 1.5.0   # a real .app bundle, no DMG
```

Do not call `swift build` directly for anything you intend to look at: without
the `SDK_FLAGS` in `build.sh` the app gets the macOS 14 appearance.

There are Go tests (`agent/*_test.go`) but no Swift test target; the Swift side
is verified by running it against a tablet.

## Testing against a real tablet

The tablet is reachable at `10.11.99.1` when plugged in. SSH needs the flags the
app itself passes — current OpenSSH rejects dropbear's RSA host key:

```sh
ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa \
    -i ~/.ssh/remarkable root@10.11.99.1
```

Over Wi-Fi it is the same command with the tablet's own address, or
`remarkable.local`. Unplugged is the only way to test that half: with the cable
in, the app always uses the cable.

Things that will waste your time otherwise:

- **The app kills agents by name** (`kill $(pidof rm-agent)`) on every connect
  attempt. A test agent named `rm-agent` will be killed out from under you by a
  running app. Copy it to another name and use `-listen 10.11.99.1:9877`.
- **The agent exits when its stdin closes**, which is how quitting the app kills
  it. `ssh` (and `ssh -n`) hands it a pipe that reads EOF immediately, so it
  shuts down before serving anything. Hold stdin open: `sleep 60 | ssh … 'exec
  /tmp/rm-agent …'`.
- **Leave nothing behind.** Everything the agent touches lives in `/tmp`, a
  tmpfs. Remove any binary you copied under a different name, and check
  `pidof` afterwards.

Driving the app itself with System Events needs a real bundle — an executable
run straight out of `.build` cannot be activated. Build one with
`SKIP_DMG=1 packaging/package.sh`, `open` it, and *verify it is frontmost before
sending keystrokes*, or they land in whatever app actually has focus. The global
shortcut is the exception, and testing it means deliberately focusing something
else first:

```sh
osascript -e 'tell application "System Events" to keystroke "c" \
    using {shift down, control down, option down, command down}'
osascript -e 'clipboard info'   # PNG + TIFF means it worked
```

Run the executable inside the bundle directly (rather than `open`) when you want
its stderr: the agent's own log arrives there, which is how you can see capture
pause and resume.

## Invariants worth not breaking

- **Liveness is not the capture rate.** The agent heartbeats every 2 s from its
  own goroutine, and the app's stall watchdog reconnects after 8 s of silence.
  Anything that ties the heartbeat to the capture loop breaks the slow end of
  the rate ladder, where one loop iteration takes ten seconds.
- **Frames and messages share one ordered stream.** Orientation changes ride the
  frame header (`flagOrientation`) so they can never be applied out of step with
  the pixels around them. Every write goes through `lockedWriter`.
- **Plain pixels never touch Wi-Fi.** On USB, frames come over plain TCP bound to
  `10.11.99.1`. On Wi-Fi the agent binds to loopback only and frames go through
  the ssh tunnel. Never bind it to `wlan0` or to every interface.
- **Host keys are learned over the cable only.** Over Wi-Fi ssh runs with
  `StrictHostKeyChecking=yes` against the key stored for `10.11.99.1`, and must
  never accept or replace one: the cable is what vouches for the tablet.
- **Wireless never keeps the tablet awake**, and is off until asked for.
- **The wire format is versioned.** `protocolVersion` in `agent/protocol.go` and
  in `StreamInfo` must agree; bump it on any incompatible change.
- **A pulled cable closes nothing.** Neither the stream nor the ssh session
  holding the agent's stdin ends, so the agent would go on capturing for nobody.
  `unackedTimeout` in `agent/main.go` is what notices, and it relies on the
  heartbeat running even while capture is paused. Through a tunnel it cannot
  notice, since dropbear acknowledges everything; there the app answers
  heartbeats (`StreamClient.answersHeartbeats`) and `-clientsilence` counts.
- **The global shortcut asks for no permissions.** ⇧⌃⌥⌘C is a Carbon hot key
  (`GlobalHotKey.swift`). `NSEvent.addGlobalMonitorForEvents` would need
  Accessibility permission before the app worked at all, and could not stop the
  keystroke also reaching the app in front. Keep Carbon confined to that file.
- **A hidden window means a stale frame.** Hiding the mirror pauses capture on
  the tablet, so anything that reads `store` from outside the render path has to
  go through `refreshWhilePaused()` first.
- **Do not add Swift dependencies.** LZ4 is decoded by Apple's Compression
  framework (`COMPRESSION_LZ4_RAW`) and the shader is compiled from a string at
  runtime, both deliberately, so the app has no third-party code.
- **The tablet is the scarce resource.** Looking at the screen costs ~61 ms of
  CPU. Anything that makes the agent look more often needs to justify itself;
  the whole idle design exists to avoid it.

## Style

Comments here explain *why*, and frequently record a measurement or a dead end
("measured alternatives that touch less memory still lose", "macOS ignores
`SO_SNDTIMEO` for `connect()`"). Match that: a comment that restates the code is
worse than none, and a surprising line deserves the reason it is surprising.
Prose in comments and in the UI is plain and lowercase-technical, not chatty.

Swift is formatted 4-space, ~100 columns, `swift-format`-ish. Go is `gofmt`.

## Releases

One release per commit, tagged `vX.Y.Z`, with the DMG as a GitHub release asset
(`*.dmg` is gitignored — do not commit installers). `packaging/package.sh`
ad-hoc signs the app; it is not notarised, so release notes should keep the
right-click → Open note. Commit subjects read as sentences describing the
change, not as `type: scope` prefixes.
