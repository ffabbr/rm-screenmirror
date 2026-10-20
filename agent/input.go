package main

import (
	"encoding/binary"
	"os"
	"sync"
	"sync/atomic"
)

// Watching the tablet's input devices is what keeps this cheap when nothing is
// happening. Polling the framebuffer costs ~61 ms per look; waiting on an
// input device costs nothing at all. So we only capture when the user is
// actually doing something, plus a slow safety poll for changes that no
// touch or pen event announces.

// struct input_event on this 32-bit kernel: struct timeval (two 32-bit longs)
// followed by type u16, code u16, value s32.
const inputEventSize = 16

const (
	evSyn = 0
	evKey = 1
	evAbs = 3

	absX = 0
	absY = 1

	// BTN_TOOL_PEN and BTN_TOOL_RUBBER go to 1 when the tip or the eraser
	// comes into the digitizer's range, about a centimetre above the glass,
	// and back to 0 when it leaves. That is the hover the pointer follows.
	btnToolPen    = 0x140
	btnToolRubber = 0x141

	// ABS_PRESSURE. The digitizer reports the pen while it hovers, so
	// pressure is what distinguishes drawing from merely being nearby.
	absPressure = 24

	// Matches goMarkableStream's threshold: below this the pen is hovering
	// and the page is not changing.
	penPressureThreshold = 100
)

// inputDevice describes one device to watch.
type inputDevice struct {
	path string
	// pen devices report hover events that should not count as activity.
	isPen bool
}

var watchedDevices = []inputDevice{
	{path: "/dev/input/event0"},              // power key: catches sleep/wake
	{path: "/dev/input/event1", isPen: true}, // Wacom digitizer
	{path: "/dev/input/event2"},              // multitouch
}

// ActivityWatcher reports when the user touches the tablet.
type ActivityWatcher struct {
	pulse chan struct{}
	pen   penTracker
	files []*os.File
	once  sync.Once
	// seen counts interactions, so -v can confirm the input devices are
	// really being decoded rather than silently producing nothing.
	seen atomic.Int64
}

// Seen reports how many interactions have been observed.
func (w *ActivityWatcher) Seen() int64 { return w.seen.Load() }

// WatchActivity opens the input devices and starts watching them. It succeeds
// even if some devices cannot be opened; check Available to find out whether
// any are being watched.
func WatchActivity() *ActivityWatcher {
	w := newActivityWatcher()
	for _, device := range watchedDevices {
		f, err := os.Open(device.path)
		if err != nil {
			logf("cannot watch %s (%v); falling back to polling for it", device.path, err)
			continue
		}
		if device.isPen {
			w.pen.readRanges(f)
		}
		w.files = append(w.files, f)
		go w.watch(f, device.isPen)
	}
	return w
}

func newActivityWatcher() *ActivityWatcher {
	return &ActivityWatcher{pulse: make(chan struct{}, 1), pen: newPenTracker()}
}

// Available reports whether at least one input device is being watched.
func (w *ActivityWatcher) Available() bool { return len(w.files) > 0 }

// Pulse fires when the user interacts with the tablet. It is coalescing: a
// burst of events produces a single wake-up.
func (w *ActivityWatcher) Pulse() <-chan struct{} { return w.pulse }

// Close stops watching. Closing the files unblocks the reader goroutines.
func (w *ActivityWatcher) Close() {
	w.once.Do(func() {
		for _, f := range w.files {
			f.Close()
		}
	})
}

func (w *ActivityWatcher) signal() {
	select {
	case w.pulse <- struct{}{}:
	default: // a wake-up is already pending; one is enough
	}
}

func (w *ActivityWatcher) watch(f *os.File, isPen bool) {
	buf := make([]byte, inputEventSize*64)
	var pressure int32
	// The pen's state as of the events read so far. It is published only on
	// SYN, which is where the kernel says a report is complete, so a reader
	// never sees a new X paired with the previous report's Y.
	var pen penSample

	for {
		n, err := f.Read(buf)
		if err != nil {
			return // device closed, or the tablet took it away
		}

		active := false
		for off := 0; off+inputEventSize <= n; off += inputEventSize {
			typ := binary.LittleEndian.Uint16(buf[off+8:])
			code := binary.LittleEndian.Uint16(buf[off+10:])
			value := int32(binary.LittleEndian.Uint32(buf[off+12:]))

			if isPen {
				switch {
				case typ == evAbs && code == absPressure:
					pressure = value
				case typ == evAbs && code == absX:
					pen.x = value
				case typ == evAbs && code == absY:
					pen.y = value
				case typ == evKey && (code == btnToolPen || code == btnToolRubber):
					pen.inRange = value != 0
				}
			}
			if typ == evSyn {
				if isPen {
					pen.touching = pressure > penPressureThreshold
					w.pen.publish(pen)
				}
				continue // frame separator, not an interaction
			}
			if isPen && pressure <= penPressureThreshold {
				continue // hovering, not drawing
			}
			active = true
		}
		if active {
			w.seen.Add(1)
			vlogf("input activity on %s", f.Name())
			w.signal()
		}
	}
}
