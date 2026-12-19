#+build linux:default amd64, linux:default arm64
package main

FALLBACK_FONT_DIRS :: [?]string {
	"/usr/share/fonts/noto/",
	"/usr/share/fonts/truetype/noto/",
	"/usr/share/fonts/google-noto/",
	"/usr/share/fonts/noto-cjk/",
	"/usr/share/fonts/opentype/noto/",
}

// One fallback font is opened per group, in priority order.
// Bundled Rubik covers Arabic and Hebrew with Geist-matching metrics;
// optional system Noto fonts extend coverage for Urdu/Pashto, Indic, Thai, symbols, and CJK.
FALLBACK_FONT_GROUPS :: [?][]string {
	{"fonts/NotoEmoji.ttf"},
	{#config(TEXT_FALLBACK_FONT_PATH, ""), "NotoSans-Regular.ttf"},
	{"fonts/Rubik-Medium.ttf"},
	{"NotoSansArabic-Regular.ttf", "NotoNaskhArabic-Regular.ttf"},
	{"NotoSansHebrew-Regular.ttf"},
	{"NotoSansDevanagari-Regular.ttf"},
	{"NotoSansThai-Regular.ttf"},
	{"NotoSansSymbols-Regular.ttf"},
	{"NotoSansSymbols2-Regular.ttf"},
	{"NotoSansMath-Regular.ttf", "fonts/NotoSansMath.ttf"},
	{"NotoSansCJK-Regular.ttc"},
}
