package main

import "core:slice"
import "core:unicode/utf8"

Bidi_Direction :: enum u8 {
	Auto,
	LTR,
	RTL,
}

Bidi_Run :: struct {
	start: int,
	end:   int,
	rtl:   bool,
}

@(private = "file")
Bidi_Class :: enum u8 {
	L,
	R,
	AL,
	EN,
	ES,
	ET,
	AN,
	CS,
	NSM,
	BN,
	B,
	S,
	WS,
	ON,
}

@(private = "file")
is_rtl_rune :: proc(r: rune) -> bool {
	switch r {
	case 0x0590 ..= 0x05FF, // Hebrew
	     0x0600 ..= 0x06FF, // Arabic
	     0x0700 ..= 0x074F, // Syriac
	     0x0750 ..= 0x077F, // Arabic Supplement
	     0x0780 ..= 0x08FF, // Thaana, NKo, Samaritan, Mandaic, Arabic Extended
	     0x200E,
	     0x200F, // LRM, RLM
	     0x202A ..= 0x202E, // BiDi embeddings/overrides
	     0x2066 ..= 0x2069, // BiDi isolates
	     0xFB1D ..= 0xFDFF, // Hebrew/Arabic Presentation Forms-A
	     0xFE70 ..= 0xFEFF, // Arabic Presentation Forms-B
	     0x10800 ..= 0x10FFF,
	     0x1E800 ..= 0x1EEFF:
		return true
	}
	return false
}

// Fast ASCII-friendly scan for any RTL script or explicit BiDi control.
has_rtl :: proc(text: string) -> bool {
	for i := 0; i < len(text); {
		if text[i] < 0x80 {
			i += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(text[i:])
		if size <= 0 {break}
		if is_rtl_rune(r) {return true}
		i += size
	}
	return false
}

@(private = "file")
bidi_class :: proc(r: rune) -> Bidi_Class {
	if r < 0x80 {
		switch r {
		case 'A' ..= 'Z', 'a' ..= 'z':
			return .L
		case '0' ..= '9':
			return .EN
		case '+', '-':
			return .ES
		case '#', '$', '%':
			return .ET
		case ',', '.', ':', '/':
			return .CS
		case '\n', '\r':
			return .B
		case '\t':
			return .S
		case ' ', '\v', '\f':
			return .WS
		case:
			return .ON
		}
	}
	switch r {
	case 0x0660 ..= 0x0669, 0x066B, 0x066C, 0x06F0 ..= 0x06F9, 0x0600 ..= 0x0605:
		return .AN
	case 0x066A:
		return .ET
	case 0x060C:
		return .CS
	case 0x0300 ..=
	     0x036F,
	     0x0591 ..=
	     0x05BD,
	     0x05BF,
	     0x05C1,
	     0x05C2,
	     0x05C4,
	     0x05C5,
	     0x05C7,
	     0x0610 ..=
	     0x061A,
	     0x064B ..=
	     0x065F,
	     0x0670,
	     0x06D6 ..=
	     0x06DC,
	     0x06DF ..=
	     0x06E4,
	     0x06E7,
	     0x06E8,
	     0x06EA ..=
	     0x06ED,
	     0x08D3 ..=
	     0x08E1,
	     0x08E3 ..=
	     0x08FF,
	     0xFE00 ..=
	     0xFE0F,
	     0xE0100 ..=
	     0xE01EF:
		return .NSM
	case 0x200E:
		return .L
	case 0x200F:
		return .R
	case 0x061C:
		return .AL
	case 0x200B ..= 0x200D, 0x2060, 0xFEFF:
		return .BN
	case 0x0608,
	     0x060B,
	     0x060D,
	     0x061B ..=
	     0x064A,
	     0x066D ..=
	     0x066F,
	     0x0671 ..=
	     0x06D5,
	     0x06E5,
	     0x06E6,
	     0x06EE,
	     0x06EF,
	     0x06FA ..=
	     0x074F,
	     0x0750 ..=
	     0x077F,
	     0x0780 ..=
	     0x07BF,
	     0x0860 ..=
	     0x08D2,
	     0xFB50 ..=
	     0xFD3D,
	     0xFD50 ..=
	     0xFDFC,
	     0xFE70 ..=
	     0xFEFC,
	     0x1EE00 ..=
	     0x1EEFF:
		return .AL
	case 0x0590 ..=
	     0x05FF,
	     0x07C0 ..=
	     0x085F,
	     0xFB1D ..=
	     0xFB4F,
	     0x10800 ..=
	     0x10FFF,
	     0x1E800 ..=
	     0x1EDFF:
		return .R
	case 0x00A0, 0x1680, 0x2000 ..= 0x200A, 0x202F, 0x205F, 0x3000:
		return .WS
	case 0x00A2 ..= 0x00A5, 0x20A0 ..= 0x20CF, 0x00B0, 0x00B1:
		return .ET
	case 0x00A1 ..=
	     0x00BF,
	     0x2010 ..=
	     0x2027,
	     0x2030 ..=
	     0x205E,
	     0x2066 ..=
	     0x2069,
	     0x2190 ..=
	     0x2BFF,
	     0x3001 ..=
	     0x303F,
	     0xFD3E,
	     0xFD3F,
	     0xFE10 ..=
	     0xFE6F,
	     0x1F000 ..=
	     0x1FAFF:
		return .ON
	}
	return .L
}

// Find the paragraph base direction (UAX #9 rules P2-P3).
paragraph_direction :: proc(text: string) -> Bidi_Direction {
	for r in text {
		#partial switch bidi_class(r) {
		case .L:
			return .LTR
		case .R, .AL:
			return .RTL
		}
	}
	return .Auto
}

// Split a single line into visual-order directional runs (UAX #9).
bidi_runs :: proc(
	text: string,
	base: Bidi_Direction = .Auto,
	allocator := context.temp_allocator,
) -> []Bidi_Run {
	if text == "" {return nil}
	if !has_rtl(text) {
		runs := make([]Bidi_Run, 1, allocator)
		runs[0] = {0, len(text), base == .RTL}
		return runs
	}

	Item :: struct {
		offset: int,
		orig:   Bidi_Class,
		cls:    Bidi_Class,
		level:  u8,
	}
	items := make([dynamic]Item, 0, len(text), allocator)
	for r, offset in text {
		c := bidi_class(r)
		append(&items, Item{offset = offset, orig = c, cls = c})
	}
	n := len(items)
	if n == 0 {return nil}

	// P2-P3: base paragraph level.
	base_level: u8 = 0
	switch base {
	case .LTR:
		base_level = 0
	case .RTL:
		base_level = 1
	case .Auto:
		for item in items {
			if item.cls == .L {base_level = 0; break}
			if item.cls == .R || item.cls == .AL {base_level = 1; break}
		}
	}
	sos: Bidi_Class = base_level == 1 ? .R : .L
	eos := sos

	// W1: NSM takes the type of the preceding character (or sos).
	prev := sos
	for &item in items {
		if item.cls == .BN {continue}
		if item.cls == .NSM {item.cls = prev} else {prev = item.cls}
	}

	// W2: EN -> AN if the last strong type was AL.
	last_strong := sos
	for &item in items {
		if item.cls == .L || item.cls == .R || item.cls == .AL {
			last_strong = item.cls
		} else if item.cls == .EN && last_strong == .AL {
			item.cls = .AN
		}
	}

	// W3: AL -> R.
	for &item in items {
		if item.cls == .AL {item.cls = .R}
	}

	// W4: single ES between ENs -> EN; single CS between ENs or ANs -> EN/AN.
	for i in 1 ..< n - 1 {
		c := items[i].cls
		if c != .ES && c != .CS {continue}
		prev_c, next_c := items[i - 1].cls, items[i + 1].cls
		if c == .ES && prev_c == .EN && next_c == .EN {
			items[i].cls = .EN
		} else if c == .CS && prev_c == next_c && (prev_c == .EN || prev_c == .AN) {
			items[i].cls = prev_c
		}
	}

	// W5: ET sequences adjacent to EN -> EN.
	for i := 0; i < n; {
		if items[i].cls != .ET {i += 1; continue}
		j := i
		for j < n && (items[j].cls == .ET || items[j].cls == .BN) {j += 1}
		if (i > 0 && items[i - 1].cls == .EN) || (j < n && items[j].cls == .EN) {
			for &item in items[i:j] {
				if item.cls == .ET {item.cls = .EN}
			}
		}
		i = j
	}

	// W6: remaining ES, ET, CS -> ON.
	for &item in items {
		if item.cls == .ES || item.cls == .ET || item.cls == .CS {item.cls = .ON}
	}

	// W7: EN -> L if last strong type was L.
	last_strong = sos
	for &item in items {
		if item.cls == .L || item.cls == .R {
			last_strong = item.cls
		} else if item.cls == .EN && last_strong == .L {
			item.cls = .L
		}
	}

	// N1-N2: resolve neutrals.
	is_neutral :: proc(c: Bidi_Class) -> bool {
		return c == .B || c == .S || c == .WS || c == .ON
	}
	strong_dir :: proc(c: Bidi_Class) -> Bidi_Class {
		if c == .L {return .L}
		if c == .R || c == .EN || c == .AN {return .R}
		return .ON
	}
	for i := 0; i < n; {
		if !is_neutral(items[i].cls) {i += 1; continue}
		j := i
		for j < n && (is_neutral(items[j].cls) || items[j].cls == .BN) {j += 1}
		left_dir, right_dir := sos, eos
		for k := i - 1; k >= 0; k -= 1 {
			if items[k].cls != .BN {left_dir = strong_dir(items[k].cls); break}
		}
		for k := j; k < n; k += 1 {
			if items[k].cls != .BN {right_dir = strong_dir(items[k].cls); break}
		}
		resolved := left_dir == right_dir ? left_dir : sos
		for &item in items[i:j] {
			if is_neutral(item.cls) {item.cls = resolved}
		}
		i = j
	}

	// I1-I2: implicit embedding levels.
	for &item, i in items {
		if item.cls == .BN {
			item.level = i > 0 ? items[i - 1].level : base_level
			continue
		}
		lvl := base_level
		if base_level % 2 == 0 {
			if item.cls == .R {lvl += 1} else if item.cls == .AN || item.cls == .EN {lvl += 2}
		} else {
			if item.cls == .L || item.cls == .EN || item.cls == .AN {lvl += 1}
		}
		item.level = lvl
	}

	// L1: trailing whitespace resets to paragraph base level.
	for i := n - 1; i >= 0; i -= 1 {
		if items[i].orig == .WS || items[i].orig == .S || items[i].orig == .B {
			items[i].level = base_level
		} else if items[i].orig != .BN {
			break
		}
	}

	// Group contiguous items with identical level into logical runs.
	Level_Run :: struct {
		start: int,
		end:   int,
		level: u8,
	}
	lruns := make([dynamic]Level_Run, 0, 8, allocator)
	run_start, run_level := 0, items[0].level
	max_level := run_level
	min_odd: u8 = run_level % 2 == 1 ? run_level : 255
	for i in 1 ..< n {
		lvl := items[i].level
		max_level = max(max_level, lvl)
		if lvl % 2 == 1 {min_odd = min(min_odd, lvl)}
		if lvl != run_level {
			append(&lruns, Level_Run{items[run_start].offset, items[i].offset, run_level})
			run_start, run_level = i, lvl
		}
	}
	append(&lruns, Level_Run{items[run_start].offset, len(text), run_level})

	// L2: reverse contiguous runs from max_level down to min_odd.
	if min_odd <= max_level {
		for lvl := int(max_level); lvl >= int(min_odd); lvl -= 1 {
			for i := 0; i < len(lruns); {
				if int(lruns[i].level) < lvl {i += 1; continue}
				j := i
				for j < len(lruns) && int(lruns[j].level) >= lvl {j += 1}
				slice.reverse(lruns[i:j])
				i = j
			}
		}
	}

	out := make([]Bidi_Run, len(lruns), allocator)
	for r, i in lruns {
		out[i] = {
			start = r.start,
			end   = r.end,
			rtl   = r.level % 2 == 1,
		}
	}
	return out
}
