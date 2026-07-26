package main

import (
	"bufio"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// Which way the tablet's UI is currently drawn. These are the four Qt screen
// orientations, and the values go on the wire as-is.
const (
	orientationPortrait          uint8 = 0
	orientationLandscape         uint8 = 1
	orientationInvertedPortrait  uint8 = 2
	orientationInvertedLandscape uint8 = 3
)

// The line xochitl logs whenever it rotates, e.g.
//
//	rm.orientationmodule  Setting new orientation InvertedLandscape (setOrientation ...)
//
// Reading xochitl's own state machine beats every alternative: the framebuffer
// is always portrait-shaped no matter how the UI is drawn, so the pixels don't
// say; and a document's stored `orientation` is the document's property, not
// what is on screen right now — it says nothing about the home screen, and
// nothing about PDFs whose pages are landscape by shape rather than by setting.
const orientationLogMarker = "Setting new orientation "

func parseOrientation(line string) (uint8, bool) {
	index := strings.Index(line, orientationLogMarker)
	if index < 0 {
		return 0, false
	}
	rest := line[index+len(orientationLogMarker):]
	// xochitl colours its own log messages, so what follows the name is an
	// ANSI escape rather than the space you would expect:
	//
	//	...Setting new orientation InvertedLandscape\x1b[0;37m (setOrientation ...)
	//
	// Taking the leading run of letters sidesteps that without having to
	// strip escapes, and copes with either form.
	end := 0
	for end < len(rest) {
		c := rest[end]
		if (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') {
			break
		}
		end++
	}
	switch rest[:end] {
	case "Portrait":
		return orientationPortrait, true
	case "Landscape":
		return orientationLandscape, true
	case "InvertedPortrait":
		return orientationInvertedPortrait, true
	case "InvertedLandscape":
		return orientationInvertedLandscape, true
	}
	return 0, false
}

// orientationWatcher tracks how the tablet's UI is rotated and tells the
// connected client whenever that changes.
//
// Only one client is ever attached at a time — the agent serves one connection
// before accepting the next — so a single callback is enough.
type orientationWatcher struct {
	mu      sync.Mutex
	current uint8
	known   bool
	notify  func(uint8)
}

// Attach registers a client and immediately hands it the orientation we
// already know, so a mirror that connects mid-session starts out right.
func (o *orientationWatcher) Attach(notify func(uint8)) {
	o.mu.Lock()
	o.notify = notify
	current, known := o.current, o.known
	o.mu.Unlock()

	if known {
		notify(current)
	}
}

func (o *orientationWatcher) Detach() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.notify = nil
}

func (o *orientationWatcher) set(value uint8) {
	o.mu.Lock()
	unchanged := o.known && o.current == value
	o.current = value
	o.known = true
	notify := o.notify
	o.mu.Unlock()

	if unchanged {
		return
	}
	vlogf("orientation now %d", value)
	if notify != nil {
		notify(value)
	}
}

// WatchOrientation starts following xochitl's orientation log. It never fails
// hard: if the journal cannot be read, the mirror simply never auto-rotates.
func WatchOrientation(done <-chan struct{}) *orientationWatcher {
	o := &orientationWatcher{}

	if value, ok := lastLoggedOrientation(); ok {
		o.set(value)
	} else {
		// Nothing in the journal to go on — the last rotation may have aged
		// out. Portrait is both the tablet's default and the overwhelmingly
		// common case, and the first real rotation corrects us anyway.
		logf("no orientation in the journal yet; assuming portrait")
		o.set(orientationPortrait)
	}

	go func() {
		for {
			select {
			case <-done:
				return
			default:
			}
			if err := followOrientation(o, done); err != nil {
				vlogf("orientation follow ended: %v", err)
			}
			// journald restarting shouldn't cost us auto-rotation for the rest
			// of the session, but nor should a permanently broken journalctl
			// spin us.
			select {
			case <-done:
				return
			case <-time.After(2 * time.Second):
			}
		}
	}()

	return o
}

// lastLoggedOrientation reads the journal backwards for the most recent
// rotation. `-r` puts the newest line first, so the first match wins and we
// stop reading.
func lastLoggedOrientation() (uint8, bool) {
	cmd := exec.Command("journalctl", "-u", "xochitl", "-o", "cat",
		"--no-pager", "-r", "-n", "5000")
	out, err := cmd.Output()
	if err != nil {
		vlogf("journalctl history: %v", err)
		return 0, false
	}
	for _, line := range strings.Split(string(out), "\n") {
		if value, ok := parseOrientation(line); ok {
			return value, true
		}
	}
	return 0, false
}

// followOrientation streams new journal lines until the connection or the
// agent goes away.
func followOrientation(o *orientationWatcher, done <-chan struct{}) error {
	// `-n 0` because the history scan already established where we stand.
	cmd := exec.Command("journalctl", "-u", "xochitl", "-o", "cat",
		"--no-pager", "-f", "-n", "0")
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}

	// journalctl -f never exits on its own, so shutting down has to kill it.
	stopped := make(chan struct{})
	defer close(stopped)
	go func() {
		select {
		case <-done:
			_ = cmd.Process.Kill()
		case <-stopped:
		}
	}()

	scanner := bufio.NewScanner(pipe)
	for scanner.Scan() {
		if value, ok := parseOrientation(scanner.Text()); ok {
			o.set(value)
		}
	}
	return cmd.Wait()
}
