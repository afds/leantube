package main

import "core:c"
import "core:hash"
import "core:math"
import "core:strings"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

Text_Style :: enum u16 {
	Body,
	Small,
	Caption,
	Heading,
	Title,
	Player_Title,
	Subtitle,
}
@(rodata)
BASE_TEXT_SIZES := [Text_Style]u16 {
	.Body         = 32,
	.Small        = 26,
	.Caption      = 23,
	.Heading      = 40,
	.Title        = 56,
	.Player_Title = 48,
	.Subtitle     = 47,
}
text_sizes := BASE_TEXT_SIZES
fonts: [Text_Style]^ttf.Font
// SDL centres the line box, not the glyphs, so digits sit below the middle of a
// chip. Keep the offset that puts their ink in the middle instead.
digit_ink_shift: [Text_Style]i32
// Preserve fallback order. Relative paths refer to bundled fonts.
fallback_fonts: [Text_Style][len(FALLBACK_FONT_GROUPS)]^ttf.Font
TEXT_CACHE_LIMIT :: 256

Text_Cache_Key :: struct {
	font: ^ttf.Font,
	dir:  ttf.Direction,
	hash: u64,
}
Text_Cache_Entry :: struct {
	text:   ^ttf.Text,
	width:  c.int,
	height: c.int,
	used:   u64,
}

// SDL_ttf drops leading logical space advance (visual right edge) in RTL GetTextSize.
rtl_leading_space_advance :: proc(font: ^ttf.Font, text: string, rtl: bool) -> c.int {
	if !rtl || len(text) == 0 || text[0] != ' ' {return 0}
	spaces: c.int
	for i := 0; i < len(text) && text[i] == ' '; i += 1 {spaces += 1}
	advance: c.int
	if !ttf.GetGlyphMetrics(font, ' ', nil, nil, nil, nil, &advance) {return 0}
	return spaces * advance
}

// Reuse shaped text and measured size by content and direction so scrolling avoids re-measurement.
frame_text_directed :: proc(
	font: ^ttf.Font,
	display: string,
	dir: ttf.Direction,
) -> (
	^ttf.Text,
	c.int,
	c.int,
) {
	key := Text_Cache_Key{font, dir, hash.fnv64a(transmute([]u8)display)}
	if entry, found := &render_assets.text_cache[key]; found {
		if string(cstring(entry.text.text)) != display {
			if !ttf.SetTextString(entry.text, raw_data(display), c.size_t(len(display))) {
				return nil, 0, 0
			}
			entry.width, entry.height = 0, 0
			_ = ttf.GetTextSize(entry.text, &entry.width, &entry.height)
		}
		render_assets.text_cache_tick += 1
		entry.used = render_assets.text_cache_tick
		return entry.text, entry.width, entry.height
	}
	if len(render_assets.text_cache) >= TEXT_CACHE_LIMIT {
		oldest: Text_Cache_Key
		stamp := max(u64)
		for id, entry in render_assets.text_cache {
			if entry.used < stamp {oldest, stamp = id, entry.used}
		}
		ttf.DestroyText(render_assets.text_cache[oldest].text)
		delete_key(&render_assets.text_cache, oldest)
	}
	value := ttf.CreateText(
		render_assets.text_engine,
		font,
		raw_data(display),
		c.size_t(len(display)),
	)
	if value == nil {return nil, 0, 0}
	if dir != .INVALID {
		_ = ttf.SetTextDirection(value, dir)
		_ = ttf.SetTextWrapWhitespaceVisible(value, true)
	}
	width, height: c.int
	_ = ttf.GetTextSize(value, &width, &height)
	render_assets.text_cache_tick += 1
	render_assets.text_cache[key] = {value, width, height, render_assets.text_cache_tick}
	return value, width, height
}

frame_text :: proc(font: ^ttf.Font, display: string) -> (^ttf.Text, c.int) {
	value, _, height := frame_text_directed(font, display, .INVALID)
	return value, height
}

// Measure a single line's advance width, splitting BiDi runs when RTL characters are present.
measure_text_width :: proc(
	font: ^ttf.Font,
	text: string,
	base: Bidi_Direction = .Auto,
) -> (
	c.int,
	bool,
) {
	if text == "" {return 0, true}
	if !has_rtl(text) {
		width: c.int
		if !ttf.GetStringSize(font, raw_data(text), c.size_t(len(text)), &width, nil) {
			return 0, false
		}
		return width, true
	}
	runs := bidi_runs(text, base)
	total: c.int
	for run in runs {
		sub := text[run.start:run.end]
		if sub == "" {continue}
		value := ttf.CreateText(nil, font, raw_data(sub), c.size_t(len(sub)))
		if value == nil {return 0, false}
		defer ttf.DestroyText(value)
		_ = ttf.SetTextDirection(value, run.rtl ? .RTL : .LTR)
		_ = ttf.SetTextWrapWhitespaceVisible(value, true)
		w: c.int
		if !ttf.GetTextSize(value, &w, nil) {return 0, false}
		total += w + rtl_leading_space_advance(font, sub, run.rtl)
	}
	return total, true
}

// Draw a single line at (x, y), splitting BiDi runs when RTL characters are present.
draw_text_line :: proc(
	font: ^ttf.Font,
	display: string,
	x, y: f32,
	color: [4]u8,
	base: Bidi_Direction = .Auto,
) -> bool {
	if display == "" {return true}
	font_h := ttf.GetFontHeight(font)
	draw_run :: proc(
		font: ^ttf.Font,
		font_h: c.int,
		sub: string,
		dir: ttf.Direction,
		rx, ry: f32,
		color: [4]u8,
	) -> (
		c.int,
		bool,
	) {
		value, w, text_h := frame_text_directed(font, sub, dir)
		if value == nil {return 0, false}
		draw_y := ry
		if text_h > font_h {draw_y -= f32(text_h - font_h) * 0.5}
		ok :=
			ttf.SetTextColor(value, color[0], color[1], color[2], color[3]) &&
			ttf.DrawRendererText(value, rx, math.round(draw_y))
		return w, ok
	}
	if !has_rtl(display) {
		_, ok := draw_run(font, font_h, display, .INVALID, math.round(x), y, color)
		return ok
	}
	cx := math.round(x)
	for run in bidi_runs(display, base) {
		sub := display[run.start:run.end]
		if sub == "" {continue}
		w, ok := draw_run(font, font_h, sub, run.rtl ? .RTL : .LTR, cx, y, color)
		if !ok {return false}
		cx += f32(w + rtl_leading_space_advance(font, sub, run.rtl))
	}
	return true
}

clear_subtitle_texture :: proc() {
	if render_assets.sub_texture != nil {
		sdl.DestroyTexture(render_assets.sub_texture)
		render_assets.sub_texture = nil
	}
	render_assets.sub_w, render_assets.sub_h = 0, 0
	render_assets.sub_key = 0
}

clear_text_cache :: proc() {
	for _, entry in render_assets.text_cache {ttf.DestroyText(entry.text)}
	delete(render_assets.text_cache)
	render_assets.text_cache = nil
	render_assets.text_cache_tick = 0
	clear_subtitle_texture()
}

open_text :: proc(renderer: ^sdl.Renderer) -> bool {
	if !ttf.Init() {return false}
	properties := sdl.CreateProperties()
	if properties == 0 {return false}
	defer sdl.DestroyProperties(properties)
	// Keep atlas uploads modest on 1080p webOS GLES, while fitting tall 4K fallback glyphs elsewhere.
	atlas_size: sdl.Sint64 =
		(ODIN_PLATFORM_SUBTARGET == .Default && ODIN_ARCH == .arm32) ? 256 : 512
	if !sdl.SetPointerProperty(properties, ttf.PROP_RENDERER_TEXT_ENGINE_RENDERER, renderer) ||
	   !sdl.SetNumberProperty(
			   properties,
			   ttf.PROP_RENDERER_TEXT_ENGINE_ATLAS_TEXTURE_SIZE,
			   atlas_size,
		   ) {
		return false
	}
	render_assets.text_engine = ttf.CreateRendererTextEngineWithProperties(properties)
	if render_assets.text_engine == nil {return false}
	// Fallbacks are optional. Missing fonts must not prevent startup.
	GEIST_FONT :: #load("../app/fonts/Geist.ttf")
	RUBIK_FONT :: #load("../app/fonts/Rubik-Medium.ttf")
	EMOJI_FONT :: #load("../app/fonts/NotoEmoji.ttf")
	MATH_FONT :: #load("../app/fonts/NotoSansMath.ttf")
	open_path :: proc(path: string, size: f32) -> ^ttf.Font {
		cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
		if err != nil {return nil}
		return ttf.OpenFont(cpath, size)
	}
	sources: [len(FALLBACK_FONT_GROUPS)]^ttf.Font
	source_is_rubik: [len(FALLBACK_FONT_GROUPS)]bool
	body_size := f32(text_sizes[.Body])
	for group, i in FALLBACK_FONT_GROUPS {
		for entry in group {
			if entry == "" {continue}
			bundled: []u8
			switch entry {
			case "fonts/NotoEmoji.ttf":
				bundled = EMOJI_FONT
			case "fonts/Rubik-Medium.ttf":
				bundled = RUBIK_FONT
				source_is_rubik[i] = true
			case "fonts/NotoSansMath.ttf":
				bundled = MATH_FONT
			}
			source: ^ttf.Font
			if len(bundled) > 0 {
				if stream := sdl.IOFromConstMem(raw_data(bundled), len(bundled)); stream != nil {
					source = ttf.OpenFontIO(stream, true, body_size)
				}
			} else if strings.has_prefix(entry, "/") {
				source = open_path(entry, body_size)
			} else {
				for dir in FALLBACK_FONT_DIRS {
					source = open_path(
						strings.concatenate({dir, entry}, context.temp_allocator),
						body_size,
					)
					if source != nil {break}
				}
			}
			if source != nil && !ttf.FontIsScalable(source) {
				ttf.CloseFont(source)
				source = nil
			}
			if source != nil {
				sources[i] = source
				break
			}
		}
	}
	defer for source in sources {if source != nil {ttf.CloseFont(source)}}
	// Geist named variable-font instances: 4 = Regular (400), 5 = Medium (500), 6 = SemiBold (600).
	style_faces := [Text_Style]sdl.Sint64 {
		.Body         = 5 << 16,
		.Small        = 5 << 16,
		.Caption      = 4 << 16,
		.Heading      = 6 << 16,
		.Title        = 6 << 16,
		.Player_Title = 6 << 16,
		.Subtitle     = 0,
	}
	for size, style in text_sizes {
		font_bytes := style == .Subtitle ? RUBIK_FONT : GEIST_FONT
		stream := sdl.IOFromConstMem(raw_data(font_bytes), len(font_bytes))
		if stream == nil {return false}
		face := style_faces[style]
		configured :=
			sdl.SetPointerProperty(properties, ttf.PROP_FONT_CREATE_IOSTREAM_POINTER, stream) &&
			sdl.SetBooleanProperty(
				properties,
				ttf.PROP_FONT_CREATE_IOSTREAM_AUTOCLOSE_BOOLEAN,
				true,
			) &&
			sdl.SetFloatProperty(properties, ttf.PROP_FONT_CREATE_SIZE_FLOAT, f32(size)) &&
			sdl.SetNumberProperty(properties, ttf.PROP_FONT_CREATE_FACE_NUMBER, face)
		if !configured {
			_ = sdl.CloseIO(stream)
			return false
		}
		fonts[style] = ttf.OpenFontWithProperties(properties)
		if fonts[style] == nil {return false}
		if style == .Subtitle {ttf.SetFontWrapAlignment(fonts[style], .CENTER)}
		for source, i in sources {
			if source == nil || (style == .Subtitle && source_is_rubik[i]) {continue}
			fallback := ttf.CopyFont(source)
			fallback_fonts[style][i] = fallback
			if fallback == nil ||
			   !ttf.SetFontSize(fallback, f32(size)) ||
			   !ttf.AddFallbackFont(fonts[style], fallback) {return false}
		}
	}
	return true
}

style_font_size :: proc(style: Text_Style) -> u16 {
	// Scale subtitles from 16:9 video height so PC, ODROID, TV, and portrait phones keep proportion.
	if style == .Subtitle && view_height > 0 {
		size := f32(BASE_TEXT_SIZES[.Subtitle]) * (video_viewport_height() / 1080)
		return u16(max(1, math.round(max(size, scaled(22)))))
	}
	return u16(max(1, math.round(f32(BASE_TEXT_SIZES[style]) * ui_scale)))
}

resize_text_style :: proc(style: Text_Style) -> bool {
	size := style_font_size(style)
	for fallback in fallback_fonts[style] {
		if fallback != nil && !ttf.SetFontSize(fallback, f32(size)) {return false}
	}
	if !ttf.SetFontSize(fonts[style], f32(size)) {return false}
	text_sizes[style] = size
	digit_ink_shift[style] = digit_ink_shift_for(fonts[style])
	return true
}

resize_text :: proc() -> bool {
	clear_text_cache()
	for _, style in BASE_TEXT_SIZES {
		if !resize_text_style(style) {return false}
	}
	return true
}

// Digits share one vertical extent and have no descenders, so their ink centre
// is this far below the line box centre.
digit_ink_shift_for :: proc(font: ^ttf.Font) -> i32 {
	if font == nil {return 0}
	top, bottom: c.int
	for digit in '0' ..= '9' {
		min_y, max_y: c.int
		if !ttf.GetGlyphMetrics(font, u32(digit), nil, nil, &min_y, &max_y, nil) {return 0}
		if digit == '0' {top, bottom = max_y, min_y} else {
			top = max(top, max_y)
			bottom = min(bottom, min_y)
		}
	}
	height := ttf.GetFontHeight(font)
	ascent := ttf.GetFontAscent(font)
	return (2 * i32(ascent) - i32(height) - i32(top + bottom)) / 2
}

// Return a borrowed string when it fits; otherwise the caller owns the result.
fit_text :: proc(
	font: ^ttf.Font,
	text: string,
	width: c.int,
	continued: bool = false,
) -> (
	string,
	bool,
) {
	if text == "" || width <= 0 {return "", false}
	if !continued {
		measured: c.int
		if !ttf.GetStringSize(font, raw_data(text), c.size_t(len(text)), &measured, nil) {
			return "", false
		}
		if measured <= width {return text, false}
	}
	ELLIPSIS: string : "…"
	ellipsis_width: c.int
	if !ttf.GetStringSize(font, raw_data(ELLIPSIS), len(ELLIPSIS), &ellipsis_width, nil) {
		return "", false
	}
	if ellipsis_width > width {return "", false}
	length: c.size_t
	if width > ellipsis_width {
		if !ttf.MeasureString(
			font,
			raw_data(text),
			c.size_t(len(text)),
			width - ellipsis_width,
			nil,
			&length,
		) {
			return "", false
		}
	}
	prefix := strings.trim_right_space(text[:int(length)])
	return strings.concatenate({prefix, ELLIPSIS}), true
}

// Wrap text into at most max_lines at width, ellipsizing the last visible line.
// Return a borrowed string when everything fits; otherwise the caller owns it.
// SDL_ttf wraps the text, so the line count matches the drawn result exactly.
fit_wrapped :: proc(
	font: ^ttf.Font,
	text: string,
	width: c.int,
	max_lines: int,
) -> (
	string,
	bool,
	int,
) {
	if text == "" || width <= 0 || max_lines < 1 {return text, false, 1}
	line_height := c.int(ttf.GetFontHeight(font))
	if line_height <= 0 {return text, false, 1}
	// Measurement needs shaping only, not renderer glyph uploads.
	value := ttf.CreateText(nil, font, raw_data(text), c.size_t(len(text)))
	if value == nil {return text, false, 1}
	defer ttf.DestroyText(value)
	if !ttf.SetTextWrapWidth(value, width) {return text, false, 1}
	_, bounds_height: c.int
	if !ttf.GetTextSize(value, nil, &bounds_height) {return text, false, 1}
	lines := clamp((bounds_height + line_height - 1) / line_height, 1, c.int(max_lines))
	if bounds_height <= line_height * c.int(max_lines) {return text, false, int(lines)}
	line: ttf.SubString
	if !ttf.GetTextSubStringForLine(value, c.int(max_lines - 1), &line) {return text, false, 1}
	line_end := line.offset + line.length
	if int(line_end) >= len(text) {return text, false, int(lines)}
	// Force the ellipsis: the visible line may fit, but text follows it.
	fitted, owned := fit_text(font, text[line.offset:line_end], width, true)
	if !owned {return text, false, int(lines)}
	defer delete(fitted)
	return strings.concatenate({text[:line.offset], fitted}), true, int(lines)
}

close_text :: proc() {
	clear_text_cache()
	if render_assets.text_engine != nil {
		ttf.DestroyRendererTextEngine(render_assets.text_engine)
		render_assets.text_engine = nil
	}
	for font in fonts {ttf.CloseFont(font)}
	for fallbacks in fallback_fonts {for font in fallbacks {if font != nil {ttf.CloseFont(font)}}}
	fonts, fallback_fonts = {}, {}
	if ttf.WasInit() != 0 {ttf.Quit()}
}
