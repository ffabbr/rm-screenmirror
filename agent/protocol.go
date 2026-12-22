package main

import (
	"encoding/binary"
	"io"
)

// The wire format, whose other half is StreamClient.swift and
// FrameDecoder.swift. The stream opens with one hello and is then a sequence
// of messages, each a frameHeaderSize header followed by its body.

// protocolVersion is bumped whenever the wire format changes incompatibly.
const protocolVersion = 2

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

// frameHeaderSize covers the flags, then the body's length as sent and its
// length once decompressed, both uint32.
const frameHeaderSize = 9

func putFrameHeader(dst []byte, flags uint8, sent, raw int) {
	dst[0] = flags
	binary.LittleEndian.PutUint32(dst[1:5], uint32(sent))
	binary.LittleEndian.PutUint32(dst[5:9], uint32(raw))
}

// message builds an uncompressed message.
func message(flags uint8, body ...byte) []byte {
	out := make([]byte, frameHeaderSize, frameHeaderSize+len(body))
	putFrameHeader(out, flags, len(body), len(body))
	return append(out, body...)
}

// emptyFrame is a frame with a tile count of zero: eleven bytes that say
// nothing except "still here".
var emptyFrame = message(0, 0, 0)

// orientationMessage announces a rotation.
func orientationMessage(value uint8) []byte {
	return message(flagOrientation, value)
}

// penMessage carries the pointer: a state byte and the position in framebuffer
// pixels.
func penMessage(state uint8, x, y uint16) []byte {
	return message(flagPen, state, byte(x), byte(x>>8), byte(y), byte(y>>8))
}

// writeHello sends the one-time stream header describing the geometry. The
// last four bytes are spare, and zero.
func writeHello(w io.Writer, layout Layout) error {
	var hdr [20]byte
	copy(hdr[0:4], "RMFB")
	hdr[4] = protocolVersion
	hdr[5] = byte(layout.Format)
	binary.LittleEndian.PutUint32(hdr[6:10], uint32(layout.Width))
	binary.LittleEndian.PutUint32(hdr[10:14], uint32(layout.Height))
	binary.LittleEndian.PutUint16(hdr[14:16], TileSize)
	_, err := w.Write(hdr[:])
	return err
}
