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

	watcher := newActivityWatcher()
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

func TestPenHoverIsTracked(t *testing.T) {
	// Hover is not activity, but it is exactly what the pointer follows.
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()

	watcher := newActivityWatcher()
	go watcher.watch(r, true)
	for _, e := range [][]byte{
		event(evKey, btnToolPen, 1),
		event(evAbs, absX, 8000),
		event(evAbs, absY, 3000),
		event(evAbs, absPressure, 0),
		event(evSyn, 0, 0),
	} {
		w.Write(e)
	}
	defer w.Close()

	select {
	case <-watcher.pen.pulse:
	case <-time.After(time.Second):
		t.Fatal("pen hover produced no pointer update")
	}
	want := penSample{x: 8000, y: 3000, inRange: true}
	if got := watcher.pen.latest(); got != want {
		t.Errorf("pen = %+v, want %+v", got, want)
	}
}

func TestPenMapsOntoPortraitScreen(t *testing.T) {
	pen := newPenTracker()
	cases := []struct {
		raw  penSample
		x, y uint16
	}{
		// Digitizer Y runs left to right across the screen, X bottom to top.
		{penSample{x: defaultPenXMax, y: 0}, 0, 0},
		{penSample{x: defaultPenXMax, y: defaultPenYMax}, 1403, 0},
		{penSample{x: 0, y: 0}, 0, 1871},
		{penSample{x: defaultPenXMax / 2, y: defaultPenYMax / 2}, 701, 936},
	}
	for _, c := range cases {
		x, y := pen.toScreen(c.raw, layoutNew)
		if x != c.x || y != c.y {
			t.Errorf("toScreen(%+v) = %d,%d, want %d,%d", c.raw, x, y, c.x, c.y)
		}
	}
}
