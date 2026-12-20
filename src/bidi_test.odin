package main

import "core:testing"

@(test)
test_bidi_fast_path :: proc(t: ^testing.T) {
	for s in ([]string{"", "Medicine (Official Music Video)", "日本語タイトル 🔥"}) {
		testing.expect(t, !has_rtl(s))
	}
	for s in ([]string{"باسل تكنولوجي Basil Technology", "iPhone 17 تجربة ايفون صيني", "שלום World"}) {
		testing.expect(t, has_rtl(s))
	}
}

@(test)
test_bidi_runs :: proc(t: ^testing.T) {
	Expect :: struct {
		text: string,
		rtl:  bool,
	}
	Case :: struct {
		input:  string,
		base:   Bidi_Direction,
		expect: []Expect,
	}
	cases := [?]Case {
		// Issue #11: Arabic channel name followed by English brand name.
		{
			input = "باسل تكنولوجي Basil Technology",
			expect = {{"Basil Technology", false}, {"باسل تكنولوجي ", true}},
		},
		// Digits inside Arabic stay LTR.
		{
			input = "آيفون 17 برو ماكس",
			expect = {{" برو ماكس", true}, {"17", false}, {"آيفون ", true}},
		},
		// Time and price: digits after AL become AN, so trailing '$' resolves to RTL.
		{
			input = "الساعة 10:30 سعر 99.99$",
			expect = {
				{"$", true},
				{"99.99", false},
				{" سعر ", true},
				{"10:30", false},
				{"الساعة ", true},
			},
		},
		// LTR base with trailing Arabic.
		{
			input = "iPhone 17 تجربة ايفون صيني",
			expect = {{"iPhone 17 ", false}, {"تجربة ايفون صيني", true}},
		},
		// Arabic with emoji, punctuation, and ellipsis stays one RTL run.
		{
			input = "تجربة ايفون صيني 💔! أخطر مما تتخيل…",
			expect = {
				{"تجربة ايفون صيني 💔! أخطر مما تتخيل…", true},
			},
		},
		// Wrapped continuation line inherits RTL paragraph direction.
		{
			input = "iPhone 17 مقارنة",
			base = .RTL,
			expect = {{" مقارنة", true}, {"iPhone 17", false}},
		},
	}
	for tc in cases {
		runs := bidi_runs(tc.input, tc.base)
		testing.expect_value(t, len(runs), len(tc.expect))
		for i in 0 ..< min(len(runs), len(tc.expect)) {
			testing.expect_value(t, tc.input[runs[i].start:runs[i].end], tc.expect[i].text)
			testing.expect_value(t, runs[i].rtl, tc.expect[i].rtl)
		}
	}
}
