package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"
)

func TestIdleBackoff(t *testing.T) {
	const ms = time.Millisecond
	cases := []struct {
		name               string
		interval, idlePoll time.Duration
		want               []time.Duration
	}{
		{"full rate", 66 * ms, 5000 * ms,
			[]time.Duration{250 * ms, 500 * ms, 1000 * ms, 2000 * ms, 4000 * ms, 5000 * ms, 5000 * ms}},
		// Never more often than the user asked for while active.
		{"slowest rate", 10000 * ms, 5000 * ms, []time.Duration{10000 * ms, 10000 * ms}},
	}
	for _, c := range cases {
		var b idleBackoff
		for i, want := range c.want {
			if got := b.next(c.interval, c.idlePoll); got != want {
				t.Errorf("%s: wait %d = %v, want %v", c.name, i, got, want)
			}
		}
		b.reset()
		if got := b.next(c.interval, c.idlePoll); got != c.want[0] {
			t.Errorf("%s: after reset = %v, want %v", c.name, got, c.want[0])
		}
	}
}

func woken(c *controlState) bool {
	select {
	case <-c.wake:
		return true
	default:
		return false
	}
}

func TestControlWakesTheCaptureLoop(t *testing.T) {
	ctl := newControlState(10 * time.Second)

	ctl.setPaused(false)
	ctl.setInterval(10 * time.Second)
	ctl.setPaused(true)
	if woken(ctl) {
		t.Error("nothing to look at, but the loop was woken")
	}
	ctl.setPaused(false)
	if !woken(ctl) {
		t.Error("resuming did not wake the loop")
	}
	ctl.setInterval(time.Second)
	if !woken(ctl) {
		t.Error("a new rate did not wake the loop")
	}
}

func TestWaitWhilePausedEndsWithItsContext(t *testing.T) {
	ctl := newControlState(time.Second)
	ctl.setPaused(true)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if ctl.waitWhilePaused(ctx) {
		t.Error("reported running while paused")
	}
	ctl.setPaused(false)
	if ctl.waitWhilePaused(ctx) {
		t.Error("reported running after its context ended")
	}
}

func TestReadControlJoinsSplitMessages(t *testing.T) {
	ctl := newControlState(time.Second)
	r, w := io.Pipe()
	go func() {
		w.Write([]byte{controlPause, controlSetInterval, 0xF4})
		w.Write([]byte{0x01, 0, 0}) // 0x1F4 is 500 ms
		w.Close()
	}()
	if err := readControl(r, ctl); err != io.EOF {
		t.Errorf("err = %v, want EOF", err)
	}
	if !ctl.paused || ctl.Interval() != 500*time.Millisecond {
		t.Errorf("paused %v, interval %v; want true, 500ms", ctl.paused, ctl.Interval())
	}
}

func TestSilentClientIsHungUpOn(t *testing.T) {
	const silence = 80 * time.Millisecond
	agent, mac := net.Pipe()
	defer mac.Close()
	ctl := newControlState(time.Second)

	done := make(chan error, 1)
	go func() { done <- listenForClient(agent, ctl, silence) }()

	// Saying anything at all, for several times the limit, keeps it going.
	for range 8 {
		if _, err := mac.Write([]byte{controlStillHere}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(silence / 4)
	}
	select {
	case err := <-done:
		t.Fatalf("hung up on a client that was talking: %v", err)
	default:
	}
	if ctl.paused || ctl.Interval() != time.Second {
		t.Error("saying it is still here changed something")
	}

	select {
	case err := <-done:
		if !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("err = %v, want a deadline", err)
		}
	case <-time.After(2 * time.Second):
		t.Error("never hung up on a silent client")
	}
}

// The exact bytes, since the Swift half of the protocol is written against them.
func TestMessagesOnTheWire(t *testing.T) {
	cases := []struct {
		name      string
		got, want []byte
	}{
		{"heartbeat", emptyFrame, []byte{0, 2, 0, 0, 0, 2, 0, 0, 0, 0, 0}},
		{"orientation", orientationMessage(orientationInvertedLandscape),
			[]byte{2, 1, 0, 0, 0, 1, 0, 0, 0, 3}},
		{"pen", penMessage(penTouching, 0x0102, 0x0304),
			[]byte{4, 5, 0, 0, 0, 5, 0, 0, 0, 2, 0x02, 0x01, 0x04, 0x03}},
	}
	for _, c := range cases {
		if !bytes.Equal(c.got, c.want) {
			t.Errorf("%s = %v, want %v", c.name, c.got, c.want)
		}
	}
	var hello bytes.Buffer
	if err := writeHello(&hello, layoutNew); err != nil {
		t.Fatal(err)
	}
	want := []byte{'R', 'M', 'F', 'B', 2, 1, 0x7C, 5, 0, 0, 0x50, 7, 0, 0, 64, 0, 0, 0, 0, 0}
	if !bytes.Equal(hello.Bytes(), want) {
		t.Errorf("hello = %v, want %v", hello.Bytes(), want)
	}
}
