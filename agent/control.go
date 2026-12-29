package main

import (
	"context"
	"encoding/binary"
	"io"
	"sync"
	"time"
)

// The client sends control messages back up the same connection: whether
// anyone is looking, and how often to capture. Both are things the user can
// change at any moment, and neither is worth restarting the agent over. Over
// Wi-Fi it also says that it is still there; see listenForClient.

const (
	controlPause       = 0x00
	controlResume      = 0x01
	controlSetInterval = 0x02 // followed by a uint32 of milliseconds
	controlStillHere   = 0x03 // means nothing beyond having arrived
)

// controlState is the live, client-adjustable state of the capture loop.
type controlState struct {
	mu       sync.Mutex
	paused   bool
	resumed  chan struct{} // closed on resume, and replaced
	interval time.Duration

	// wake fires when there is a reason to look at the screen right away: the
	// client came back, or asked for a different rate. Without it either would
	// have to sit out whatever wait the capture loop is in, which at the slow
	// end of the rate ladder is ten seconds.
	wake chan struct{}
}

func newControlState(interval time.Duration) *controlState {
	return &controlState{
		resumed:  make(chan struct{}),
		interval: clampInterval(interval),
		wake:     make(chan struct{}, 1),
	}
}

// clampInterval guards against a client asking for something absurd. The upper
// bound keeps a very slow setting from looking like a hang; the lower bound is
// well past what the hardware can sustain anyway.
func clampInterval(d time.Duration) time.Duration {
	return min(max(d, 10*time.Millisecond), 60*time.Second)
}

// Interval is the current time between captures while the user is active.
func (c *controlState) Interval() time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.interval
}

func (c *controlState) setInterval(d time.Duration) {
	d = clampInterval(d)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.interval == d {
		return
	}
	c.interval = d
	logf("capture rate set to one frame every %v", d)
	poke(c.wake)
}

func (c *controlState) setPaused(paused bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.paused == paused {
		return
	}
	c.paused = paused
	if paused {
		logf("client hid its window; capture paused")
		return
	}
	logf("client window visible again; capture resumed")
	close(c.resumed)
	c.resumed = make(chan struct{})
	poke(c.wake)
}

// waitWhilePaused blocks while paused. It reports false once ctx is done,
// paused or not.
func (c *controlState) waitWhilePaused(ctx context.Context) bool {
	for ctx.Err() == nil {
		c.mu.Lock()
		paused, resumed := c.paused, c.resumed
		c.mu.Unlock()

		if !paused {
			return true
		}
		select {
		case <-resumed:
		case <-ctx.Done():
		}
	}
	return false
}

// deadlineReader is the half of a net.Conn that readControl's caller needs.
type deadlineReader interface {
	io.Reader
	SetReadDeadline(time.Time) error
}

// silenceLimit fails a read once nothing has arrived for limit.
type silenceLimit struct {
	conn  deadlineReader
	limit time.Duration
}

func (s silenceLimit) Read(p []byte) (int, error) {
	if err := s.conn.SetReadDeadline(time.Now().Add(s.limit)); err != nil {
		return 0, err
	}
	return s.conn.Read(p)
}

// listenForClient is readControl, except that a client which says nothing for
// longer than silence counts as gone; 0 waits forever.
//
// This is what notices a lost link over Wi-Fi, where unackedTimeout cannot:
// there the stream runs through an ssh tunnel, so our socket's other end is
// dropbear, on this very machine. It goes on acknowledging everything we write
// long after the Mac has walked out of range. Only the Mac itself can say that
// it is still there, so over a tunnel it answers our heartbeats.
func listenForClient(conn deadlineReader, ctl *controlState, silence time.Duration) error {
	if silence <= 0 {
		return readControl(conn, ctl)
	}
	return readControl(silenceLimit{conn, silence}, ctl)
}

// readControl consumes control messages until the connection ends.
func readControl(conn io.Reader, ctl *controlState) error {
	buf := make([]byte, 64)
	var pending []byte // messages can be split across reads

	for {
		n, err := conn.Read(buf)
		if err != nil {
			return err
		}
		pending = append(pending, buf[:n]...)

	parse:
		for len(pending) > 0 {
			switch pending[0] {
			case controlPause:
				ctl.setPaused(true)
				pending = pending[1:]
			case controlResume:
				ctl.setPaused(false)
				pending = pending[1:]
			case controlSetInterval:
				if len(pending) < 5 {
					break parse // truncated; wait for the rest
				}
				ms := binary.LittleEndian.Uint32(pending[1:5])
				ctl.setInterval(time.Duration(ms) * time.Millisecond)
				pending = pending[5:]
			case controlStillHere:
				pending = pending[1:]
			default:
				vlogf("unknown control byte %#x; resynchronising", pending[0])
				pending = pending[1:]
			}
		}
	}
}

// poke leaves a wake-up in a channel with room for one. If one is already
// waiting that is enough: whoever receives it looks at the latest state.
func poke(ch chan<- struct{}) {
	select {
	case ch <- struct{}{}:
	default:
	}
}
