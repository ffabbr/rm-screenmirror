//go:build !linux

package main

import (
	"net"
	"os"
	"time"
)

// The agent only ever runs on Linux. These let its tests build on the Mac.

func absMax(f *os.File, axis uint16) (int32, bool) { return 0, false }

func setUnackedTimeout(conn *net.TCPConn, timeout time.Duration) error { return nil }
