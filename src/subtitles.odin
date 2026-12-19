package main

import yt "./youtube"
import "core:c"
import "core:hash"
import "core:math"
import "core:slice"
import "core:strings"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Xenon subtitle style: Rubik Medium, #FFCC00 yellow, no border, subtle shadow.
SUBTITLE_COLOR :: [4]u8{255, 204, 0, 255}
SUBTITLE_SHADOW :: [4]u8{0, 0, 0, 153}

player_subtitles: [dynamic]yt.Subtitle_Track
player_subtitle_index := -1
player_subtitle_last_index := -1
subtitle_cues: [dynamic]yt.Subtitle_Cue
subtitle_generation: u32
subtitle_last_cue := -1
subtitle_bounds: sdl.Rect

clear_player_subtitles :: proc() {
	yt.subtitles_destroy(&player_subtitles)
	yt.subtitle_cues_destroy(&subtitle_cues)
	clear_subtitle_texture()
	player_subtitle_index = -1
	player_subtitle_last_index = -1
	subtitle_generation += 1
	subtitle_last_cue = -1
	subtitle_bounds = {}
}

set_player_subtitles :: proc(tracks: ^[dynamic]yt.Subtitle_Track) {
	clear_player_subtitles()
	player_subtitles = tracks^
	tracks^ = nil
}

select_player_subtitle :: proc(index: int) {
	if index < 0 || index >= len(player_subtitles) {
		if player_subtitle_index != -1 {
			player_subtitle_index = -1
			yt.subtitle_cues_destroy(&subtitle_cues)
			clear_subtitle_texture()
			subtitle_generation += 1
			subtitle_last_cue = -1
			subtitle_bounds = {}
			dirty = true
		}
		return
	}
	if index == player_subtitle_index {return}
	player_subtitle_index = index
	player_subtitle_last_index = index
	yt.subtitle_cues_destroy(&subtitle_cues)
	subtitle_generation += 1
	subtitle_last_cue = -1
	subtitle_bounds = {}
	track := player_subtitles[index]
	if track.url != "" {
		_ = submit_network(
			{
				kind = .Subtitles,
				page = page,
				playback = playback,
				index = int(subtitle_generation),
				text = strings.clone(track.url),
			},
		)
	}
	dirty = true
}

toggle_player_subtitles :: proc() -> bool {
	if len(player_subtitles) == 0 {return false}
	if player_subtitle_index >= 0 {
		select_player_subtitle(-1)
		return true
	}
	target := player_subtitle_last_index
	if target < 0 || target >= len(player_subtitles) {target = 0}
	select_player_subtitle(target)
	return true
}

apply_subtitles_result :: proc(result: ^Network_Result) {
	if browsing ||
	   result.playback != playback ||
	   u32(result.index) != subtitle_generation ||
	   player_subtitle_index < 0 {return}
	yt.subtitle_cues_destroy(&subtitle_cues)
	if result.error == .None {
		subtitle_cues = result.cues
		result.cues = nil
	} else {
		show_notice("Could not load subtitles")
	}
	subtitle_last_cue = -1
	dirty = true
}

@(private = "file")
subtitle_upper_bound :: proc(pos_ms: f64) -> int {
	idx, _ := slice.binary_search_by(
		subtitle_cues[:],
		pos_ms,
		proc(cue: yt.Subtitle_Cue, t: f64) -> slice.Ordering {
			return cue.start_ms <= t ? .Less : .Greater
		},
	)
	return idx
}

active_subtitle_cue :: proc(pos_ms: f64) -> (index: int, text: string) {
	if player_subtitle_index < 0 || len(subtitle_cues) == 0 || pos_ms < 0 {return -1, ""}
	i := subtitle_upper_bound(pos_ms) - 1
	if i >= 0 && pos_ms >= subtitle_cues[i].start_ms && pos_ms < subtitle_cues[i].end_ms {
		return i, subtitle_cues[i].text
	}
	return -1, ""
}

sync_subtitles_dirty :: proc(pos_ms: f64) -> bool {
	idx, _ := active_subtitle_cue(pos_ms)
	if idx == subtitle_last_cue {return false}
	subtitle_last_cue = idx
	dirty = true
	return true
}

next_subtitle_wait_ms :: proc(pos_ms: f64) -> i32 {
	if browsing || paused || !loaded || player_subtitle_index < 0 || len(subtitle_cues) == 0 {
		return -1
	}
	lo := subtitle_upper_bound(pos_ms)
	next_ms: f64 = -1
	if lo - 1 >= 0 && pos_ms < subtitle_cues[lo - 1].end_ms {
		next_ms = subtitle_cues[lo - 1].end_ms
	} else if lo < len(subtitle_cues) {
		next_ms = subtitle_cues[lo].start_ms
	}
	if next_ms <= pos_ms {return -1}
	eff_rate := rate > 0 ? rate : 1
	wait := math.ceil((next_ms - pos_ms) / eff_rate)
	return i32(clamp(wait, 16, 1000))
}

@(private = "file")
blur_alpha_mask :: proc(alpha, scratch: []u8, w, h, pad, src_h, radius: int, sigma: f32) {
	if sigma <= 0 || w <= 0 || h <= 0 {return}
	raw_w: [5]f32
	total: f32
	for d in 0 ..= radius {
		w_d := math.exp(-0.5 * f32(d * d) / (sigma * sigma))
		raw_w[d] = w_d
		total += d == 0 ? w_d : 2 * w_d
	}
	weights: [5]u32
	sum_q: u32
	for d in 1 ..= radius {
		q := u32(math.round(raw_w[d] / total * 65536.0))
		weights[d] = q
		sum_q += 2 * q
	}
	weights[0] = 65536 - sum_q

	// Horizontal pass: only populated glyph rows need filtering (pad rows are zero).
	for y in pad ..< pad + src_h {
		row := y * w
		for x in 0 ..< w {
			sum := u32(alpha[row + x]) * weights[0]
			for d in 1 ..= radius {
				lx := max(0, x - d)
				rx := min(w - 1, x + d)
				sum += u32(int(alpha[row + lx]) + int(alpha[row + rx])) * weights[d]
			}
			scratch[row + x] = u8((sum + 32768) >> 16)
		}
	}
	// Vertical pass: scratch -> alpha.
	for y in 0 ..< h {
		row := y * w
		for x in 0 ..< w {
			sum := u32(scratch[row + x]) * weights[0]
			for d in 1 ..= radius {
				ty := max(0, y - d)
				by := min(h - 1, y + d)
				sum += u32(int(scratch[ty * w + x]) + int(scratch[by * w + x])) * weights[d]
			}
			alpha[row + x] = u8((sum + 32768) >> 16)
		}
	}
}

@(private = "file")
render_subtitle_surface_bidi :: proc(
	font: ^ttf.Font,
	cue_text: string,
	wrap_w: c.int,
) -> ^sdl.Surface {
	probe := ttf.CreateText(nil, font, raw_data(cue_text), c.size_t(len(cue_text)))
	if probe == nil {return nil}
	defer ttf.DestroyText(probe)
	if !ttf.SetTextWrapWidth(probe, wrap_w) {return nil}

	lines := make([dynamic]string, 0, 4, context.temp_allocator)
	for idx := c.int(0);; idx += 1 {
		sub: ttf.SubString
		if !ttf.GetTextSubStringForLine(probe, idx, &sub) {break}
		end := min(len(cue_text), int(sub.offset + sub.length))
		start := min(end, int(sub.offset))
		append(&lines, strings.trim_right(cue_text[start:end], "\r\n"))
		if sub.flags.text_end {break}
	}
	if len(lines) == 0 {return nil}

	line_h := ttf.GetFontHeight(font)
	if line_h <= 0 {return nil}
	engine := ttf.CreateSurfaceTextEngine()
	if engine == nil {return nil}
	defer ttf.DestroySurfaceTextEngine(engine)

	// Shape each BiDi run once, measure total line widths, then draw centered onto one surface.
	Shaped_Run :: struct {
		text:    ^ttf.Text,
		advance: c.int,
		line:    int,
	}
	shaped := make([dynamic]Shaped_Run, 0, len(lines) * 2, context.temp_allocator)
	defer for r in shaped {ttf.DestroyText(r.text)}

	base := paragraph_direction(cue_text)
	widths := make([]c.int, len(lines), context.temp_allocator)
	max_w: c.int
	for line, i in lines {
		if line == "" {continue}
		for run in bidi_runs(line, base) {
			sub := line[run.start:run.end]
			if sub == "" {continue}
			t := ttf.CreateText(engine, font, raw_data(sub), c.size_t(len(sub)))
			if t == nil {return nil}
			_ = ttf.SetTextDirection(t, run.rtl ? .RTL : .LTR)
			_ = ttf.SetTextWrapWhitespaceVisible(t, true)
			_ = ttf.SetTextColor(t, 255, 255, 255, 255)
			w: c.int
			_ = ttf.GetTextSize(t, &w, nil)
			adv := w + rtl_leading_space_advance(font, sub, run.rtl)
			append(&shaped, Shaped_Run{t, adv, i})
			widths[i] += adv
		}
		max_w = max(max_w, widths[i])
	}
	if max_w <= 0 {return nil}

	surf := sdl.CreateSurface(max_w, line_h * c.int(len(lines)), .ARGB8888)
	if surf == nil {return nil}
	cur_line := -1
	cx: c.int
	for r in shaped {
		if r.line != cur_line {
			cur_line = r.line
			cx = (max_w - widths[cur_line]) / 2
		}
		_ = ttf.DrawSurfaceText(r.text, cx, c.int(cur_line) * line_h, surf)
		cx += r.advance
	}
	return surf
}

@(private = "file")
build_subtitle_texture :: proc(
	renderer: ^sdl.Renderer,
	cue_text: string,
	wrap_w: c.int,
	shadow_off: int,
	blur_sigma: f32,
) -> (
	tex: ^sdl.Texture,
	out_w, out_h: c.int,
) {
	src: ^sdl.Surface
	if has_rtl(cue_text) {
		src = render_subtitle_surface_bidi(fonts[.Subtitle], cue_text, wrap_w)
	} else {
		src = ttf.RenderText_Blended_Wrapped(
			fonts[.Subtitle],
			raw_data(cue_text),
			c.size_t(len(cue_text)),
			{255, 255, 255, 255},
			wrap_w,
		)
	}
	if src == nil {return nil, 0, 0}
	defer sdl.DestroySurface(src)
	if src.w <= 0 || src.h <= 0 {return nil, 0, 0}

	src_argb := src
	converted := false
	if src.format != .ARGB8888 {
		src_argb = sdl.ConvertSurface(src, .ARGB8888)
		if src_argb == nil {return nil, 0, 0}
		converted = true
	}
	defer if converted {sdl.DestroySurface(src_argb)}

	radius := clamp(int(math.ceil(blur_sigma * 2.5)), 1, 4)
	pad := radius + 1
	src_w, src_h := int(src_argb.w), int(src_argb.h)
	aw, ah := src_w + 2 * pad, src_h + 2 * pad
	w, h := aw + shadow_off, ah + shadow_off

	buf := make([]u8, 2 * aw * ah)
	defer delete(buf)
	alpha, scratch := buf[:aw * ah], buf[aw * ah:]

	if sdl.MUSTLOCK(src_argb) && !sdl.LockSurface(src_argb) {return nil, 0, 0}
	src_px := ([^]u8)(src_argb.pixels)
	src_pitch := int(src_argb.pitch)
	for sy in 0 ..< src_h {
		src_row := src_px[sy * src_pitch:]
		dst_row := (sy + pad) * aw + pad
		for sx in 0 ..< src_w {
			alpha[dst_row + sx] = src_row[sx * 4 + 3]
		}
	}
	if sdl.MUSTLOCK(src_argb) {sdl.UnlockSurface(src_argb)}

	blur_alpha_mask(alpha, scratch, aw, ah, pad, src_h, radius, blur_sigma)

	out_surf := sdl.CreateSurface(c.int(w), c.int(h), .RGBA32)
	if out_surf == nil {return nil, 0, 0}
	defer sdl.DestroySurface(out_surf)

	if sdl.MUSTLOCK(out_surf) && !sdl.LockSurface(out_surf) {return nil, 0, 0}
	out_px := ([^]u8)(out_surf.pixels)
	out_pitch := int(out_surf.pitch)
	shadow_scale := f32(SUBTITLE_SHADOW[3]) / 255.0
	for y in 0 ..< h {
		dst_row := out_px[y * out_pitch:]
		for x in 0 ..< w {
			fa_u8 := x < aw && y < ah ? alpha[y * aw + x] : 0
			sa_u8 :=
				x >= shadow_off && y >= shadow_off ? alpha[(y - shadow_off) * aw + (x - shadow_off)] : 0
			if fa_u8 == 0 && sa_u8 == 0 {continue}
			off := x * 4
			if sa_u8 == 0 {
				dst_row[off + 0] = SUBTITLE_COLOR[0]
				dst_row[off + 1] = SUBTITLE_COLOR[1]
				dst_row[off + 2] = SUBTITLE_COLOR[2]
				dst_row[off + 3] = fa_u8
				continue
			}
			if fa_u8 == 0 {
				dst_row[off + 3] = u8((u32(sa_u8) * u32(SUBTITLE_SHADOW[3]) + 127) / 255)
				continue
			}
			// Foreground (#FFCC00) over black shadow in straight alpha.
			fa := f32(fa_u8) / 255.0
			sa := (f32(sa_u8) / 255.0) * shadow_scale
			out_a := fa + sa * (1 - fa)
			fg_share := fa / out_a
			dst_row[off + 0] = u8(clamp(math.round(f32(SUBTITLE_COLOR[0]) * fg_share), 0, 255))
			dst_row[off + 1] = u8(clamp(math.round(f32(SUBTITLE_COLOR[1]) * fg_share), 0, 255))
			dst_row[off + 2] = u8(clamp(math.round(f32(SUBTITLE_COLOR[2]) * fg_share), 0, 255))
			dst_row[off + 3] = u8(clamp(math.round(out_a * 255.0), 0, 255))
		}
	}
	if sdl.MUSTLOCK(out_surf) {sdl.UnlockSurface(out_surf)}

	tex = sdl.CreateTextureFromSurface(renderer, out_surf)
	if tex == nil {return nil, 0, 0}
	// Software overlay surface is transparent; copy straight alpha so push_overlay_rect premultiplies once.
	_ = sdl.SetTextureBlendMode(
		tex,
		overlay_surface != nil ? sdl.BLENDMODE_NONE : sdl.BLENDMODE_BLEND,
	)
	return tex, c.int(w), c.int(h)
}

draw_subtitles :: proc(renderer: ^sdl.Renderer, controls_visible: bool) -> bool {
	subtitle_bounds = {}
	if browsing || player_subtitle_index < 0 {return true}
	idx, cue_text := active_subtitle_cue(shown_position())
	subtitle_last_cue = idx
	if cue_text == "" || fonts[.Subtitle] == nil {return true}

	portrait := mobile_portrait()
	side_margin := max(safe_left, safe_right) + scaled(portrait ? 24 : 160)
	wrap_w := c.int(max(scaled(320), view_width - 2 * side_margin))
	video_h := video_viewport_height()
	shadow_off := max(1, int(math.round(video_h * (2.0 / 1080.0))))
	// Matches xenon's subtle sub-blur=0.1 / blur=0.2 scaled with video height.
	blur_sigma := max(f32(0.45), video_h * (0.45 / 1080.0))

	key := hash.fnv64a(transmute([]u8)cue_text)
	key ~=
		(u64(wrap_w) * 0x9e3779b97f4a7c15) ~
		(u64(text_sizes[.Subtitle]) << 32) ~
		(u64(shadow_off) << 48)
	if key == 0 {key = 1}
	if render_assets.sub_texture == nil || render_assets.sub_key != key {
		clear_subtitle_texture()
		tex, tw, th := build_subtitle_texture(renderer, cue_text, wrap_w, shadow_off, blur_sigma)
		if tex == nil {return true}
		render_assets.sub_texture = tex
		render_assets.sub_w, render_assets.sub_h = tw, th
		render_assets.sub_key = key
	}

	w := f32(render_assets.sub_w)
	h := f32(render_assets.sub_h)
	x := math.round((view_width - w) / 2)
	bottom_margin := safe_bottom + scaled(controls_visible ? (portrait ? 196 : 140) : 48)
	y := math.round(max(safe_top + scaled(32), view_height - bottom_margin - h))

	dst := sdl.FRect{x, y, w, h}
	if !sdl.RenderTexture(renderer, render_assets.sub_texture, nil, &dst) {return false}

	subtitle_bounds = {
		x = i32(max(0, math.floor(x) - 2)),
		y = i32(max(0, math.floor(y) - 2)),
		w = i32(math.ceil(w)) + 4,
		h = i32(math.ceil(h)) + 4,
	}
	return true
}
