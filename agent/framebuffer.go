package main

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// The reMarkable 2's /dev/fb0 is a stub: the real pixels live inside the
// xochitl process's address space. We find that process, locate the mapping
// that follows its /dev/fb0 mapping, and pread frames straight out of
// /proc/<pid>/mem.

// PixelFormat describes how the framebuffer bytes are laid out. Which one is
// in use depends on the firmware version.
type PixelFormat uint8

const (
	// FormatGray16 is the pre-3.24 layout: 16-bit little-endian grayscale
	// stored landscape. Only the high byte carries meaningful precision.
	FormatGray16 PixelFormat = 0
	// FormatBGRA is the 3.24+ layout: 32-bit BGRA stored portrait and
	// vertically flipped. Carries real color for PDFs.
	FormatBGRA PixelFormat = 1
)

func (f PixelFormat) String() string {
	if f == FormatBGRA {
		return "BGRA32"
	}
	return "gray16le"
}

// Layout is the full geometry of the framebuffer for a given firmware.
type Layout struct {
	Format        PixelFormat
	Width         int
	Height        int
	BytesPerPixel int
	// PointerOffset is added to the discovered map address. It is an
	// empirically determined constant, not something we can derive.
	PointerOffset int64
	// Flipped reports whether row 0 of the buffer is the bottom of the screen.
	Flipped bool
}

// SizeBytes is the length of one full frame.
func (l Layout) SizeBytes() int { return l.Width * l.Height * l.BytesPerPixel }

var (
	layoutLegacy = Layout{
		Format:        FormatGray16,
		Width:         1872,
		Height:        1404,
		BytesPerPixel: 2,
		PointerOffset: 0,
		Flipped:       false,
	}
	layoutNew = Layout{
		Format:        FormatBGRA,
		Width:         1404,
		Height:        1872,
		BytesPerPixel: 4,
		PointerOffset: 2629632,
		// Verified against firmware 3.27.3: row 0 really is the top of the
		// screen. goMarkableStream flips here only because GL textures have a
		// bottom-left origin, which is a property of its renderer, not of the
		// buffer.
		Flipped: false,
	}
)

// Framebuffer is an open handle on the live screen contents.
type Framebuffer struct {
	Layout Layout

	pid  string
	mem  *os.File
	addr int64
}

// OpenFramebuffer locates xochitl and maps its framebuffer for reading.
func OpenFramebuffer(offsetOverride int64, haveOverride bool) (*Framebuffer, error) {
	layout, err := detectLayout()
	if err != nil {
		return nil, err
	}
	if haveOverride {
		layout.PointerOffset = offsetOverride
	}

	fb := &Framebuffer{Layout: layout}
	if err := fb.resolve(); err != nil {
		return nil, err
	}
	return fb, nil
}

// resolve (re)finds the process and address. xochitl restarts on some UI
// actions, which invalidates both, so this is called again on read failure.
func (fb *Framebuffer) resolve() error {
	pid, err := findXochitlPID()
	if err != nil {
		return err
	}
	addr, err := findFramebufferAddr(pid, fb.Layout.PointerOffset)
	if err != nil {
		return err
	}
	mem, err := os.OpenFile("/proc/"+pid+"/mem", os.O_RDONLY, 0)
	if err != nil {
		return fmt.Errorf("open /proc/%s/mem: %w", pid, err)
	}
	if fb.mem != nil {
		fb.mem.Close()
	}
	fb.pid, fb.mem, fb.addr = pid, mem, addr
	return nil
}

// Read fills buf with one complete frame. buf must be Layout.SizeBytes() long.
func (fb *Framebuffer) Read(buf []byte) error {
	_, err := fb.mem.ReadAt(buf, fb.addr)
	if err == nil {
		return nil
	}
	// xochitl probably restarted underneath us. Re-resolve once and retry.
	if rerr := fb.resolve(); rerr != nil {
		return fmt.Errorf("read failed (%v) and re-resolve failed: %w", err, rerr)
	}
	_, err = fb.mem.ReadAt(buf, fb.addr)
	return err
}

// Addr reports the resolved framebuffer address, for logging and -scan.
func (fb *Framebuffer) Addr() int64 { return fb.addr }

// PID reports the resolved xochitl PID, for logging.
func (fb *Framebuffer) PID() string { return fb.pid }

// Close releases the memory handle.
func (fb *Framebuffer) Close() error {
	if fb.mem == nil {
		return nil
	}
	return fb.mem.Close()
}

// findXochitlPID scans /proc for the process whose exe is /usr/bin/xochitl.
func findXochitlPID() (string, error) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return "", fmt.Errorf("read /proc: %w", err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		pid := e.Name()
		if _, err := strconv.Atoi(pid); err != nil {
			continue
		}
		target, err := os.Readlink(filepath.Join("/proc", pid, "exe"))
		if err != nil {
			continue
		}
		if target == "/usr/bin/xochitl" {
			return pid, nil
		}
	}
	return "", fmt.Errorf("xochitl process not found - is the reMarkable UI running?")
}

// findFramebufferAddr reads /proc/<pid>/maps and returns the start of the
// mapping immediately *after* the /dev/fb0 mapping, plus the firmware offset
// and a fixed 8-byte header skip.
func findFramebufferAddr(pid string, pointerOffset int64) (int64, error) {
	f, err := os.Open("/proc/" + pid + "/maps")
	if err != nil {
		return 0, fmt.Errorf("open maps: %w", err)
	}
	defer f.Close()

	// Scan word-by-word: once we see the /dev/fb0 pathname, the very next
	// word is the address range of the following mapping.
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	sc.Split(bufio.ScanWords)

	seenFB := false
	for sc.Scan() {
		word := sc.Text()
		if seenFB {
			start := strings.SplitN(word, "-", 2)[0]
			addr, err := strconv.ParseInt(start, 16, 64)
			if err != nil {
				return 0, fmt.Errorf("parse address %q: %w", start, err)
			}
			return addr + pointerOffset + 8, nil
		}
		if word == "/dev/fb0" {
			seenFB = true
		}
	}
	if err := sc.Err(); err != nil {
		return 0, fmt.Errorf("scan maps: %w", err)
	}
	if seenFB {
		return 0, fmt.Errorf("/dev/fb0 is the last mapping; no following region to anchor on")
	}
	return 0, fmt.Errorf("no /dev/fb0 mapping in xochitl (pid %s)", pid)
}

// detectLayout picks the framebuffer layout from the firmware version in
// /etc/os-release. Anything >= 3.24 uses the color BGRA buffer.
func detectLayout() (Layout, error) {
	major, minor, err := readFirmwareVersion("/etc/os-release")
	if err != nil {
		// Not fatal: the legacy layout is the safer guess, and -offset can
		// override if we guessed wrong.
		logf("could not read firmware version (%v); assuming pre-3.24 layout", err)
		return layoutLegacy, nil
	}
	logf("firmware %d.%d", major, minor)
	if major > 3 || (major == 3 && minor >= 24) {
		return layoutNew, nil
	}
	return layoutLegacy, nil
}

func readFirmwareVersion(path string) (major, minor int, err error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0, err
	}
	defer f.Close()

	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		value, ok := strings.CutPrefix(line, "IMG_VERSION=")
		if !ok {
			continue
		}
		parts := strings.Split(strings.Trim(value, `"`), ".")
		if len(parts) < 2 {
			return 0, 0, fmt.Errorf("malformed IMG_VERSION %q", value)
		}
		if major, err = strconv.Atoi(parts[0]); err != nil {
			return 0, 0, err
		}
		if minor, err = strconv.Atoi(parts[1]); err != nil {
			return 0, 0, err
		}
		return major, minor, nil
	}
	if err := sc.Err(); err != nil {
		return 0, 0, err
	}
	return 0, 0, fmt.Errorf("no IMG_VERSION line")
}
