package main

import clay "../vendor/clay"
import "./model"
import yt "./youtube"
import "core:fmt"
import "core:math"
import "core:strings"
import sdl "vendor:sdl3"

Player_Menu :: enum {
	None,
	Speed,
	Audio,
	Subtitles,
	Quality,
	Fullscreen,
}

@(rodata)
PLAYER_SPEEDS := [7]f64{0.5, 0.75, 1, 1.25, 1.5, 1.75, 2}
@(rodata)
PLAYER_SPEED_LABELS := [7]string{"0.5×", "0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"}
@(rodata)
PLAYER_CONTROLS := [5]Player_Menu{.Speed, .Audio, .Subtitles, .Quality, .Fullscreen}
@(rodata)
PLAYER_MENU_TITLES := [Player_Menu]string {
	.None       = "",
	.Speed      = "Speed",
	.Audio      = "Audio",
	.Subtitles  = "Subtitles",
	.Quality    = "Quality",
	.Fullscreen = "Fullscreen",
}

player_qualities: [dynamic]yt.Video_Quality
player_quality_labels: [dynamic]string
player_quality_index := -1

player_audio_tracks: [dynamic]yt.Audio_Track
player_audio_index := -1
player_audio_url: string

player_chapters: [dynamic]yt.Chapter

player_stream_client: string
player_stream_duration_ms: f64

player_menu: Player_Menu
player_menu_selected: int
player_menu_focus_pending: bool

// Used by the desktop libmpv playback loop to reload at the same timestamp.
pending_stream_switch: bool
// Queued by keyboard input so key() does not require a renderer parameter.
requested_quality_index := -1
requested_audio_index := -1

player_menu_count_buf: [24]u8

player_menu_open :: proc() -> bool {return player_menu != .None}

clear_player_qualities :: proc() {
	yt.qualities_destroy(&player_qualities)
	for text in player_quality_labels {delete(text)}
	delete(player_quality_labels)
	player_quality_labels = nil
	yt.audio_tracks_destroy(&player_audio_tracks)
	player_audio_index = -1
	delete(player_audio_url)
	player_audio_url = ""
	yt.chapters_destroy(&player_chapters)
	clear_player_subtitles()
	player_stream_client = ""
	player_stream_duration_ms = 0
	player_quality_index = -1
	player_menu = .None
	player_menu_selected = 0
	player_menu_focus_pending = false
	pending_stream_switch = false
	requested_quality_index = -1
	requested_audio_index = -1
	player_focus = .Timeline
	player_control_cursor = .Speed
	player_controls_dismissed = false
	reset_timeline_animations()
}

set_player_stream_qualities :: proc(stream: ^yt.Stream) {
	clear_player_qualities()
	player_qualities = stream.qualities
	stream.qualities = nil
	player_audio_tracks = stream.audio_tracks
	stream.audio_tracks = nil
	set_player_subtitles(&stream.subtitles)
	player_chapters = stream.chapters
	stream.chapters = nil
	player_audio_url = strings.clone(stream.audio_url)
	player_stream_client = stream.client
	player_stream_duration_ms = stream.duration_ms
	player_quality_labels = make([dynamic]string, 0, len(player_qualities))
	for q, i in player_qualities {
		append(&player_quality_labels, model.quality_option_label(q.width, q.height, q.fps, q.hdr))
		if q.url == stream.url ||
		   (player_quality_index < 0 && q.width == stream.width && q.height == stream.height) {
			player_quality_index = i
		}
	}
	if player_quality_index < 0 && len(player_qualities) > 0 {player_quality_index = 0}
	for tr, i in player_audio_tracks {
		if tr.url == stream.audio_url {
			player_audio_index = i
			break
		}
	}
	if player_audio_index < 0 && len(player_audio_tracks) > 0 {player_audio_index = 0}
}

chapter_at :: proc(pos_ms: f64) -> (index: int, chapter: yt.Chapter, ok: bool) {
	if len(player_chapters) < 2 {return -1, {}, false}
	idx := 0
	for ch, i in player_chapters {
		if pos_ms >= ch.start_ms {idx = i} else {break}
	}
	return idx, player_chapters[idx], true
}

step_player_speed :: proc(delta: int) -> bool {
	if !player_rate_supported() || delta == 0 {return false}
	idx := clamp(player_speed_index(rate) + delta, 0, len(PLAYER_SPEEDS) - 1)
	next := PLAYER_SPEEDS[idx]
	if next == rate {return false}
	if !player_rate(next) {return false}
	rate = next
	dirty = true
	return true
}

player_speed_index :: proc(value: f64) -> int {
	best := 2
	best_diff := math.abs(value - PLAYER_SPEEDS[2])
	for speed, i in PLAYER_SPEEDS {
		diff := math.abs(value - speed)
		if diff < best_diff {
			best, best_diff = i, diff
		}
	}
	return best
}

player_menu_count :: proc(menu: Player_Menu = player_menu) -> int {
	switch menu {
	case .None, .Fullscreen:
		return 0
	case .Speed:
		return len(PLAYER_SPEEDS)
	case .Audio:
		return len(player_audio_tracks)
	case .Subtitles:
		return len(player_subtitles) + 1
	case .Quality:
		return len(player_qualities)
	}
	return 0
}

player_menu_active_index :: proc(menu: Player_Menu = player_menu) -> int {
	switch menu {
	case .None, .Fullscreen:
		return -1
	case .Speed:
		return player_speed_index(rate)
	case .Audio:
		return player_audio_index
	case .Subtitles:
		return player_subtitle_index + 1
	case .Quality:
		return player_quality_index
	}
	return -1
}

open_player_menu :: proc(menu: Player_Menu) {
	switch menu {
	case .None, .Fullscreen:
		return
	case .Speed:
		if !player_rate_supported() {return}
		player_control_cursor = .Speed
	case .Audio:
		if len(player_audio_tracks) <= 1 {return}
		player_control_cursor = .Audio
	case .Subtitles:
		if len(player_subtitles) == 0 {return}
		player_control_cursor = .Subtitles
	case .Quality:
		if len(player_qualities) <= 1 {return}
		player_control_cursor = .Quality
	}
	player_menu = menu
	player_focus = .Controls
	count := player_menu_count(menu)
	player_menu_selected = clamp(player_menu_active_index(menu), 0, max(0, count - 1))
	player_menu_focus_pending = true
	show_player_controls()
	dirty = true
}

close_player_menu :: proc() {
	if player_menu == .None {return}
	player_menu = .None
	show_player_controls()
	dirty = true
}


@(private = "file")
build_switch_stream :: proc() -> (stream: yt.Stream, ok: bool) {
	if player_quality_index < 0 || player_quality_index >= len(player_qualities) {return {}, false}
	q := player_qualities[player_quality_index]
	return yt.Stream {
			url = q.url,
			width = q.width,
			height = q.height,
			fps = q.fps,
			is_pq = q.is_pq,
			audio_url = player_audio_url,
			duration_ms = player_stream_duration_ms > 0 ? player_stream_duration_ms : duration_ms,
			client = player_stream_client,
		},
		true
}

select_player_quality :: proc(index: int, renderer: ^sdl.Renderer = nil) {
	player_menu = .None
	show_player_controls()
	if index < 0 || index >= len(player_qualities) {dirty = true; return}
	if index == player_quality_index {dirty = true; return}
	player_quality_index = index
	q := player_qualities[index]
	stream_width, stream_height = q.width, q.height
	if next, ok := build_switch_stream(); ok {
		switch_player_quality(next, renderer)
	}
	dirty = true
}

select_player_audio :: proc(index: int, renderer: ^sdl.Renderer = nil) {
	player_menu = .None
	show_player_controls()
	if index < 0 || index >= len(player_audio_tracks) {dirty = true; return}
	if index == player_audio_index {dirty = true; return}
	player_audio_index = index
	delete(player_audio_url)
	player_audio_url = strings.clone(player_audio_tracks[index].url)
	if next, ok := build_switch_stream(); ok {
		switch_player_quality(next, renderer)
	}
	dirty = true
}

select_player_menu_item :: proc(index: int, renderer: ^sdl.Renderer = nil) {
	menu := player_menu
	count := player_menu_count(menu)
	if index < 0 || index >= count {
		close_player_menu()
		return
	}
	switch menu {
	case .None, .Fullscreen:
	case .Speed:
		next := PLAYER_SPEEDS[index]
		if next != rate && player_rate(next) {rate = next}
		player_menu = .None
		show_player_controls()
		dirty = true
	case .Subtitles:
		select_player_subtitle(index - 1)
		player_menu = .None
		show_player_controls()
		dirty = true
	case .Audio:
		if renderer != nil {
			select_player_audio(index, renderer)
		} else {
			requested_audio_index = index
			player_menu = .None
			show_player_controls()
			dirty = true
		}
	case .Quality:
		if renderer != nil {
			select_player_quality(index, renderer)
		} else {
			requested_quality_index = index
			player_menu = .None
			show_player_controls()
			dirty = true
		}
	}
}

apply_pending_quality :: proc(renderer: ^sdl.Renderer) {
	if requested_quality_index >= 0 {
		index := requested_quality_index
		requested_quality_index = -1
		select_player_quality(index, renderer)
	}
	if requested_audio_index >= 0 {
		index := requested_audio_index
		requested_audio_index = -1
		select_player_audio(index, renderer)
	}
}

player_menu_key :: proc(code: sdl.Keycode) {
	count := player_menu_count()
	if count == 0 {close_player_menu(); return}
	switch code {
	case sdl.K_ESCAPE, sdl.K_AC_BACK, sdl.K_M, sdl.K_MENU, sdl.K_APPLICATION:
		close_player_menu()
	case sdl.K_UP:
		player_menu_selected = max(0, player_menu_selected - 1)
		player_menu_focus_pending = true
		show_player_controls()
		dirty = true
	case sdl.K_DOWN:
		player_menu_selected = min(count - 1, player_menu_selected + 1)
		player_menu_focus_pending = true
		show_player_controls()
		dirty = true
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		select_player_menu_item(player_menu_selected)
	case sdl.K_SPACE, sdl.K_MEDIA_PLAY_PAUSE:
		_ = player_pause(!paused)
		show_player_controls()
		dirty = true
	case sdl.K_MEDIA_PLAY:
		_ = player_pause(false)
		show_player_controls()
		dirty = true
	case sdl.K_MEDIA_PAUSE:
		_ = player_pause(true)
		show_player_controls()
		dirty = true
	}
}

player_menu_pointer :: proc(renderer: ^sdl.Renderer, activate: bool) {
	if activate && pointer_outside(clay.ID("player-menu")) {
		close_player_menu()
		return
	}
	count := player_menu_count()
	for i in 0 ..< count {
		if pointer_hit(clay.ID("player-menu-option", u32(i))) {
			player_menu_selected = i
			if activate {select_player_menu_item(i, renderer)}
			return
		}
	}
}


@(private = "file")
player_menu_row_info :: proc(menu: Player_Menu, i: int) -> (text, badge: string) {
	switch menu {
	case .None, .Fullscreen:
	case .Speed:
		return PLAYER_SPEED_LABELS[i], PLAYER_SPEEDS[i] == 1 ? "Normal" : ""
	case .Audio:
		tr := player_audio_tracks[i]
		b := tr.is_original ? "Original" : tr.is_descriptive ? "Descriptive" : ""
		return tr.label, b
	case .Subtitles:
		if i == 0 {return "Off", ""}
		sub := player_subtitles[i - 1]
		return sub.label, sub.is_auto ? "Auto" : ""
	case .Quality:
		return player_quality_labels[i], ""
	}
	return "", ""
}

player_menu_layout :: proc() {
	count := player_menu_count()
	if player_menu == .None || count == 0 {return}
	panel_w: f32 = (player_menu == .Audio || player_menu == .Subtitles) ? 380 : 280
	max_list_h := max(scaled(72), view_height - scaled(240))
	active_idx := player_menu_active_index()
	portrait := mobile_portrait()
	max_w := safe_width() - scaled(portrait ? 48 : 96)
	bottom_off := safe_bottom + scaled(portrait ? 168 : 108)
	right_off := safe_right + scaled(portrait ? 24 : 48)
	radius := scaled(20)
	max_panel_h := view_height - safe_top - bottom_off - scaled(32)
	if clay.UI(clay.ID("player-menu"))(
	{
		layout = {
			sizing = {
				width = clay.SizingFixed(min(scaled(panel_w), max_w)),
				height = clay.SizingFit({max = max_panel_h}),
			},
			padding = clay.PaddingAll(1),
		},
		userData = &POPUP_SHADOW,
		backgroundColor = COLOR_BORDER,
		cornerRadius = clay.CornerRadiusAll(radius),
		floating = {
			attachTo = .Root,
			attachment = {element = .RightBottom, parent = .RightBottom},
			offset = {-right_off, -bottom_off},
			zIndex = 11,
		},
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {
					width = clay.SizingGrow({}),
					height = clay.SizingFit({max = max_panel_h - 2}),
				},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(spacing(16)),
				childGap = spacing(8),
			},
			backgroundColor = COLOR_SURFACE,
			cornerRadius = clay.CornerRadiusAll(max(0, radius - 1)),
		},
		) {
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					padding = padding(12, 12, 4, 4),
					childAlignment = {y = .Center},
				},
			},
			) {
				if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {
					label(PLAYER_MENU_TITLES[player_menu], .Caption, COLOR_MUTED)
				}
				if !touch_mode {
					counter := fmt.bprintf(
						player_menu_count_buf[:],
						"%d / %d",
						player_menu_selected + 1,
						count,
					)
					label(counter, .Caption, COLOR_MUTED)
				}
			}
			if clay.UI(clay.ID("player-menu-scroll"))(
			{
				layout = {
					sizing = {
						width = clay.SizingGrow({}),
						height = clay.SizingFit({max = max_list_h}),
					},
					layoutDirection = .TopToBottom,
					childGap = spacing(4),
				},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			},
			) {
				for i in 0 ..< count {
					option_label, badge := player_menu_row_info(player_menu, i)
					focused := !touch_mode && player_menu_selected == i
					active := active_idx == i
					hovered := pointer_hovered(clay.ID("player-menu-option", u32(i)))
					text_color := focused ? COLOR_BACKGROUND : COLOR_TEXT
					if clay.UI(clay.ID("player-menu-option", u32(i)))(
					{
						layout = {
							sizing = {
								width = clay.SizingGrow({}),
								height = clay.SizingFixed(scaled(mobile_device ? 68 : 52)),
							},
							padding = padding(16, 16, 0, 0),
							childGap = spacing(10),
							childAlignment = {y = .Center},
						},
						backgroundColor = focused ? COLOR_TEXT : hovered ? COLOR_HOVER : COLOR_SURFACE,
						cornerRadius = clay.CornerRadiusAll(scaled(10)),
					},
					) {
						if clay.UI()(
						{
							layout = {sizing = {width = clay.SizingGrow({})}},
							clip = {horizontal = true},
						},
						) {
							label(option_label, .Small, text_color)
						}
						if badge != "" {
							badge_bg :=
								focused ? clay.Color{0, 0, 0, 32} : clay.Color{255, 255, 255, 24}
							badge_fg := focused ? COLOR_BACKGROUND : COLOR_MUTED
							if clay.UI()(
							{
								layout = {
									padding = padding(8, 8, 3, 3),
									childAlignment = {x = .Center, y = .Center},
								},
								backgroundColor = badge_bg,
								cornerRadius = clay.CornerRadiusAll(scaled(6)),
							},
							) {label(badge, .Caption, badge_fg)}
						}
						if active {
							icon(.Check, 22, focused ? &TINT_DARK : nil)
						}
					}
				}
			}
		}
	}
}
