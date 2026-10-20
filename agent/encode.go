package main

import (
	"bytes"
	"encoding/binary"

	"github.com/pierrec/lz4/v4"
)

// TileSize is the edge length of a dirty-region tile, in pixels. Tiles at the
// right and bottom edges may be smaller when the screen doesn't divide evenly.
const TileSize = 64

// Tile payload kinds.
const (
	kindGray  uint8 = 0 // 1 byte per pixel
	kindColor uint8 = 1 // 3 bytes per pixel, BGR
)

// Frame header flag bits.
const (
	flagLZ4 uint8 = 1 << 0
	// The message is not pixels at all: a one-byte orientation code. Riding
	// the frame header rather than inventing a second channel keeps the
	// stream a single ordered sequence, so a rotation can never be applied
	// out of step with the frames around it.
	flagOrientation uint8 = 1 << 1
	// Not pixels either: where the pen is hovering. See penMessage.
	flagPen uint8 = 1 << 2
)

// orientationMessage builds the out-of-band frame announcing a rotation.
func orientationMessage(value uint8) []byte {
	out := make([]byte, 10)
	out[0] = flagOrientation
	binary.LittleEndian.PutUint32(out[1:5], 1)
	binary.LittleEndian.PutUint32(out[5:9], 1)
	out[9] = value
	return out
}

// Encoder turns successive raw framebuffer reads into a stream of changed
// tiles. E-ink usage typically dirties a few percent of the screen per frame,
// so this is what makes a 10 MB framebuffer streamable over USB.
type Encoder struct {
	layout Layout
	tilesX int
	tilesY int

	prev  []byte // previous frame, raw device bytes
	valid bool   // whether prev holds a real frame yet

	payload []byte // reusable uncompressed tile payload
	comp    []byte // reusable compressed output
	dirty   []bool // reusable per-tile changed flags
}

// NewEncoder builds an encoder for the given framebuffer layout.
func NewEncoder(layout Layout) *Encoder {
	tilesX := (layout.Width + TileSize - 1) / TileSize
	tilesY := (layout.Height + TileSize - 1) / TileSize
	return &Encoder{
		layout: layout,
		tilesX: tilesX,
		tilesY: tilesY,
		prev:   make([]byte, layout.SizeBytes()),
		dirty:  make([]bool, tilesX*tilesY),
	}
}

// TileCount is the total number of tiles covering the screen.
func (e *Encoder) TileCount() int { return e.tilesX * e.tilesY }

// Invalidate forces the next Encode to emit every tile. Used when a client
// connects and needs a complete picture to start from.
func (e *Encoder) Invalidate() { e.valid = false }

// tileBounds returns the pixel rectangle covered by a tile index.
func (e *Encoder) tileBounds(index int) (x0, y0, w, h int) {
	tx := index % e.tilesX
	ty := index / e.tilesX
	x0, y0 = tx*TileSize, ty*TileSize
	w, h = TileSize, TileSize
	if x0+w > e.layout.Width {
		w = e.layout.Width - x0
	}
	if y0+h > e.layout.Height {
		h = e.layout.Height - y0
	}
	return
}

// Encode compares frame against the previous one and returns a wire-ready
// frame body plus the number of tiles it contains. The returned slice is only
// valid until the next call to Encode.
func (e *Encoder) Encode(frame []byte) (body []byte, tiles int) {
	bpp := e.layout.BytesPerPixel
	stride := e.layout.Width * bpp

	e.payload = e.payload[:0]
	e.payload = append(e.payload, 0, 0) // tile count placeholder

	dirty := e.markDirty(frame, stride, bpp)
	for index := 0; index < e.TileCount(); index++ {
		if !dirty[index] {
			continue
		}
		x0, y0, w, h := e.tileBounds(index)
		e.appendTile(frame, index, x0, y0, w, h, stride, bpp)
		e.copyTileToPrev(frame, x0, y0, w, h, stride, bpp)
		tiles++
	}
	e.valid = true

	binary.LittleEndian.PutUint16(e.payload[0:2], uint16(tiles))
	return e.compress(e.payload), tiles
}

// markDirty returns a per-tile flag saying whether that tile changed.
//
// The scan is row-first rather than tile-first: a full screen row is
// contiguous memory, so an unchanged row costs exactly one wide bytes.Equal,
// and only rows that actually differ get broken down into tiles.
//
// This loop is memory-bandwidth bound on the rM2 — it streams the new frame
// and the previous one, 21 MB, at about 525 MB/s. Measured alternatives that
// touch less memory still lose: per-tile FNV hashing halves the bytes read but
// runs at less than half the speed, because bytes.Equal is hand-written
// assembly and a Go multiply chain is not. Exact comparison it is.
func (e *Encoder) markDirty(frame []byte, stride, bpp int) []bool {
	n := e.TileCount()
	dirty := e.dirty[:n]

	if !e.valid {
		for i := range dirty {
			dirty[i] = true
		}
		return dirty
	}
	for i := range dirty {
		dirty[i] = false
	}

	for y := 0; y < e.layout.Height; y++ {
		off := y * stride
		if bytes.Equal(frame[off:off+stride], e.prev[off:off+stride]) {
			continue
		}
		base := (y / TileSize) * e.tilesX
		for tx := 0; tx < e.tilesX; tx++ {
			if dirty[base+tx] {
				continue
			}
			x0 := tx * TileSize
			w := TileSize
			if x0+w > e.layout.Width {
				w = e.layout.Width - x0
			}
			lo := off + x0*bpp
			hi := lo + w*bpp
			if !bytes.Equal(frame[lo:hi], e.prev[lo:hi]) {
				dirty[base+tx] = true
			}
		}
	}
	return dirty
}

// copyTileToPrev updates only the tiles we actually sent, which avoids a full
// 10 MB memcpy on every single frame.
func (e *Encoder) copyTileToPrev(frame []byte, x0, y0, w, h, stride, bpp int) {
	rowLen := w * bpp
	for y := y0; y < y0+h; y++ {
		off := y*stride + x0*bpp
		copy(e.prev[off:off+rowLen], frame[off:off+rowLen])
	}
}

// appendTileHeader writes the per-tile { index u16, kind u8 } prefix.
func (e *Encoder) appendTileHeader(index int, kind uint8) {
	var hdr [3]byte
	binary.LittleEndian.PutUint16(hdr[0:2], uint16(index))
	hdr[2] = kind
	e.payload = append(e.payload, hdr[:]...)
}

// appendTile writes one tile's header and pixels to the payload, collapsing to
// a single byte per pixel whenever the tile carries no color — which is every
// tile of handwriting, and most tiles of anything else.
func (e *Encoder) appendTile(frame []byte, index, x0, y0, w, h, stride, bpp int) {
	if e.layout.Format == FormatGray16 {
		e.appendTileHeader(index, kindGray)
		// gray16le: the high byte carries the visible precision.
		for y := y0; y < y0+h; y++ {
			row := frame[y*stride+x0*bpp:]
			for x := 0; x < w; x++ {
				e.payload = append(e.payload, row[x*2+1])
			}
		}
		return
	}

	// BGRA. Decide gray vs color in one pass over the tile.
	color := false
	for y := y0; y < y0+h && !color; y++ {
		row := frame[y*stride+x0*bpp:]
		for x := 0; x < w; x++ {
			b, g, r := row[x*4], row[x*4+1], row[x*4+2]
			if b != g || g != r {
				color = true
				break
			}
		}
	}

	kind := kindGray
	if color {
		kind = kindColor
	}
	e.appendTileHeader(index, kind)

	for y := y0; y < y0+h; y++ {
		row := frame[y*stride+x0*bpp:]
		if color {
			for x := 0; x < w; x++ {
				e.payload = append(e.payload, row[x*4], row[x*4+1], row[x*4+2])
			}
		} else {
			for x := 0; x < w; x++ {
				e.payload = append(e.payload, row[x*4])
			}
		}
	}
}

// compress wraps the payload in a frame header, LZ4-compressing it when that
// actually helps. The block format is the standard one, which Apple's
// Compression framework decodes natively as COMPRESSION_LZ4_RAW.
func (e *Encoder) compress(payload []byte) []byte {
	bound := lz4.CompressBlockBound(len(payload))
	if cap(e.comp) < bound+9 {
		e.comp = make([]byte, bound+9)
	}
	out := e.comp[:cap(e.comp)]

	n, err := (&lz4.Compressor{}).CompressBlock(payload, out[9:])
	flags := flagLZ4
	if err != nil || n == 0 || n >= len(payload) {
		// Incompressible (or too small to bother): store it verbatim.
		flags = 0
		n = copy(out[9:], payload)
	}

	out[0] = flags
	binary.LittleEndian.PutUint32(out[1:5], uint32(n))
	binary.LittleEndian.PutUint32(out[5:9], uint32(len(payload)))
	return out[:9+n]
}
