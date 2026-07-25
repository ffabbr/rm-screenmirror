package main

import (
	"fmt"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"time"
)

// Debug helpers for validating the framebuffer address and pixel layout. The
// pointer offset is an empirically determined constant, so when a firmware
// update moves it these are how you find the new one: a wrong offset still
// produces a recognizable image, just shifted, and the shift in rows times the
// stride gives you the correction.

// decodeFrame converts raw device bytes into a displayable image.
func decodeFrame(frame []byte, layout Layout) image.Image {
	w, h := layout.Width, layout.Height
	stride := w * layout.BytesPerPixel

	if layout.Format == FormatGray16 {
		img := image.NewGray(image.Rect(0, 0, w, h))
		for y := 0; y < h; y++ {
			row := frame[y*stride:]
			for x := 0; x < w; x++ {
				img.SetGray(x, y, color.Gray{Y: row[x*2+1]})
			}
		}
		return img
	}

	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		row := frame[y*stride:]
		dy := y
		if layout.Flipped {
			dy = h - 1 - y
		}
		for x := 0; x < w; x++ {
			img.SetRGBA(x, dy, color.RGBA{
				R: row[x*4+2], G: row[x*4+1], B: row[x*4], A: 255,
			})
		}
	}
	return img
}

func writePNG(path string, img image.Image) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return png.Encode(f, img)
}

// capturePNG grabs a single frame using the framebuffer's current layout.
func capturePNG(fb *Framebuffer, path string) error {
	frame := make([]byte, fb.Layout.SizeBytes())
	if err := fb.Read(frame); err != nil {
		return err
	}
	return writePNG(path, decodeFrame(frame, fb.Layout))
}

// runScan dumps one PNG per candidate layout/offset combination so you can
// eyeball which one produces a real screenshot.
func runScan(dir string) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}

	candidates := []struct {
		name   string
		layout Layout
	}{
		{"legacy-gray16-off0", layoutLegacy},
		{"new-bgra-off2629632", layoutNew},
		{"new-bgra-off0", withOffset(layoutNew, 0)},
		{"legacy-gray16-off2629632", withOffset(layoutLegacy, 2629632)},
	}

	var wrote int
	for _, c := range candidates {
		fb := &Framebuffer{Layout: c.layout}
		if err := fb.resolve(); err != nil {
			logf("%s: %v", c.name, err)
			continue
		}
		frame := make([]byte, c.layout.SizeBytes())
		err := fb.Read(frame)
		fb.Close()
		if err != nil {
			logf("%s: read failed: %v", c.name, err)
			continue
		}
		path := filepath.Join(dir, c.name+".png")
		if err := writePNG(path, decodeFrame(frame, c.layout)); err != nil {
			logf("%s: %v", c.name, err)
			continue
		}
		logf("wrote %s (addr 0x%x)", path, fb.Addr())
		wrote++
	}

	if wrote == 0 {
		return fmt.Errorf("no candidate layout could be read")
	}
	return nil
}

// runBench separates the cost of reading the framebuffer out of xochitl's
// address space from the cost of diffing and encoding it, so optimization
// effort goes where the time actually is.
func runBench(fb *Framebuffer, iterations int) error {
	frame := make([]byte, fb.Layout.SizeBytes())
	enc := NewEncoder(fb.Layout)

	// Warm up: first Encode emits every tile, which is not representative.
	if err := fb.Read(frame); err != nil {
		return err
	}
	enc.Encode(frame)

	var readTotal, encodeTotal time.Duration
	for i := 0; i < iterations; i++ {
		t0 := time.Now()
		if err := fb.Read(frame); err != nil {
			return err
		}
		t1 := time.Now()
		enc.Encode(frame)
		t2 := time.Now()
		readTotal += t1.Sub(t0)
		encodeTotal += t2.Sub(t1)
	}

	n := float64(iterations)
	readMS := float64(readTotal.Milliseconds()) / n
	encMS := float64(encodeTotal.Milliseconds()) / n
	mb := float64(fb.Layout.SizeBytes()) / 1e6
	logf("read:   %.1f ms/frame (%.0f MB/s for %.1f MB)", readMS, mb/(readMS/1000), mb)
	logf("encode: %.1f ms/frame (unchanged screen)", encMS)
	logf("total:  %.1f ms/frame -> %.1f fps ceiling", readMS+encMS, 1000/(readMS+encMS))
	return nil
}

func withOffset(l Layout, off int64) Layout {
	l.PointerOffset = off
	return l
}
