// rm-agent runs on a reMarkable 2 and streams the screen over a plain TCP
// socket on the USB link. It writes nothing to persistent storage and exits as
// soon as its client goes away.
package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// protocolVersion is bumped whenever the wire format changes incompatibly.
const protocolVersion = 1

var verbose bool

func logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "rm-agent: "+format+"\n", args...)
}

func vlogf(format string, args ...any) {
	if verbose {
		logf(format, args...)
	}
}

func main() {
	var (
		listenAddr = flag.String("listen", "10.11.99.1:9876", "address to listen on; defaults to the USB link only, so the stream is never exposed over Wi-Fi")
		maxFPS     = flag.Float64("maxfps", 15, "capture rate ceiling while the screen is changing; the rM2 tops out near 16, being memory-bandwidth bound on the 10.5 MB framebuffer")
		grace      = flag.Duration("grace", 1500*time.Millisecond, "keep capturing at full rate this long after the last pen or touch event")
		idlePoll   = flag.Duration("idlepoll", 5*time.Second, "while idle, look at the screen this often to catch changes no input event announces; 0 disables")
		clientWait = flag.Duration("clientwait", 60*time.Second, "exit if no client connects within this long")
		offset     = flag.Int64("offset", -1, "override the framebuffer pointer offset (debug)")
		pngPath    = flag.String("png", "", "capture a single frame to this PNG file and exit (debug)")
		scanDir    = flag.String("scan", "", "dump candidate frames for every known layout into this directory and exit (debug)")
		bench      = flag.Int("bench", 0, "time this many capture iterations and exit (debug)")
	)
	flag.BoolVar(&verbose, "v", false, "verbose logging")
	flag.Parse()

	if *scanDir != "" {
		if err := runScan(*scanDir); err != nil {
			logf("scan failed: %v", err)
			os.Exit(1)
		}
		return
	}

	fb, err := OpenFramebuffer(*offset, *offset >= 0)
	if err != nil {
		logf("cannot open framebuffer: %v", err)
		os.Exit(1)
	}
	defer fb.Close()
	logf("xochitl pid %s, framebuffer at 0x%x, %dx%d %s (%d bytes)",
		fb.PID(), fb.Addr(), fb.Layout.Width, fb.Layout.Height,
		fb.Layout.Format, fb.Layout.SizeBytes())

	if *pngPath != "" {
		if err := capturePNG(fb, *pngPath); err != nil {
			logf("capture failed: %v", err)
			os.Exit(1)
		}
		logf("wrote %s", *pngPath)
		return
	}

	if *bench > 0 {
		if err := runBench(fb, *bench); err != nil {
			logf("bench failed: %v", err)
			os.Exit(1)
		}
		return
	}

	if err := serve(fb, *listenAddr, *maxFPS, *grace, *idlePoll, *clientWait); err != nil {
		logf("%v", err)
		os.Exit(1)
	}
}

// stdinIsPipe reports whether stdin is a pipe, as opposed to a terminal or
// /dev/null.
func stdinIsPipe() bool {
	info, err := os.Stdin.Stat()
	if err != nil {
		return false
	}
	return info.Mode()&os.ModeNamedPipe != 0
}

func serve(fb *Framebuffer, addr string, maxFPS float64, grace, idlePoll, clientWait time.Duration) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("listen on %s: %w", addr, err)
	}
	defer ln.Close()
	logf("listening on %s", addr)

	// Shut down on a signal, when our ssh session's stdin closes, or when
	// nobody has connected for a while. Between them, the agent can't be
	// left running on the tablet by accident.
	done := make(chan struct{})
	var once sync.Once
	shutdown := func(why string) {
		once.Do(func() {
			logf("shutting down: %s", why)
			close(done)
			ln.Close()
		})
	}

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		if s, ok := <-sig; ok {
			shutdown("signal " + s.String())
		}
	}()

	// The Mac app launches us over ssh and holds stdin open as a pipe. If that
	// pipe closes, the app is gone and so are we. Only watch when stdin really
	// is a pipe: started by hand it is usually /dev/null, which reads EOF
	// immediately and would shut us down before we ever served anything.
	if stdinIsPipe() {
		go func() {
			io.Copy(io.Discard, os.Stdin)
			shutdown("stdin closed")
		}()
	} else {
		vlogf("stdin is not a pipe; not using it as a shutdown signal")
	}

	watcher := WatchActivity()
	defer watcher.Close()
	if watcher.Available() {
		logf("watching input devices; capture idles until you touch the tablet")
	} else {
		logf("no input devices available; falling back to change-driven polling")
	}

	orientation := WatchOrientation(done)

	idleTimer := time.AfterFunc(clientWait, func() { shutdown("no client connected") })

	for {
		conn, err := ln.Accept()
		if err != nil {
			select {
			case <-done:
				return nil
			default:
				return fmt.Errorf("accept: %w", err)
			}
		}
		idleTimer.Stop()

		if tcp, ok := conn.(*net.TCPConn); ok {
			// Latency matters far more than packet efficiency here.
			tcp.SetNoDelay(true)
		}
		logf("client connected from %s", conn.RemoteAddr())
		streamTo(conn, fb, watcher, orientation, maxFPS, grace, idlePoll, done)
		conn.Close()
		logf("client disconnected")

		select {
		case <-done:
			return nil
		default:
		}
		idleTimer.Reset(clientWait)
	}
}

// lockedWriter serialises the capture loop's frames against the orientation
// watcher's messages.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

// writeHello sends the one-time stream header describing the geometry.
func writeHello(w io.Writer, layout Layout) error {
	var hdr [20]byte
	copy(hdr[0:4], "RMFB")
	hdr[4] = protocolVersion
	hdr[5] = byte(layout.Format)
	binary.LittleEndian.PutUint32(hdr[6:10], uint32(layout.Width))
	binary.LittleEndian.PutUint32(hdr[10:14], uint32(layout.Height))
	binary.LittleEndian.PutUint16(hdr[14:16], TileSize)
	if layout.Flipped {
		hdr[16] = 1
	}
	_, err := w.Write(hdr[:])
	return err
}

// streamTo runs the capture loop for one connected client, returning when the
// client goes away or the agent is shutting down.
//
// The loop is driven by input events rather than by a fixed timer. While the
// user is drawing it captures at the full rate; once they stop it blocks
// entirely, waking only on the next pen or touch event or on the slow safety
// poll. Idling this way costs essentially nothing, where polling continuously
// costs about 12% of a core.
func streamTo(
	conn net.Conn, fb *Framebuffer, watcher *ActivityWatcher,
	orientation *orientationWatcher,
	maxFPS float64, grace, idlePoll time.Duration, done <-chan struct{},
) {
	// Rotations arrive on the watcher's own goroutine, so every write to the
	// socket has to go through one lock or two messages could interleave and
	// leave the client parsing garbage.
	out := &lockedWriter{w: conn}

	if err := writeHello(out, fb.Layout); err != nil {
		logf("write hello: %v", err)
		return
	}

	orientation.Attach(func(value uint8) {
		if _, err := out.Write(orientationMessage(value)); err != nil {
			vlogf("orientation write: %v", err)
		}
	})
	defer orientation.Detach()

	// The client can pause us and change the capture rate on the fly, so a
	// settings slider does not have to restart the agent.
	ctl := newControlState(time.Duration(float64(time.Second) / maxFPS))
	go readControl(conn, ctl, done)

	enc := NewEncoder(fb.Layout)
	enc.Invalidate() // a new client needs a complete picture to start from
	frame := make([]byte, fb.Layout.SizeBytes())

	lastActivity := time.Now()
	lastSend := time.Now()

	// How long to wait between safety looks while idle. It starts short and
	// doubles, because someone who just stopped writing is likely to start
	// again shortly, while a screen that has been still for a minute rarely
	// changes on its own. This also means that if the input devices ever stop
	// reporting, the mirror degrades to a slightly late first stroke rather
	// than a five-second one.
	const minIdleWait = 250 * time.Millisecond
	idleWait := minIdleWait

	// Rolling stats, logged every few seconds.
	var statFrames, statTiles int
	var statBytes int64
	statSince := time.Now()

	for {
		select {
		case <-done:
			return
		default:
		}

		// Wait out a pause request before doing any work at all.
		if !ctl.waitWhilePaused(done) {
			return
		}
		interval := ctl.Interval()

		// Any input since the last look counts as activity.
		for drained := false; !drained; {
			select {
			case <-watcher.Pulse():
				lastActivity = time.Now()
			default:
				drained = true
			}
		}

		started := time.Now()
		if err := fb.Read(frame); err != nil {
			logf("framebuffer read: %v", err)
			return
		}

		body, tiles := enc.Encode(frame)

		// Send whenever something changed, plus a periodic heartbeat so the
		// client can tell the difference between "idle" and "hung".
		if tiles > 0 || time.Since(lastSend) > 2*time.Second {
			if _, err := out.Write(body); err != nil {
				vlogf("write: %v", err)
				return
			}
			lastSend = time.Now()
			statBytes += int64(len(body))
		}

		// A changing screen counts as activity too. That keeps the loop
		// responsive while a page renders, and is the whole mechanism if the
		// input devices could not be opened.
		if tiles > 0 {
			lastActivity = time.Now()
			idleWait = minIdleWait
		}
		statFrames++
		statTiles += tiles

		if time.Since(statSince) >= 5*time.Second && statFrames > 0 {
			secs := time.Since(statSince).Seconds()
			logf("%.1f fps, %.1f KB/s, %.1f%% tiles changed",
				float64(statFrames)/secs,
				float64(statBytes)/secs/1024,
				100*float64(statTiles)/float64(statFrames*enc.TileCount()))
			statFrames, statTiles, statBytes, statSince = 0, 0, 0, time.Now()
		}

		if time.Since(lastActivity) <= grace {
			// Active: pace at the capture rate, but cut the wait short if
			// something happens.
			// Sleep out the full interval. Deliberately not woken by input:
			// pen events arrive far faster than the capture rate, so letting
			// them cut this short would ignore the configured rate entirely
			// and capture flat out. Pulses stay queued and are picked up by
			// the drain at the top of the loop.
			if sleep := interval - time.Since(started); sleep > 0 {
				select {
				case <-time.After(sleep):
				case <-done:
					return
				}
			}
			continue
		}

		// Idle: stop looking at the screen and block. This is where the
		// savings are.
		var safety <-chan time.Time
		var timer *time.Timer
		if idlePoll > 0 {
			// Never look more often while idle than the user asked us to look
			// while they are active. At a very slow capture rate the safety
			// poll has to slow down with it, or it becomes the faster path.
			floor, ceiling := minIdleWait, idlePoll
			if interval > floor {
				floor = interval
			}
			if interval > ceiling {
				ceiling = interval
			}
			if idleWait < floor {
				idleWait = floor
			}
			if idleWait > ceiling {
				idleWait = ceiling
			}
			timer = time.NewTimer(idleWait)
			safety = timer.C
			idleWait *= 2
		}
		select {
		case <-watcher.Pulse():
			lastActivity = time.Now()
			idleWait = minIdleWait
		case <-safety:
		case <-done:
			if timer != nil {
				timer.Stop()
			}
			return
		}
		if timer != nil {
			timer.Stop()
		}
	}
}
