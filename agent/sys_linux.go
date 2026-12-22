package main

import (
	"net"
	"os"
	"syscall"
	"time"
	"unsafe"
)

// absMax reads an axis's maximum with EVIOCGABS. struct input_absinfo is six
// int32s — value, minimum, maximum, fuzz, flat, resolution — and the request
// number encodes that size, _IOR('E', 0x40 + axis, struct input_absinfo).
func absMax(f *os.File, axis uint16) (int32, bool) {
	var info [6]int32
	const iocRead = 2
	request := uintptr(iocRead<<30 | uintptr(unsafe.Sizeof(info))<<16 | 'E'<<8 | (0x40 + uintptr(axis)))
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), request, uintptr(unsafe.Pointer(&info)))
	if errno != 0 {
		return 0, false
	}
	return info[2], true
}

// setUnackedTimeout makes the kernel fail a connection whose data has gone
// unacknowledged for this long, instead of retransmitting for a quarter of an
// hour first.
func setUnackedTimeout(conn *net.TCPConn, timeout time.Duration) error {
	const tcpUserTimeout = 18 // TCP_USER_TIMEOUT, which syscall does not name
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var sockErr error
	err = raw.Control(func(fd uintptr) {
		sockErr = syscall.SetsockoptInt(
			int(fd), syscall.IPPROTO_TCP, tcpUserTimeout, int(timeout.Milliseconds()))
	})
	if err != nil {
		return err
	}
	return sockErr
}
