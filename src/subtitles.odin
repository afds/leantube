package main

import yt "./youtube"
import "core:c"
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
subtitle_cues: [dynamic]yt.Subtitle_Cue
subtitle_generation: u32
subtitle_last_cue := -1
subtitle_bounds: sdl.Rect

clear_player_subtitles :: proc() {
	yt.subtitles_destroy(&player_subtitles)
	yt.subtitle_cues_destroy(&subtitle_cues)
	player_subtitle_index = -1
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
			subtitle_generation += 1
			subtitle_last_cue = -1
			subtitle_bounds = {}
			dirty = true
		}
		return
	}
	if index == player_subtitle_index {return}
	player_subtitle_index = index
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

draw_subtitles :: proc(controls_visible: bool) -> bool {
	subtitle_bounds = {}
	if browsing || player_subtitle_index < 0 {return true}
	idx, cue_text := active_subtitle_cue(shown_position())
	subtitle_last_cue = idx
	if cue_text == "" || fonts[.Subtitle] == nil || render_assets.text_engine == nil {return true}

	value := frame_text(fonts[.Subtitle], cue_text)
	if value == nil {return false}
	wrap_w := c.int(max(scaled(320), view_width - 2 * scaled(160)))
	if !ttf.SetTextWrapWidth(value, wrap_w) {return false}
	w, h: c.int
	if !ttf.GetTextSize(value, &w, &h) || w <= 0 || h <= 0 {return true}

	x := math.round((view_width - f32(w)) / 2)
	bottom_margin := scaled(controls_visible ? 140 : 34)
	y := math.round(max(scaled(32), view_height - bottom_margin - f32(h)))
	shadow_dy := max(f32(1), math.round(scaled(2)))

	if !ttf.SetTextColor(
		   value,
		   SUBTITLE_SHADOW[0],
		   SUBTITLE_SHADOW[1],
		   SUBTITLE_SHADOW[2],
		   SUBTITLE_SHADOW[3],
	   ) ||
	   !ttf.DrawRendererText(value, x, y + shadow_dy) {return false}
	if !ttf.SetTextColor(
		   value,
		   SUBTITLE_COLOR[0],
		   SUBTITLE_COLOR[1],
		   SUBTITLE_COLOR[2],
		   SUBTITLE_COLOR[3],
	   ) ||
	   !ttf.DrawRendererText(value, x, y) {return false}

	subtitle_bounds = {
		x = i32(max(0, math.floor(x) - 4)),
		y = i32(max(0, math.floor(y) - 4)),
		w = i32(math.ceil(f32(w))) + 8,
		h = i32(math.ceil(f32(h) + shadow_dy)) + 8,
	}
	return true
}
