package main

import (
	"encoding/binary"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

// The client sends control messages back up the same connection: whether
// anyone is looking, and how often to capture. Both are things the user can
// change at any moment, and neither is worth restarting the agent over.

const (
	controlPause       = 0x00
	controlResume      = 0x01
	controlSetInterval = 0x02 // followed by a uint32 of milliseconds
)

// controlState is the live, client-adjustable state of the capture loop.
type controlState struct {
	mu       sync.Mutex
	paused   bool
	resumeCh chan struct{}

	intervalNanos atomic.Int64
}

func newControlState(interval time.Duration) *controlState {
	c := &controlState{resumeCh: make(chan struct{})}
	c.intervalNanos.Store(int64(interval))
	return c
}

// Interval is the current time between captures while the user is active.
func (c *controlState) Interval() time.Duration {
	return time.Duration(c.intervalNanos.Load())
}

func (c *controlState) setInterval(d time.Duration) {
	// Guard against a client asking for something absurd. The upper bound
	// keeps a very slow setting from looking like a hang; the lower bound is
	// well past what the hardware can sustain anyway.
	if d < 10*time.Millisecond {
		d = 10 * time.Millisecond
	}
	if d > 60*time.Second {
		d = 60 * time.Second
	}
	if c.intervalNanos.Swap(int64(d)) != int64(d) {
		logf("capture rate set to one frame every %v", d)
	}
}

func (c *controlState) setPaused(paused bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.paused == paused {
		return
	}
	c.paused = paused
	if !paused {
		close(c.resumeCh)
		c.resumeCh = make(chan struct{})
		logf("client window visible again; capture resumed")
		return
	}
	logf("client hid its window; capture paused")
}

// waitWhilePaused blocks while paused. It reports false if the agent is
// shutting down.
func (c *controlState) waitWhilePaused(done <-chan struct{}) bool {
	for {
		c.mu.Lock()
		paused := c.paused
		resume := c.resumeCh
		c.mu.Unlock()

		if !paused {
			return true
		}
		select {
		case <-resume:
		case <-done:
			return false
		}
	}
}

// readControl consumes control messages for as long as the connection lasts.
// Messages can be split across reads, so this keeps a little parser state.
func readControl(conn net.Conn, ctl *controlState, done <-chan struct{}) {
	buf := make([]byte, 64)
	var pending []byte // bytes of a partially received message

	for {
		n, err := conn.Read(buf)
		if err != nil {
			if err != io.EOF {
				vlogf("control read: %v", err)
			}
			// Never leave the capture loop stuck paused after a disconnect.
			ctl.setPaused(false)
			return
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
			default:
				vlogf("unknown control byte %#x; resynchronising", pending[0])
				pending = pending[1:]
			}
		}

		select {
		case <-done:
			return
		default:
		}
	}
}
