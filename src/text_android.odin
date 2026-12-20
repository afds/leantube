#+build linux:android
package main

FALLBACK_FONT_DIRS :: [?]string{"/system/fonts/"}

// Android ships Noto and Roboto system fonts under /system/fonts.
// Bundled Rubik covers Arabic, Hebrew, and Cyrillic with Geist-matching metrics;
// system Noto fonts cover extended Arabic/Urdu, Indic, Thai, CJK, and symbols.
FALLBACK_FONT_GROUPS :: [?][]string {
	{"fonts/NotoEmoji.ttf"},
	{"fonts/Rubik-Medium.ttf"},
	{"NotoSansArabic-Regular.ttf", "NotoNaskhArabic-Regular.ttf"},
	{"NotoSansHebrew-Regular.ttf"},
	{"NotoSansDevanagari-Regular.ttf"},
	{"NotoSansThai-Regular.ttf"},
	{"NotoSansBengali-Regular.ttf"},
	{"NotoSansTamil-Regular.ttf"},
	{"NotoSansTelugu-Regular.ttf"},
	{"NotoSansCJK-Regular.ttc"},
	{"NotoSansSymbols-Regular-Subsetted.ttf", "NotoSansSymbols-Regular.ttf"},
	{"NotoSansSymbols-Regular-Subsetted2.ttf", "NotoSansSymbols2-Regular.ttf"},
	{"Roboto-Regular.ttf"},
	{"fonts/NotoSansMath.ttf"},
}
