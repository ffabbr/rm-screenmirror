//go:build !linux

package main

import "os"

// absMax only exists on Linux; elsewhere (tests on the Mac) the defaults stand.
func absMax(f *os.File, axis uint16) (int32, bool) { return 0, false }
