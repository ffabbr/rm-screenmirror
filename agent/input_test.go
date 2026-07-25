package main

import (
	"encoding/binary"
	"os"
	"testing"
	"time"
)

// event builds one raw input_event as the 32-bit ARM kernel lays it out:
// two 32-bit timeval longs, then type, code and value.
func event(typ, code uint16, value int32) []byte {
	b := make([]byte, inputEventSize)
	binary.LittleEndian.PutUint32(b[0:], 1700000000) // tv_sec
	binary.LittleEndian.PutUint32(b[4:], 0)          // tv_usec
	binary.LittleEndian.PutUint16(b[8:], typ)
	binary.LittleEndian.PutUint16(b[10:], code)
	binary.LittleEndian.PutUint32(b[12:], uint32(value))
	return b
}

// feed runs the watcher against a pipe carrying the given events and reports
// whether an activity pulse arrived.
func feed(t *testing.T, isPen bool, events ...[]byte) bool {
	t.Helper()

	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()

	watcher := &ActivityWatcher{pulse: make(chan struct{}, 1)}
	go watcher.watch(r, isPen)

	go func() {
		for _, e := range events {
			w.Write(e)
		}
		w.Close()
	}()

	select {
	case <-watcher.Pulse():
		return true
	case <-time.After(time.Second):
		return false
	}
}

func TestPenHoverIsNotActivity(t *testing.T) {
	// Hovering reports position and distance but no meaningful pressure, and
	// leaves no mark on the page — so it must not wake the capture loop.
	hover := [][]byte{
		event(evAbs, 25 /* ABS_DISTANCE */, 60),
		event(evAbs, 0 /* ABS_X */, 8000),
		event(evAbs, absPressure, 0),
		event(evSyn, 0, 0),
	}
	if feed(t, true, hover...) {
		t.Error("pen hover was treated as activity")
	}
}

func TestPenContactIsActivity(t *testing.T) {
	contact := [][]byte{
		event(evAbs, absPressure, 1800),
		event(evAbs, 0 /* ABS_X */, 8000),
		event(evSyn, 0, 0),
	}
	if !feed(t, true, contact...) {
		t.Error("pen contact was not detected as activity")
	}
}

func TestPenPressureBelowThresholdIgnored(t *testing.T) {
	light := [][]byte{
		event(evAbs, absPressure, penPressureThreshold-1),
		event(evAbs, 0, 8000),
		event(evSyn, 0, 0),
	}
	if feed(t, true, light...) {
		t.Error("sub-threshold pressure was treated as activity")
	}
}

func TestTouchIsActivity(t *testing.T) {
	// The touchscreen has no pressure gating: any report is a real finger.
	touch := [][]byte{
		event(evAbs, 53 /* ABS_MT_POSITION_X */, 400),
		event(evSyn, 0, 0),
	}
	if !feed(t, false, touch...) {
		t.Error("touch was not detected as activity")
	}
}

func TestSyncAloneIsNotActivity(t *testing.T) {
	if feed(t, false, event(evSyn, 0, 0)) {
		t.Error("a bare SYN separator was treated as activity")
	}
}
