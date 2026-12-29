// rm-agent runs on a reMarkable 2 and streams the screen over a plain TCP
// socket: on the USB link directly, and over Wi-Fi from the loopback interface
// through an ssh tunnel. It writes nothing to persistent storage and exits as
// soon as its client goes away.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// unackedTimeout is how long the client may leave data unacknowledged before
// we take it for gone. A pulled cable closes nothing: neither the stream nor
// the ssh session holding our stdin. The kernel would keep retransmitting for
// about fifteen minutes, and until it gave up we would capture every stroke
// for a client that is not there. The heartbeat guarantees there is always
// something to acknowledge. Through a tunnel this never fires, and
// -clientsilence does the job instead; see listenForClient.
const unackedTimeout = 15 * time.Second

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
		silence    = flag.Duration("clientsilence", 0, "hang up on a client that sends nothing for this long; for streams that arrive through a tunnel, which hides a lost link. 0 disables")
		offset     = flag.Int64("offset", -1, "override the framebuffer pointer offset (debug)")
		pngPath    = flag.String("png", "", "capture a single frame to this PNG file and exit (debug)")
		scanDir    = flag.String("scan", "", "dump candidate frames for every known layout into this directory and exit (debug)")
		bench      = flag.Int("bench", 0, "time this many capture iterations and exit (debug)")
	)
	flag.BoolVar(&verbose, "v", false, "verbose logging")
	flag.Parse()
	if *maxFPS <= 0 {
		logf("-maxfps must be positive")
		os.Exit(2)
	}

	if *scanDir != "" {
		if err := runScan(*scanDir); err != nil {
			logf("scan failed: %v", err)
			os.Exit(1)
		}
		return
	}

	fb, err := OpenFramebuffer(*offset)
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

	opts := captureOptions{
		interval: time.Duration(float64(time.Second) / *maxFPS),
		grace:    *grace,
		idlePoll: *idlePoll,
		silence:  *silence,
	}
	if err := serve(fb, *listenAddr, *clientWait, opts); err != nil {
		logf("%v", err)
		os.Exit(1)
	}
}

func serve(fb *Framebuffer, addr string, clientWait time.Duration, opts captureOptions) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("listen on %s: %w", addr, err)
	}
	defer ln.Close()
	logf("listening on %s", addr)

	// Shut down on a signal, when our ssh session's stdin closes, or when
	// nobody has connected for a while. Between them, the agent can't be
	// left running on the tablet by accident.
	ctx, shutdown := context.WithCancelCause(context.Background())
	context.AfterFunc(ctx, func() { ln.Close() }) // unblocks Accept

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	go func() { shutdown(fmt.Errorf("signal %v", <-signals)) }()

	// The Mac app launches us over ssh and holds stdin open as a pipe. If that
	// pipe closes, the app is gone and so are we. Only watch when stdin really
	// is a pipe: started by hand it is usually /dev/null, which reads EOF
	// immediately and would shut us down before we ever served anything.
	if stdinIsPipe() {
		go func() {
			io.Copy(io.Discard, os.Stdin)
			shutdown(errors.New("stdin closed"))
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

	orientation := WatchOrientation(ctx)
	// Leaving before journalctl has been killed would orphan it on the tablet.
	defer func() {
		shutdown(nil)
		<-orientation.finished
	}()

	noClient := time.AfterFunc(clientWait, func() { shutdown(errors.New("no client connected")) })

	for {
		conn, err := ln.Accept()
		if ctx.Err() != nil {
			if err == nil {
				conn.Close()
			}
			logf("shutting down: %v", context.Cause(ctx))
			return nil
		}
		if err != nil {
			return fmt.Errorf("accept: %w", err)
		}
		noClient.Stop()

		// Always TCP, that being what we listen on.
		tcp := conn.(*net.TCPConn)
		// Latency matters far more than packet efficiency here.
		tcp.SetNoDelay(true)
		if err := setUnackedTimeout(tcp, unackedTimeout); err != nil {
			logf("cannot bound a dead connection: %v", err)
		}

		logf("client connected from %s", conn.RemoteAddr())
		streamTo(ctx, conn, fb, watcher, orientation, opts)
		conn.Close()
		logf("client disconnected")
		noClient.Reset(clientWait)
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
