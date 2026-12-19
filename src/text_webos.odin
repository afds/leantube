#+build linux:default arm32
package main

FALLBACK_FONT_DIRS :: [?]string{"/usr/share/fonts/"}

// Keep emoji priority; use the installed text fonts only for missing glyphs.
// LG Display Regular covers broad scripts. LGIndia supplies U+2024 instead.
// Bundled Rubik guarantees Arabic and Hebrew even if system fonts omit them.
FALLBACK_FONT_GROUPS :: [?][]string {
	{"fonts/NotoEmoji.ttf"},
	{"LG_Display-Regular.ttf"},
	{"LG_Display_IN.ttf"},
	{"fonts/Rubik-Medium.ttf"},
	{"fonts/NotoSansMath.ttf"},
}
