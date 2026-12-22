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

// Encoder turns successive raw framebuffer reads into a stream of changed
// tiles. E-ink usage typically dirties a few percent of the screen per frame,
// so this is what makes a 10 MB framebuffer streamable over USB.
type Encoder struct {
	layout Layout
	tilesX int
	tilesY int

	prev  []byte // previous frame, raw device bytes
	valid bool   // whether prev holds a real frame yet

	// Reused from one frame to the next: the uncompressed tile payload, the
	// compressed output, the per-tile changed flags, and the compressor, whose
	// hash table is 128 KB to allocate and clear.
	payload    []byte
	comp       []byte
	dirty      []bool
	compressor lz4.Compressor
}

// NewEncoder builds an encoder for the given framebuffer layout. Its first
// frame carries every tile, so a new client needs a new encoder.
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

// tile is the pixel rectangle covered by one tile.
type tile struct {
	x, y, w, h int
}

func (e *Encoder) tileAt(index int) tile {
	x := index % e.tilesX * TileSize
	y := index / e.tilesX * TileSize
	return tile{x, y, min(TileSize, e.layout.Width-x), min(TileSize, e.layout.Height-y)}
}

// Encode compares frame against the previous one and returns a wire-ready
// message plus the number of tiles it contains, or nothing at all if the two
// are the same. The returned slice is only valid until the next call.
func (e *Encoder) Encode(frame []byte) (body []byte, tiles int) {
	e.payload = append(e.payload[:0], 0, 0) // tile count placeholder

	for index, changed := range e.markDirty(frame) {
		if !changed {
			continue
		}
		t := e.tileAt(index)
		e.appendTile(frame, index, t)
		e.copyTileToPrev(frame, t)
		tiles++
	}
	e.valid = true

	if tiles == 0 {
		return nil, 0
	}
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
func (e *Encoder) markDirty(frame []byte) []bool {
	dirty := e.dirty
	for i := range dirty {
		dirty[i] = !e.valid
	}
	if !e.valid {
		return dirty
	}

	stride, bpp := e.layout.Stride(), e.layout.BytesPerPixel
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
			lo := off + tx*TileSize*bpp
			hi := min(lo+TileSize*bpp, off+stride)
			if !bytes.Equal(frame[lo:hi], e.prev[lo:hi]) {
				dirty[base+tx] = true
			}
		}
	}
	return dirty
}

// copyTileToPrev updates only the tiles we actually sent, which avoids a full
// 10 MB memcpy on every single frame.
func (e *Encoder) copyTileToPrev(frame []byte, t tile) {
	stride, bpp := e.layout.Stride(), e.layout.BytesPerPixel
	rowLen := t.w * bpp
	for y := t.y; y < t.y+t.h; y++ {
		off := y*stride + t.x*bpp
		copy(e.prev[off:off+rowLen], frame[off:off+rowLen])
	}
}

// appendTileHeader writes the per-tile { index u16, kind u8 } prefix.
func (e *Encoder) appendTileHeader(index int, kind uint8) {
	e.payload = append(e.payload, byte(index), byte(index>>8), kind)
}

// appendTile writes one tile's header and pixels to the payload, collapsing to
// a single byte per pixel whenever the tile carries no color — which is every
// tile of handwriting, and most tiles of anything else.
func (e *Encoder) appendTile(frame []byte, index int, t tile) {
	stride, bpp := e.layout.Stride(), e.layout.BytesPerPixel

	if e.layout.Format == FormatGray16 {
		e.appendTileHeader(index, kindGray)
		// gray16le: the high byte carries the visible precision.
		for y := t.y; y < t.y+t.h; y++ {
			row := frame[y*stride+t.x*bpp:]
			for x := 0; x < t.w; x++ {
				e.payload = append(e.payload, row[x*2+1])
			}
		}
		return
	}

	// BGRA. Decide gray vs color in one pass over the tile.
	color := false
	for y := t.y; y < t.y+t.h && !color; y++ {
		row := frame[y*stride+t.x*bpp:]
		for x := 0; x < t.w; x++ {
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

	for y := t.y; y < t.y+t.h; y++ {
		row := frame[y*stride+t.x*bpp:]
		if color {
			for x := 0; x < t.w; x++ {
				e.payload = append(e.payload, row[x*4], row[x*4+1], row[x*4+2])
			}
		} else {
			for x := 0; x < t.w; x++ {
				e.payload = append(e.payload, row[x*4])
			}
		}
	}
}

// compress wraps the payload in a frame header, LZ4-compressing it when that
// actually helps. The block format is the standard one, which Apple's
// Compression framework decodes natively as COMPRESSION_LZ4_RAW.
func (e *Encoder) compress(payload []byte) []byte {
	size := frameHeaderSize + lz4.CompressBlockBound(len(payload))
	if len(e.comp) < size {
		e.comp = make([]byte, size)
	}
	out := e.comp

	n, err := e.compressor.CompressBlock(payload, out[frameHeaderSize:])
	flags := flagLZ4
	if err != nil || n == 0 || n >= len(payload) {
		// Incompressible (or too small to bother): store it verbatim.
		flags = 0
		n = copy(out[frameHeaderSize:], payload)
	}

	putFrameHeader(out, flags, n, len(payload))
	return out[:frameHeaderSize+n]
}
