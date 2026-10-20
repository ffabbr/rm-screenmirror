package main

import (
	"os"
	"syscall"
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
