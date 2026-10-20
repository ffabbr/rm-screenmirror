package main

import (
	"encoding/binary"
	"os"
	"sync"
	"time"
)

// The pen pointer: where the pen is while it hovers over the glass, so the
// mirror can show a laser-pointer dot that follows it.
//
// None of this looks at the framebuffer. The digitizer is already being read
// for activity, and hover reports were simply being thrown away; forwarding
// them costs a few hundred bytes a second and no captures at all.

// penSample is one complete digitizer report, in raw digitizer units.
type penSample struct {
	x, y     int32
	inRange  bool
	touching bool
}

// Pen states on the wire.
const (
	penGone     uint8 = 0
	penHovering uint8 = 1
	penTouching uint8 = 2
)

// penInterval caps how often the pointer is sent. The digitizer reports at
// a few hundred hertz; the Mac only draws at its display rate, and each send
// is a syscall on a CPU that has better things to do.
const penInterval = time.Second / 60

// The rM2 digitizer's ranges, used only if the device cannot be asked. Its
// axes run along the tablet's long and short sides respectively — landscape,
// against a portrait screen.
const (
	defaultPenXMax = 20967
	defaultPenYMax = 15725
)

type penTracker struct {
	mu     sync.Mutex
	sample penSample
	pulse  chan struct{}

	xMax, yMax int32
}

func newPenTracker() penTracker {
	return penTracker{
		pulse: make(chan struct{}, 1),
		xMax:  defaultPenXMax,
		yMax:  defaultPenYMax,
	}
}

// readRanges asks the digitizer for its real axis ranges, keeping the
// defaults for any axis it will not describe.
func (p *penTracker) readRanges(f *os.File) {
	if max, ok := absMax(f, absX); ok && max > 0 {
		p.xMax = max
	}
	if max, ok := absMax(f, absY); ok && max > 0 {
		p.yMax = max
	}
	vlogf("pen digitizer range %dx%d", p.xMax, p.yMax)
}

// publish records a complete report and wakes the sender. Reports that change
// nothing — the pen held still — are dropped here rather than sent.
func (p *penTracker) publish(s penSample) {
	p.mu.Lock()
	unchanged := p.sample == s
	p.sample = s
	p.mu.Unlock()
	if unchanged {
		return
	}
	select {
	case p.pulse <- struct{}{}:
	default: // the sender already has a wake-up pending; it reads the latest
	}
}

func (p *penTracker) latest() penSample {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.sample
}

// toScreen maps a digitizer report onto framebuffer pixels.
//
// The digitizer is mounted landscape under a portrait screen: its X runs up
// the screen's long side from the bottom, and its Y runs across the short side
// from left to right, so X has to be reversed.
func (p *penTracker) toScreen(s penSample, layout Layout) (x, y uint16) {
	sx := int64(s.y) * int64(layout.Width) / int64(p.yMax)
	sy := int64(p.xMax-s.x) * int64(layout.Height) / int64(p.xMax)
	return uint16(clamp(sx, 0, int64(layout.Width-1))), uint16(clamp(sy, 0, int64(layout.Height-1)))
}

func clamp(v, lo, hi int64) int64 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// penMessage builds the out-of-band frame carrying the pointer: a state byte
// and the position in framebuffer pixels. Like a rotation, it rides the frame
// header so the stream stays one ordered sequence.
func penMessage(state uint8, x, y uint16) []byte {
	out := make([]byte, 9+5)
	out[0] = flagPen
	binary.LittleEndian.PutUint32(out[1:5], 5)
	binary.LittleEndian.PutUint32(out[5:9], 5)
	out[9] = state
	binary.LittleEndian.PutUint16(out[10:12], x)
	binary.LittleEndian.PutUint16(out[12:14], y)
	return out
}

// streamPen forwards the pointer to one client until it goes away.
func streamPen(
	out *lockedWriter, pen *penTracker, layout Layout, ctl *controlState,
	stop, done <-chan struct{},
) {
	// The mapping above is for the portrait buffer of 3.24+ firmware. The old
	// landscape buffer would need its own, and nobody is left to test it on.
	if layout.Width > layout.Height {
		logf("pen pointer not supported with the %s framebuffer", layout.Format)
		return
	}

	var last []byte
	for {
		select {
		case <-pen.pulse:
		case <-stop:
			return
		case <-done:
			return
		}

		// Nobody is looking, so say nothing. Whatever the pen did meanwhile
		// is still pending in the pulse, and goes out on resume.
		if !ctl.waitWhilePaused(done) {
			return
		}

		s := pen.latest()
		state, x, y := penGone, uint16(0), uint16(0)
		if s.inRange {
			state = penHovering
			if s.touching {
				state = penTouching
			}
			x, y = pen.toScreen(s, layout)
		}
		message := penMessage(state, x, y)
		// The raw report can change while the pixel it maps to does not.
		if string(message) == string(last) {
			continue
		}
		if _, err := out.Write(message); err != nil {
			vlogf("pen write: %v", err)
			return
		}
		last = message

		select {
		case <-time.After(penInterval):
		case <-stop:
			return
		case <-done:
			return
		}
	}
}
