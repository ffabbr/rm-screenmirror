# reMarkable Mirror

Mirrors a reMarkable 2's screen to a macOS window over the USB cable. Plug the
tablet in, open the app, and the screen appears. Paired once, it also works
[without the cable](#without-the-cable).

Nothing is installed on the tablet. The capture agent is copied to `/tmp`,
which is a tmpfs, so it is gone after a reboot — and it is killed the moment
you quit the app.

## Why not the official app

The reMarkable desktop app mirrors over Wi-Fi, which keeps the radio powered
and makes the tablet do the encoding. Over USB the tablet is charging anyway,
and this sends only the pixels that changed — which is also what makes its own
Wi-Fi mode cheap.

## Download

Needs a Mac with Apple silicon, macOS 14 or later, and a reMarkable 2.

1. Download the latest `RmMirror-<version>.dmg` from
   [Releases](../../releases/latest), open it, and drag **reMarkable Mirror** to
   **Applications**.
2. The app is not notarised, so macOS blocks the first launch. Right-click the
   app and choose **Open**, or go to **System Settings → Privacy & Security →
   Open Anyway**.
3. Plug in the tablet. The app reaches it over SSH; see [Connecting](#connecting)
   for the key and the root password.

## Build

Needs Go (for the tablet agent) and Xcode's Swift toolchain.

```sh
brew install go
./build.sh                    # debug build, app at mac/.build/…/RmMirror
packaging/package.sh 1.0.0    # release .app + DMG
```

`build.sh` cross-compiles the agent to `linux/arm/v7` and embeds it in the app
bundle, so the app always ships a matching agent.

## Connecting

The app uses `/usr/bin/ssh` and prefers the key at `~/.ssh/remarkable`. If you
don't have a key on the device, the root password is on the tablet under
**Settings → General → Help → About → Copyright and licenses**, below the
"GPLv3 Compliance" heading.

The tablet's dropbear still offers an RSA host key, which current OpenSSH
rejects by default, so the app passes `HostKeyAlgorithms=+ssh-rsa`. Known-hosts
are kept in `~/Library/Application Support/RmMirror/known_hosts` rather than
your personal file.

## Without the cable

With the cable in, press the **Wireless** button in the toolbar. The first press
pairs: the app notes the tablet's Wi-Fi address and, if the tablet does not
accept SSH over Wi-Fi yet, asks before turning that on (`rm-ssh-over-wlan on`,
off by default since firmware 3.20). From then on the cable is optional. Unplug
and the mirror carries on within a few seconds; or press the button any time both
are on the same network. The cable is preferred whenever it is in.

Turning SSH on is the one thing here that outlives a reboot. **Settings → Wi-Fi →
Unpair** can turn it off again, with the cable in.

Wireless is off until asked for, each time the app runs, and turns itself off
after ten minutes with the window hidden or the tablet out of reach. It never
keeps the tablet awake: the tablet falls asleep as it always does, the app says
so, and the mirror returns when you wake it. Measured on battery, firmware
3.29.2, awake with Wi-Fi on:

| | |
|---|---|
| Not mirroring | 99 mA |
| Mirroring, nothing changing | 106 mA |
| Capturing flat out | 159 mA |

Some networks, guest and university ones above all, keep their devices from
reaching each other, and then this cannot work; a phone's hotspot may. On a mesh
network the mirror can also drop out for up to a couple of minutes when the
tablet moves to another access point, until the mesh works out where it went.

## Rotation

The mirror follows the tablet: open a landscape document and the window turns
with it. The framebuffer is portrait-shaped however the tablet is held —
landscape content is drawn rotated *into* that portrait buffer — so the pixels
cannot tell you which way up they are, and a document's stored `orientation` is
a property of the document rather than of what is on screen. Instead the agent
follows xochitl's own state machine, which logs every rotation to the journal:

```
rm.orientationmodule  Setting new orientation InvertedLandscape (setOrientation …)
```

Note that xochitl colours its own log messages, so the orientation name is
followed by an ANSI escape rather than a space.

The toolbar button turns the mirror on top of whatever the tablet reports, so
it always wins, and the correction survives the next rotation. Hold **⌥** to
turn the other way. **⌃⌥F** toggles full screen, alongside the system's ⌃⌘F.

## Themes

Settings offers four: **Default** follows the Mac's light or dark mode, **Light**
and **Dark** pin one or the other, and **Christmas** turns the page into a winter
night with fairy lights. They are applied in the fragment shader as the window
is drawn, so nothing changes on the tablet, and a copied screen is still black
on white.

## Smooth strokes

Off by default, in Settings. The tablet can look at its screen about fifteen
times a second, so ink arrives in lumps; the pen's position arrives up to sixty
times a second. With this on, the app uses the second to work out when each
pixel of the first was drawn, holds the new ink back, and lets it out at the
speed it was written. The pointer is slowed to match.

The price is a delay, which has to outlast the longest that ink can take to get
here: one capture interval plus about 0.13 s, so 0.2 s at the top rate and two
seconds at one frame every two. Anything that is not ink near the pen's path, a
page turn or a menu, is shown at once. The tablet is not involved.

## Copying the screen

**C** — or ⌘C — puts the tablet's screen on the clipboard, as PNG and TIFF.
There is nothing to type into here, so the bare letter is the shortcut.

**⇧⌃⌥⌘C** does the same from anywhere, without bringing the app forward: the
combination is deep enough that nothing else on the system claims it, and it is
what a single remapped "hyper" key sends. It is a Carbon hot key rather than a
global event monitor, so it needs no Accessibility permission and the keystroke
does not also reach whatever you were typing into.

A hidden mirror has told the tablet to stop capturing, so its last frame can be
minutes old. Copying from a hidden window therefore resumes capture, waits for
one look, and pauses again — about half a second, not one period of the update
rate: resuming wakes the agent from whatever it was waiting for, so it reads the
framebuffer the moment it is told to.

The image is built from the decoded pixels, not grabbed from the window: it is
the full 1404 × 1872 whatever size the window happens to be, without the
letterboxing around it. It is turned the way the window is showing it, so a
screenshot matches what you were looking at.

## Losing the cable

Unplugging is not an error, and neither is a tablet that is still booting: the
app keeps retrying with a backoff, watches for the USB interface appearing, and
reconnects on its own. Four things are worth knowing if you touch this code:

- macOS ignores `SO_SNDTIMEO` for `connect()`. A blocking probe against a
  tablet that is plugged in but not yet answering — the first second or two
  after replugging — stalls for the kernel's full 75-second TCP timeout, so the
  probe is a non-blocking connect polled with its own deadline.
- Whether the cable is in is read from the interface list, not inferred from a
  failed connection, so "connect the tablet" and "looking for reMarkable" are
  never confused and the check cannot block.
- A pulled cable does not reliably surface as a socket error; the stream can
  just go quiet. The agent heartbeats every 2 s so silence is distinguishable
  from an idle screen. That beat comes from its own timer, deliberately not from
  the capture loop: at the slow end of the rate ladder the loop only comes round
  every ten seconds, and a heartbeat carried by it would arrive too late to tell
  a working stream from a wedged one.
- The agent has the same problem from the other end, and would keep capturing
  every stroke for a Mac that is gone. It gives up on a connection once 15 s of
  data has gone unacknowledged, and exits if nobody reconnects within 30 s.

Over Wi-Fi the same problems come back in a different shape:

- The stream runs through an ssh tunnel, so the agent's socket ends at dropbear
  on the tablet itself, which acknowledges everything whether or not the Mac is
  still there. The 15 s above can never run out. Instead the app answers the
  heartbeats, and the agent hangs up after 15 s without an answer.
- The tablet is found by name, `remarkable.local`, which it answers to on any
  network, and at its last address where multicast is blocked.
- An address on a network could be anyone's. The tablet's SSH host key is learned
  only over the cable, and over Wi-Fi it has to match. A software update that
  replaces the key takes plugging in once.

## How it works

The rM2's `/dev/fb0` is a stub — the real pixels live inside the `xochitl`
process. The agent:

1. finds the PID whose `/proc/<pid>/exe` is `/usr/bin/xochitl`,
2. reads `/proc/<pid>/maps` and takes the start of the mapping **after** the
   `/dev/fb0` one, plus a firmware-dependent offset and 8 bytes,
3. `pread`s frames out of `/proc/<pid>/mem` at that address.

Firmware layout, detected from `IMG_VERSION` in `/etc/os-release`:

| Firmware | Stored as | Format | Offset |
|---|---|---|---|
| `< 3.24` | 1872 × 1404 | gray16le, 2 B/px | `0` |
| `>= 3.24` | 1404 × 1872 | BGRA32, 4 B/px | `2629632` |

On USB, pixels do not travel over SSH, which only deploys and launches the agent;
the agent then serves frames over plain TCP, bound to `10.11.99.1:9876` so the
stream is not reachable over Wi-Fi even when Wi-Fi is on. Over Wi-Fi it is bound
to the tablet's loopback interface instead, and the ssh connection that launched
it carries the stream to a socket file on the Mac. Encryption costs the tablet
about 0.1 s of CPU per megabyte: too much for raw video, but only 1 ms for the
few kilobytes of a changed line of handwriting. Either way the app holds the
agent's stdin open, and the agent exits when that closes.

Each frame is diffed against the previous one in 64×64 tiles. Only changed
tiles are sent, collapsed to one byte per pixel unless the tile actually
carries color, then LZ4-compressed in the standard block format — which macOS
decodes natively as `COMPRESSION_LZ4_RAW`, so the app needs no third-party
dependencies. The renderer uploads only the changed tiles into a Metal texture.

## Staying cheap when nothing is happening

Looking at the screen costs about 61 ms of CPU, so the trick is to look as
rarely as possible. Capture is driven by the tablet's own input devices rather
than by a timer:

- **Drawing or touching** — the agent reads `/dev/input/event0`–`event2` and
  wakes the moment the pen presses down (hover doesn't count) or a finger
  lands. Captures at the full rate, and keeps going for 1.5 s after the last
  event so late renders are not missed.
- **Idle** — the loop blocks entirely. A safety poll still looks occasionally,
  for changes no input event announces, starting at 250 ms and doubling up to
  5 s the longer the screen stays still.
- **Window not visible** — minimise the window, cover it, or switch Space and
  the app tells the agent to stop completely. The tablet then does nothing at
  all.

A changing screen also counts as activity, so if the input devices ever can't
be opened the mirror still works, just with a slightly later first stroke.

## Measured on firmware 3.27.3

| | |
|---|---|
| Framebuffer read | 20 ms/frame (10.5 MB at ~526 MB/s) |
| Diff + encode | 41 ms/frame |
| **Ceiling while drawing** | **~16 fps** |
| First (full) frame | 10.5 MB → 150 KB on the wire, 17× |
| Idle traffic | 11 bytes every 2 s |
| **CPU, idle** | **~1% of one core** |
| **CPU, window hidden** | **0%** |
| CPU while drawing | ~100% of one core (of two); `xochitl` stays at 2% |

The ceiling is memory bandwidth, not USB and not compression: every frame has
to stream the new framebuffer and the previous one. Replacing the previous-frame
comparison with per-tile FNV hashing halves the bytes touched and still runs
2× slower, because `bytes.Equal` is hand-written assembly and a Go multiply
chain is not. (goMarkableStream uses xxhash, which is built to avoid exactly
the serial-dependency problem that made FNV slow, so that approach may well
win where this one lost — it hasn't been tried here.) 16 fps is roughly the
rate the e-ink panel itself updates at.

## Debugging the agent

Run it directly on the tablet:

```sh
ssh root@10.11.99.1 /tmp/rm-agent -bench 40      # time read vs. encode
ssh root@10.11.99.1 /tmp/rm-agent -png /tmp/f.png # capture one frame
ssh root@10.11.99.1 /tmp/rm-agent -scan /tmp/scan # try every known layout
```

If a firmware update moves the framebuffer, `-png` still produces a
recognizable but shifted image; rows of shift × stride gives the correction,
which you can pass back with `-offset`.

## License

[MIT](LICENSE)
