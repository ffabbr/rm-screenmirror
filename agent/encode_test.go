package main

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/pierrec/lz4/v4"
)

// screen is what a client would have on its display: one BGR triple per pixel,
// built up from nothing but the encoder's messages.
type screen struct {
	layout Layout
	bgr    []byte
}

func newScreen(layout Layout) *screen {
	return &screen{layout, make([]byte, layout.Width*layout.Height*3)}
}

// apply decodes one message the way FrameDecoder.swift does, returning the kind
// of every tile it carried.
func (s *screen) apply(t *testing.T, msg []byte) (kinds []uint8) {
	t.Helper()
	sent := binary.LittleEndian.Uint32(msg[1:5])
	raw := binary.LittleEndian.Uint32(msg[5:9])
	body := msg[frameHeaderSize:]
	if int(sent) != len(body) {
		t.Fatalf("header says %d bytes, message has %d", sent, len(body))
	}
	if msg[0]&flagLZ4 != 0 {
		out := make([]byte, raw)
		n, err := lz4.UncompressBlock(body, out)
		if err != nil || n != int(raw) {
			t.Fatalf("decompressed %d of %d bytes: %v", n, raw, err)
		}
		body = out
	}

	tilesX := (s.layout.Width + TileSize - 1) / TileSize
	count := int(binary.LittleEndian.Uint16(body))
	body = body[2:]
	for range count {
		index, kind := int(binary.LittleEndian.Uint16(body)), body[2]
		body = body[3:]
		kinds = append(kinds, kind)
		x0, y0 := index%tilesX*TileSize, index/tilesX*TileSize
		for y := y0; y < min(y0+TileSize, s.layout.Height); y++ {
			for x := x0; x < min(x0+TileSize, s.layout.Width); x++ {
				out := s.bgr[(y*s.layout.Width+x)*3:]
				if kind == kindColor {
					copy(out[:3], body)
					body = body[3:]
				} else {
					out[0], out[1], out[2] = body[0], body[0], body[0]
					body = body[1:]
				}
			}
		}
	}
	if len(body) != 0 {
		t.Fatalf("%d bytes left over after the last tile", len(body))
	}
	return kinds
}

// expect checks the screen against a raw framebuffer.
func (s *screen) expect(t *testing.T, frame []byte) {
	t.Helper()
	for i := range s.layout.Width * s.layout.Height {
		var want []byte
		if s.layout.Format == FormatGray16 {
			v := frame[i*2+1]
			want = []byte{v, v, v}
		} else {
			want = frame[i*4 : i*4+3]
		}
		if got := s.bgr[i*3 : i*3+3]; !bytes.Equal(got, want) {
			t.Fatalf("pixel %d,%d = %v, want %v", i%s.layout.Width, i/s.layout.Width, got, want)
		}
	}
}

func setPixel(frame []byte, layout Layout, x, y int, b, g, r byte) {
	copy(frame[y*layout.Stride()+x*layout.BytesPerPixel:], []byte{b, g, r, 255})
}

func TestEncodedFramesRebuildTheScreen(t *testing.T) {
	layout := layoutNew
	enc, client := NewEncoder(layout), newScreen(layout)
	frame := bytes.Repeat([]byte{0xFF}, layout.SizeBytes())

	msg, tiles := enc.Encode(frame)
	if tiles != enc.TileCount() {
		t.Fatalf("first frame carried %d tiles, want all %d", tiles, enc.TileCount())
	}
	client.apply(t, msg)
	client.expect(t, frame)

	if msg, tiles := enc.Encode(frame); msg != nil || tiles != 0 {
		t.Errorf("unchanged screen produced %d tiles and %d bytes", tiles, len(msg))
	}

	// Ink in the first tile, a highlight in the narrow last one: 1404 and 1872
	// are not multiples of 64, so that corner tile is cut on both sides.
	setPixel(frame, layout, 3, 5, 0, 0, 0)
	setPixel(frame, layout, layout.Width-1, layout.Height-1, 0, 220, 255)
	msg, _ = enc.Encode(frame)
	if kinds := client.apply(t, msg); !bytes.Equal(kinds, []uint8{kindGray, kindColor}) {
		t.Errorf("tile kinds = %v, want one gray and one color", kinds)
	}
	client.expect(t, frame)
}

func TestEncodeIncompressibleTile(t *testing.T) {
	layout := layoutNew
	enc, client := NewEncoder(layout), newScreen(layout)
	frame := make([]byte, layout.SizeBytes())
	msg, _ := enc.Encode(frame)
	client.apply(t, msg)

	noise := uint32(1)
	for y := range TileSize {
		for x := range TileSize {
			noise = noise*1664525 + 1013904223
			setPixel(frame, layout, x, y, byte(noise>>24), byte(noise>>16), byte(noise>>8))
		}
	}
	msg, _ = enc.Encode(frame)
	if msg[0]&flagLZ4 != 0 {
		t.Error("noise was sent compressed")
	}
	client.apply(t, msg)
	client.expect(t, frame)
}

func TestEncodeLegacyLayout(t *testing.T) {
	layout := layoutLegacy
	enc, client := NewEncoder(layout), newScreen(layout)
	frame := make([]byte, layout.SizeBytes())
	for i := range frame {
		frame[i] = byte(i / 3000)
	}
	msg, _ := enc.Encode(frame)
	client.apply(t, msg)
	client.expect(t, frame)
}
