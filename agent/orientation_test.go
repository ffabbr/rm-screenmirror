package main

import "testing"

func TestParseOrientation(t *testing.T) {
	// The first case is a real line, copied verbatim off a 3.27 tablet.
	cases := []struct {
		line string
		want uint8
		ok   bool
	}{
		{
			"15:08:05.899 \x1b[01;32mrm.orientationmodule     Setting new orientation " +
				"InvertedLandscape\x1b[0;37m (setOrientation /home/runner/work/xochitl/xochitl/" +
				"src/xofm/libs/orientation/src/orientationwrapper.cpp:107)\x1b[0m",
			orientationInvertedLandscape, true,
		},
		{
			"20:52:16.511 rm.orientationmodule     Setting new orientation InvertedLandscape " +
				"(setOrientation /home/runner/work/xochitl/xochitl/src/xofm/libs/orientation/src/orientationwrapper.cpp:107)",
			orientationInvertedLandscape, true,
		},
		{
			"14:55:35.930 rm.orientationmodule     Setting new orientation Portrait (setOrientation x.cpp:107)",
			orientationPortrait, true,
		},
		{"Setting new orientation Landscape (setOrientation x.cpp:107)", orientationLandscape, true},
		{"Setting new orientation InvertedPortrait (x)", orientationInvertedPortrait, true},
		// Trailing name with no following text still has to parse.
		{"Setting new orientation Landscape", orientationLandscape, true},
		{"rm.orientationmodule Something else entirely", 0, false},
		{"Setting new orientation Sideways (x)", 0, false},
		{"", 0, false},
	}

	for _, c := range cases {
		got, ok := parseOrientation(c.line)
		if ok != c.ok || (ok && got != c.want) {
			t.Errorf("parseOrientation(%q) = (%d, %v), want (%d, %v)",
				c.line, got, ok, c.want, c.ok)
		}
	}
}
