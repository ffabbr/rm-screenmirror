package main

import (
	"context"
	"io"
	"net"
	"sync"
	"time"
)

// heartbeatInterval is how long the client may go without hearing from us
// before it is entitled to assume the link is wedged. The Mac app's stall
// watchdog is set to several times this.
const heartbeatInterval = 2 * time.Second

// minIdleWait is the first, shortest wait between safety looks while idle.
const minIdleWait = 250 * time.Millisecond

// captureOptions is how hard to work, as set on the command line.
type captureOptions struct {
	interval time.Duration // between captures while active; the client can change it
	grace    time.Duration // how long to stay active after the last sign of life
	idlePoll time.Duration // longest wait between safety looks; 0 disables them
	silence  time.Duration // how long the client may say nothing; 0 is forever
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
	ctx context.Context, conn net.Conn, fb *Framebuffer,
	watcher *ActivityWatcher, orientation *orientationWatcher, opts captureOptions,
) {
	// Done as soon as the client is gone, whoever notices first. An idle loop
	// has nothing to write and would never find out by itself.
	ctx, hangUp := context.WithCancel(ctx)
	defer hangUp()
	// A client that stopped reading leaves writes blocked, and the loop stuck in
	// one would never see that ctx is done.
	defer context.AfterFunc(ctx, func() { conn.Close() })()

	// Rotations arrive on the watcher's own goroutine, so every write to the
	// socket has to go through one lock or two messages could interleave and
	// leave the client parsing garbage.
	out := newLockedWriter(conn)

	if err := writeHello(out, fb.Layout); err != nil {
		logf("write hello: %v", err)
		return
	}

	// Everything else that writes starts only once the hello is on the wire,
	// so nothing can overtake the header that tells the client how to read it.
	go func() {
		defer hangUp()
		beat(ctx, out)
	}()

	orientation.Attach(func(value uint8) {
		if _, err := out.Write(orientationMessage(value)); err != nil {
			vlogf("orientation write: %v", err)
		}
	})
	defer orientation.Detach()

	// The client can pause us and change the capture rate on the fly, so a
	// settings slider does not have to restart the agent.
	ctl := newControlState(opts.interval)
	go func() {
		defer hangUp()
		vlogf("control read: %v", listenForClient(conn, ctl, opts.silence))
	}()

	go streamPen(ctx, out, &watcher.pen, fb.Layout, ctl)

	enc := NewEncoder(fb.Layout)
	frame := make([]byte, fb.Layout.SizeBytes())
	stats := captureStats{since: time.Now()}
	lastActivity := time.Now()
	var idle idleBackoff

	// Wait out a pause request before doing any work at all.
	for ctl.waitWhilePaused(ctx) {
		// We are about to look, which is all a wake-up asks for.
		select {
		case <-ctl.wake:
		default:
		}
		// Any input since the last look counts as activity.
		select {
		case <-watcher.Pulse():
			lastActivity = time.Now()
		default:
		}

		interval := ctl.Interval()
		started := time.Now()
		if err := fb.Read(frame); err != nil {
			logf("framebuffer read: %v", err)
			return
		}

		// Send only what changed. Telling the client we are still alive is the
		// heartbeat's job, and deliberately not this loop's: it runs at
		// whatever rate the user asked for, which can be far slower than
		// liveness needs to be reported.
		body, tiles := enc.Encode(frame)
		if tiles > 0 {
			if _, err := out.Write(body); err != nil {
				vlogf("write: %v", err)
				return
			}
			// A changing screen counts as activity too. That keeps the loop
			// responsive while a page renders, and is the whole mechanism if
			// the input devices could not be opened.
			lastActivity = time.Now()
			idle.reset()
		}
		stats.add(tiles, len(body), enc.TileCount())

		if time.Since(lastActivity) <= opts.grace {
			// Active: sleep out the full interval. Deliberately not woken by
			// input: pen events arrive far faster than the capture rate, so
			// letting them cut this short would ignore the configured rate
			// entirely and capture flat out. A pulse stays queued and is
			// picked up at the top of the loop.
			select {
			case <-time.After(interval - time.Since(started)):
			case <-ctl.wake:
			case <-ctx.Done():
			}
			continue
		}

		// Idle: stop looking at the screen and block. This is where the
		// savings are.
		var safety <-chan time.Time
		if opts.idlePoll > 0 {
			safety = time.After(idle.next(interval, opts.idlePoll))
		}
		select {
		case <-watcher.Pulse():
			lastActivity = time.Now()
			idle.reset()
		case <-safety:
		case <-ctl.wake:
		case <-ctx.Done():
		}
	}
}

// idleBackoff spaces out the safety looks while idle. The wait starts short and
// doubles, because someone who just stopped writing is likely to start again
// shortly, while a screen that has been still for a minute rarely changes on
// its own. This also means that if the input devices ever stop reporting, the
// mirror degrades to a slightly late first stroke rather than a five-second
// one.
type idleBackoff struct {
	wait time.Duration
}

func (b *idleBackoff) reset() { b.wait = 0 }

// next is how long to wait before the next look. Never less than the capture
// interval: at a very slow rate the safety poll has to slow down with it, or
// it becomes the faster path.
func (b *idleBackoff) next(interval, idlePoll time.Duration) time.Duration {
	shortest := max(minIdleWait, interval)
	longest := max(idlePoll, interval)
	wait := min(max(b.wait, shortest), longest)
	b.wait = wait * 2
	return wait
}

// captureStats logs what the loop has been doing, every few seconds.
type captureStats struct {
	since               time.Time
	looks, tiles, bytes int
}

func (s *captureStats) add(tiles, bytes, tilesPerLook int) {
	s.looks++
	s.tiles += tiles
	s.bytes += bytes

	elapsed := time.Since(s.since)
	if elapsed < 5*time.Second {
		return
	}
	logf("%.1f fps, %.1f KB/s, %.1f%% tiles changed",
		float64(s.looks)/elapsed.Seconds(),
		float64(s.bytes)/elapsed.Seconds()/1024,
		100*float64(s.tiles)/float64(s.looks*tilesPerLook))
	*s = captureStats{since: time.Now()}
}

// beat keeps the connection audible while the capture loop is quiet, until a
// write fails or ctx is done.
//
// It has to be its own goroutine rather than a check inside the loop: at a slow
// capture rate the loop only comes round every few seconds — every ten, at the
// bottom of the ladder — and a heartbeat that can only be sent on the way past
// is no faster than the thing it is meant to be independent of. That is exactly
// how a working stream at one frame per ten seconds looked to the client like a
// hung one, and got itself reconnected every few seconds.
func beat(ctx context.Context, out *lockedWriter) {
	// Tick faster than the interval so a beat is never a full period late.
	ticker := time.NewTicker(heartbeatInterval / 2)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			if out.sinceLastWrite() < heartbeatInterval {
				continue
			}
			if _, err := out.Write(emptyFrame); err != nil {
				vlogf("heartbeat write: %v", err)
				return
			}
		case <-ctx.Done():
			return
		}
	}
}

// lockedWriter serialises the capture loop's frames against the orientation
// watcher's, the pen's and the heartbeat's messages, and remembers when the
// client last heard anything at all.
type lockedWriter struct {
	mu   sync.Mutex
	w    io.Writer
	last time.Time
}

func newLockedWriter(w io.Writer) *lockedWriter {
	return &lockedWriter{w: w, last: time.Now()}
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.last = time.Now()
	return l.w.Write(p)
}

// sinceLastWrite is how long the socket has been quiet.
func (l *lockedWriter) sinceLastWrite() time.Duration {
	l.mu.Lock()
	defer l.mu.Unlock()
	return time.Since(l.last)
}
