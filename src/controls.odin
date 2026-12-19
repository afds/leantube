package main

import clay "../vendor/clay"
import "./model"
import sb "./sponsorblock"
import "core:c"
import "core:fmt"
import "core:slice"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

Player_Focus :: enum {
	Timeline,
	Controls,
	Channel,
}

player_focus: Player_Focus
player_control_cursor: Player_Menu = .Speed
player_controls_dismissed: bool

// Translucent black pills. Focused pills invert to solid white with dark ink.
STEPPER_FILL :: clay.Color{0, 0, 0, 128}
STEPPER_HOVER :: clay.Color{0, 0, 0, 188}
PLAYER_PILL_HEIGHT :: 54

@(private = "file")
player_pill_height :: proc() -> f32 {
	return scaled(mobile_device ? 68 : PLAYER_PILL_HEIGHT)
}
CHAPTER_GAP_COLOR :: clay.Color{0, 0, 0, 224}

TIMELINE_EXPAND_MS :: u64(150)
TIMELINE_TIP_FADE_MS :: u64(140)
TIMELINE_SEEK_GLIDE_MS :: u64(130)

Anim_Float :: struct {
	from, to, value: f32,
	started_ms:      u64,
	duration_ms:     u64,
	active:          bool,
	initialized:     bool,
}

instant_animations: bool
timeline_expand_anim: Anim_Float
timeline_tip_anim: Anim_Float
timeline_pos_anim: Anim_Float
timeline_tip_ms: f64
timeline_tip_shadow: clay.Color


timeline_tooltip_buf: [160]u8
player_toast_buf: [32]u8

// Strong ease-out: cubic-bezier(0.23, 1, 0.32, 1).
ease_out_strong :: proc(t: f32) -> f32 {
	if t <= 0 {return 0}
	if t >= 1 {return 1}
	u := t
	for _ in 0 ..< 5 {
		inv := 1 - u
		bx := 3 * inv * inv * u * 0.23 + 3 * inv * u * u * 0.32 + u * u * u
		dbx := 3 * inv * inv * 0.23 + 6 * inv * u * (0.32 - 0.23) + 3 * u * u * (1 - 0.32)
		if dbx < 1e-5 {break}
		u = clamp(u - (bx - t) / dbx, 0, 1)
	}
	inv := 1 - u
	return 1 - inv * inv * inv
}

anim_snap :: proc(a: ^Anim_Float, value: f32) {
	a.from, a.to, a.value = value, value, value
	a.active = false
	a.initialized = true
}

anim_step :: proc(a: ^Anim_Float, target: f32, duration_ms: u64, now: u64) -> f32 {
	if !a.initialized {
		anim_snap(a, target)
		return target
	}
	if target != a.to {
		if duration_ms == 0 || instant_animations {
			anim_snap(a, target)
			return target
		}
		a.from = a.value
		a.to = target
		a.started_ms = now
		a.duration_ms = duration_ms
		a.active = true
	}
	if !a.active {return a.value}
	elapsed := now >= a.started_ms ? now - a.started_ms : 0
	if elapsed >= a.duration_ms {
		a.value = a.to
		a.active = false
		return a.value
	}
	t := f32(elapsed) / f32(a.duration_ms)
	a.value = a.from + (a.to - a.from) * ease_out_strong(t)
	return a.value
}

reset_timeline_animations :: proc() {
	timeline_expand_anim = {}
	timeline_tip_anim = {}
	timeline_pos_anim = {}
	timeline_tip_ms = 0
}

timeline_animating :: proc() -> bool {
	if browsing || !player_controls_visible() {return false}
	return timeline_expand_anim.active || timeline_tip_anim.active || timeline_pos_anim.active
}

player_control_available :: proc(ctrl: Player_Menu) -> bool {
	switch ctrl {
	case .None:
		return false
	case .Speed:
		return player_rate_supported()
	case .Audio:
		return len(player_audio_tracks) > 1
	case .Subtitles:
		return len(player_subtitles) > 0
	case .Quality:
		return len(player_qualities) > 1
	case .Fullscreen:
		return player_fullscreen_supported()
	}
	return false
}

visible_player_controls :: proc(buf: ^[len(PLAYER_CONTROLS)]Player_Menu) -> []Player_Menu {
	n := 0
	for ctrl in PLAYER_CONTROLS {
		if player_control_available(ctrl) {
			buf[n] = ctrl
			n += 1
		}
	}
	return buf[:n]
}

adjust_player_volume_with_notice :: proc(delta: int) {
	vol, ok := player_adjust_volume(delta)
	if !ok {return}
	show_notice(fmt.bprintf(player_toast_buf[:], "Volume %d%%", vol))
}

@(private = "file")
step_player_speed_with_notice :: proc(delta: int) {
	if step_player_speed(delta) {
		show_notice(fmt.bprintf(player_toast_buf[:], "Speed %g×", rate))
	}
	show_player_controls()
	dirty = true
}

@(private = "file")
open_quality_or_controls :: proc() {
	if len(player_qualities) > 1 {
		open_player_menu(.Quality)
	} else {
		player_focus = .Timeline
		show_player_controls()
		dirty = true
	}
}

step_player_chapter :: proc(delta: int) -> bool {
	if len(player_chapters) < 2 || delta == 0 {return false}
	pos := shown_position()
	cur, ch, ok := chapter_at(pos)
	if !ok {return false}
	if delta > 0 {
		if cur + 1 >= len(player_chapters) {return false}
		_ = seek_to(player_chapters[cur + 1].start_ms)
		return true
	}
	if pos - ch.start_ms > 3000 {
		_ = seek_to(ch.start_ms)
	} else if cur > 0 {
		_ = seek_to(player_chapters[cur - 1].start_ms)
	} else {
		_ = seek_to(0)
	}
	return true
}

player_key :: proc(code: sdl.Keycode, window: ^sdl.Window = nil, mods: sdl.Keymod = {}) {
	if player_menu_open() {
		player_menu_key(code)
		return
	}
	plain := mods & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI) == {}
	shifted := mods & sdl.KMOD_SHIFT != {}
	chapter_mod :=
		mods & (sdl.KMOD_SHIFT | sdl.KMOD_CTRL) != {} && mods & (sdl.KMOD_ALT | sdl.KMOD_GUI) == {}
	switch code {
	case sdl.K_MEDIA_PLAY_PAUSE:
		_ = player_pause(!paused)
		show_player_controls()
		dirty = true
		return
	case sdl.K_MEDIA_PLAY:
		_ = player_pause(false)
		show_player_controls()
		dirty = true
		return
	case sdl.K_MEDIA_PAUSE:
		_ = player_pause(true)
		show_player_controls()
		dirty = true
		return
	case sdl.K_MEDIA_REWIND, sdl.K_MEDIA_FAST_FORWARD:
		player_focus = .Timeline
		queue_seek(code == sdl.K_MEDIA_FAST_FORWARD ? 10000 : -10000)
		show_player_controls()
		dirty = true
		return
	case sdl.K_MENU, sdl.K_APPLICATION:
		open_quality_or_controls()
		return
	case sdl.K_M:
		if plain && player_volume_supported() {
			if muted, ok := player_toggle_mute(); ok {
				show_notice(muted ? "Muted" : "Unmuted")
			}
		} else {
			open_quality_or_controls()
		}
		return
	case sdl.K_J, sdl.K_L:
		if plain && !shifted {
			player_focus = .Timeline
			queue_seek(code == sdl.K_L ? 10000 : -10000)
			show_player_controls()
			dirty = true
			return
		}
	case sdl.K_K:
		if plain && !shifted {
			player_focus = .Timeline
			_ = player_pause(!paused)
			show_player_controls()
			dirty = true
			return
		}
	case sdl.K_LESS, sdl.K_GREATER:
		if plain {
			step_player_speed_with_notice(code == sdl.K_GREATER ? 1 : -1)
			return
		}
	case sdl.K_COMMA, sdl.K_PERIOD:
		if plain {
			if shifted {
				step_player_speed_with_notice(code == sdl.K_PERIOD ? 1 : -1)
				return
			}
			if player_frame_step(code == sdl.K_PERIOD ? 1 : -1) {
				show_player_controls()
				dirty = true
				return
			}
		}
	case sdl.K_C:
		if plain && !shifted {
			if toggle_player_subtitles() {
				show_notice(player_subtitle_index >= 0 ? "Subtitles on" : "Subtitles off")
				show_player_controls()
				dirty = true
			}
			return
		}
	case sdl.K_0 ..= sdl.K_9:
		if plain && !shifted && duration_ms > 0 {
			player_focus = .Timeline
			_ = seek_to(duration_ms * f64(code - sdl.K_0) / 10.0)
			show_player_controls()
			dirty = true
			return
		}
	case sdl.K_HOME:
		if plain && !shifted {
			player_focus = .Timeline
			_ = seek_to(0)
			show_player_controls()
			dirty = true
			return
		}
	case sdl.K_END:
		if plain && !shifted && duration_ms > 0 {
			player_focus = .Timeline
			_ = seek_to(max(0, duration_ms - 1000))
			show_player_controls()
			dirty = true
			return
		}
	case sdl.K_LEFT, sdl.K_RIGHT:
		if chapter_mod {
			if step_player_chapter(code == sdl.K_RIGHT ? 1 : -1) {
				player_focus = .Timeline
				show_player_controls()
				dirty = true
			}
			return
		}
	}

	if code == sdl.K_ESCAPE || (!loaded && code == sdl.K_AC_BACK) {
		seek_pending = {}
		return_to_grid = true
		dirty = true
		return
	}

	if !player_controls_visible() {
		switch code {
		case sdl.K_AC_BACK:
			return_to_grid = true
		case sdl.K_RETURN, sdl.K_SPACE, sdl.K_KP_ENTER:
			player_focus = .Timeline
			_ = player_pause(!paused)
			show_player_controls()
		case sdl.K_LEFT, sdl.K_RIGHT:
			player_focus = .Timeline
			queue_seek(code == sdl.K_RIGHT ? 10000 : -10000)
			show_player_controls()
		case sdl.K_UP, sdl.K_DOWN:
			if player_volume_supported() {
				adjust_player_volume_with_notice(code == sdl.K_UP ? 5 : -5)
			} else {
				player_focus = .Timeline
				show_player_controls()
			}
		}
		dirty = true
		return
	}

	if code == sdl.K_AC_BACK {
		hide_player_controls()
		return
	}

	show_player_controls()
	switch player_focus {
	case .Timeline:
		switch code {
		case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_SPACE:
			_ = player_pause(!paused)
		case sdl.K_LEFT, sdl.K_RIGHT:
			queue_seek(code == sdl.K_RIGHT ? 10000 : -10000)
		case sdl.K_UP:
			if player_channel_id != "" {player_focus = .Channel}
		case sdl.K_DOWN:
			buf: [len(PLAYER_CONTROLS)]Player_Menu
			ctrls := visible_player_controls(&buf)
			if len(ctrls) > 0 {
				player_focus = .Controls
				if !player_control_available(player_control_cursor) {
					player_control_cursor = ctrls[0]
				}
			}
		}
	case .Controls:
		buf: [len(PLAYER_CONTROLS)]Player_Menu
		ctrls := visible_player_controls(&buf)
		if len(ctrls) == 0 {
			player_focus = .Timeline
			dirty = true
			return
		}
		cur, found := slice.linear_search(ctrls, player_control_cursor)
		if !found {cur = 0}
		switch code {
		case sdl.K_LEFT:
			player_control_cursor = ctrls[max(0, cur - 1)]
		case sdl.K_RIGHT:
			player_control_cursor = ctrls[min(len(ctrls) - 1, cur + 1)]
		case sdl.K_UP:
			player_focus = .Timeline
		case sdl.K_DOWN:
			if !paused {hide_player_controls(); return}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if ctrls[cur] == .Fullscreen {
				_ = player_toggle_fullscreen(window)
			} else {
				open_player_menu(ctrls[cur])
			}
		case sdl.K_SPACE:
			_ = player_pause(!paused)
		}
	case .Channel:
		switch code {
		case sdl.K_DOWN:
			player_focus = .Timeline
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			open_player_channel()
		case sdl.K_SPACE:
			_ = player_pause(!paused)
		}
	}
	dirty = true
}

pointer_press: Maybe(clay.Vector2)
mouse_scrubbing: bool

clear_pointer_press :: proc() {
	pointer_press = nil
	if mouse_scrubbing {
		mouse_scrubbing = false
		seek_preview = {}
	}
}

point_in_box :: proc(p: clay.Vector2, box: clay.BoundingBox) -> bool {
	return p[0] >= box.x && p[0] < box.x + box.width && p[1] >= box.y && p[1] < box.y + box.height
}

press_over :: proc(id: clay.ElementId) -> bool {
	press, ok := pointer_press.?
	if !ok {return false}
	data := clay.GetElementData(id)
	return data.found && point_in_box(press, data.boundingBox)
}

// A click or touch tap activates a control only when both press and release land
// inside it, so dragging off or onto another control cancels cleanly.
pointer_hit :: proc(id: clay.ElementId) -> bool {
	return clay.PointerOver(id) && (pointer_press == nil || press_over(id))
}

// True when neither the current pointer nor the press origin is inside id.
pointer_outside :: proc(id: clay.ElementId) -> bool {
	return !clay.PointerOver(id) && !press_over(id)
}

// Desktop hover/hold, or touch strictly while a finger is actively pressed inside id
// (clears immediately on drag past slop or release so hover never sticks).
pointer_hovered :: proc(id: clay.ElementId) -> bool {
	if touch_mode {
		if !touch.active || touch.dragging || touch.tap_suppressed || touch.long_pressed {
			return false
		}
		data := clay.GetElementData(id)
		return(
			clay.PointerOver(id) &&
			data.found &&
			point_in_box(touch.start_pos, data.boundingBox) \
		)
	}
	return pointer_hit(id)
}

timeline_point_target :: proc(x: f32) -> (target: f64, ok: bool) {
	if duration_ms <= 0 {return 0, false}
	box := clay.GetElementData(clay.ID("timeline")).boundingBox
	if box.width <= 0 {return 0, false}
	fraction := clamp((x - box.x) / box.width, 0, 1)
	return f64(fraction) * duration_ms, true
}

mouse_scrub_update :: proc(renderer: ^sdl.Renderer, x, y: f32) {
	point: clay.Vector2
	if !sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {return}
	clay.SetPointerState(point, true)
	if !browsing {show_player_controls()}
	if target, ok := timeline_point_target(point[0]); ok {
		seek_preview = {target, true}
	}
	dirty = true
}

// Direct manipulation and popup dismissal start on mouse down; buttons, links,
// cards, chips, and menu items activate on mouse up when release stays inside
// the pressed control.
pointer_down :: proc(renderer: ^sdl.Renderer, x, y: f32) {
	point: clay.Vector2
	if !sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {return}
	clear_pointer_press()
	clay.SetPointerState(point, true)
	dirty = true
	if login_screen {
		pointer_press = point
		return
	}
	if !browsing {show_player_controls()}
	if browsing {
		if card_menu {
			if !clay.PointerOver(clay.ID("card-menu")) {dismiss_card_menu(); return}
			pointer_press = point
			card_menu_pointer(false)
			return
		}
		if settings_open {
			if !clay.PointerOver(clay.ID("settings-menu")) {close_settings(); return}
			pointer_press = point
			settings_pointer(false)
			return
		}
		if account_menu {
			if !clay.PointerOver(clay.ID("account-menu")) &&
			   !clay.PointerOver(clay.ID("account")) {
				account_menu = false
				return
			}
			pointer_press = point
			controls_pointer(renderer, x, y, true, false)
			return
		}
		if search_editing {
			search_controls_press(renderer, point)
			return
		}
		if channel_sort_open {
			if !clay.PointerOver(clay.ID("channel-sort-menu")) &&
			   !clay.PointerOver(clay.ID("channel-sort")) {
				close_channel_sort()
				return
			}
			pointer_press = point
			_ = channel_pointer(false)
			return
		}
		if POINTER_CARD_HOLD {
			first, last := visible_rows()
			for i in first * grid_columns ..< min(last * grid_columns, len(catalog.videos)) {
				video := catalog.videos[i]
				if clay.PointerOver(clay.ID("watch-later", u32(i))) ||
				   clay.PointerOver(clay.ID("card-avatar", u32(i))) {break}
				if clay.PointerOver(clay.ID("video", u32(i))) && !model.video_is_channel(video) {
					selected = i
					rail_focus = false
					channel_focus = false
					begin_card_press(true, sdl.GetTicks())
					return
				}
			}
		}
		pointer_press = point
		controls_pointer(renderer, x, y, true, false)
		return
	}
	if player_menu_open() {
		if !clay.PointerOver(clay.ID("player-menu")) {close_player_menu(); return}
		pointer_press = point
		player_menu_pointer(renderer, false)
		return
	}
	if duration_ms > 0 && timeline_pointer_hit() {
		if target, ok := timeline_point_target(point[0]); ok {
			mouse_scrubbing = true
			seek_pending = {}
			seek_preview = {target, true}
			return
		}
	}
	pointer_press = point
}

pointer_up :: proc(renderer: ^sdl.Renderer, x, y: f32, clicks: u8 = 1) {
	if mouse_scrubbing {
		mouse_scrubbing = false
		point: clay.Vector2
		target := seek_preview.target_ms
		if sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {
			clay.SetPointerState(point, false)
			if t, ok := timeline_point_target(point[0]); ok {target = t}
		}
		seek_preview = {}
		_ = seek_to(target)
		if !browsing {show_player_controls()}
		dirty = true
		return
	}
	if card_press.active && card_press.pointer {
		controls_pointer(renderer, x, y, false, false)
		finish_card_press(true, sdl.GetTicks())
		return
	}
	if pointer_press != nil {
		defer pointer_press = nil
		controls_pointer(renderer, x, y, false, true, clicks = clicks)
		return
	}
	controls_pointer(renderer, x, y, false, false)
}

controls_pointer :: proc(
	renderer: ^sdl.Renderer,
	x, y: f32,
	down, activate: bool,
	right_click: bool = false,
	immediate_card: bool = false,
	clicks: u8 = 1,
) {
	point: clay.Vector2
	if !sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {return}
	clay.SetPointerState(point, down)
	dirty = true
	if login_screen {
		if activate {
			if pointer_hit(clay.ID("login-search")) {
				leave_login(sdl.GetRenderWindow(renderer))
			}
			if pointer_hit(clay.ID("login-retry")) {retry_login()}
		}
		return
	}
	if !browsing {show_player_controls()}
	if browsing {
		if card_press.active &&
		   card_press.pointer &&
		   !clay.PointerOver(clay.ID("video", u32(card_press.index))) {
			card_press.active = false
		}
		if card_menu {card_menu_pointer(activate); return}
		if settings_open {settings_pointer(activate); return}
		if account_menu {
			if pointer_hit(clay.ID("account")) || pointer_hit(clay.ID("account-close")) {
				if activate {account_menu = false; dirty = true}
				return
			}
			for _, i in auth_accounts {
				if pointer_hit(clay.ID("account-row", u32(i))) {
					account_menu_selected = i
					if activate {activate_account(i)}
					return
				}
			}
			if pointer_hit(clay.ID("add-account")) {
				account_menu_selected = len(auth_accounts)
				if activate {account_menu = false; start_login(true)}
				return
			}
			if pointer_hit(clay.ID("sign-out")) {
				account_menu_selected = len(auth_accounts) + int(len(auth_accounts) < MAX_ACCOUNTS)
				if activate {sign_out()}
				return
			}
			if activate &&
			   pointer_outside(clay.ID("account-menu")) &&
			   pointer_outside(clay.ID("account")) {
				account_menu = false
				dirty = true
			}
			return
		}
		if search_editing {
			search_controls_pointer(renderer, point, activate)
			return
		}
		if channel_sort_open {
			_ = channel_pointer(activate)
			return
		}
		rail_buf: [len(Navigation)]Navigation
		for item in config_visible_rail(&rail_buf) {
			if pointer_hit(clay.ID("navigation-item", u32(item))) {
				if activate {
					rail_focus = !touch_mode
					activate_navigation(item, sdl.GetRenderWindow(renderer))
				}
				return
			}
		}
		if channel_pointer(activate) {return}
		first, last := visible_rows()
		for i in first * grid_columns ..< min(last * grid_columns, len(catalog.videos)) {
			video := catalog.videos[i]
			wl_id := clay.ID("watch-later", u32(i))
			av_id := clay.ID("card-avatar", u32(i))
			card_id := clay.ID("video", u32(i))
			if pointer_hit(wl_id) {
				card_press.active = false
				selected = i
				rail_focus, channel_focus = false, false
				if activate {
					if search_editing {finish_search_input(sdl.GetRenderWindow(renderer))}
					toggle_watch_later(video.id)
				}
				return
			}
			if pointer_hit(av_id) {
				card_press.active = false
				selected = i
				rail_focus, channel_focus = false, false
				if activate {start_browse(model.video_channel_id(video))}
				return
			}
			if pointer_hit(card_id) && !press_over(wl_id) && !press_over(av_id) {
				selected = i
				rail_focus = false
				channel_focus = false
				if right_click {
					if search_editing {finish_search_input(sdl.GetRenderWindow(renderer))}
					if !model.video_is_channel(video) {open_card_menu()}
				} else if activate {
					if search_editing {finish_search_input(sdl.GetRenderWindow(renderer))}
					if !POINTER_CARD_HOLD || immediate_card || model.video_is_channel(video) {
						open_selected()
					} else {
						begin_card_press(true, sdl.GetTicks())
					}
				}
				break
			}
		}
		return
	}
	if player_menu_open() {
		player_menu_pointer(renderer, activate)
		return
	}
	if activate {
		if pointer_hit(clay.ID("player-channel")) {open_player_channel(); return}
		if pointer_hit(clay.ID("player-toggle")) {
			_ = player_pause(!paused)
			return
		}
		if pointer_hit(clay.ID("rate")) {open_player_menu(.Speed); return}
		if pointer_hit(clay.ID("player-audio")) {open_player_menu(.Audio); return}
		if pointer_hit(clay.ID("player-subtitles")) {open_player_menu(.Subtitles); return}
		if pointer_hit(clay.ID("quality")) {open_player_menu(.Quality); return}
		if pointer_hit(clay.ID("player-fullscreen")) {
			_ = player_toggle_fullscreen(sdl.GetRenderWindow(renderer))
			return
		}
		if pointer_press == nil && duration_ms > 0 && timeline_pointer_hit() {
			if target, ok := timeline_point_target(point[0]); ok {
				seek_to(target)
				return
			}
		}
		if !touch_mode &&
		   pointer_outside(clay.ID("controls")) &&
		   pointer_outside(clay.ID("player-header")) {
			_ = player_pause(!paused)
			if clicks >= 2 {_ = player_toggle_fullscreen(sdl.GetRenderWindow(renderer))}
		}
	}
}

// Reserve the slot before the stream reports the channel, so the title
// keeps its height and line breaks when the avatar appears.
player_channel_button :: proc() {
	if player_channel_id == "" {
		size := scaled(PLAYER_AVATAR_SIZE + 2 * 8)
		if clay.UI()(
		{layout = {sizing = {width = clay.SizingFixed(size), height = clay.SizingFixed(size)}}},
		) {}
		return
	}
	focused := !touch_mode && player_focus == .Channel && !player_menu_open()
	hovered := pointer_hovered(clay.ID("player-channel"))
	size := scaled(PLAYER_AVATAR_SIZE + 2 * 8)
	if clay.UI(clay.ID("player-channel"))(
	{
		layout = {
			sizing = {width = clay.SizingFixed(size), height = clay.SizingFixed(size)},
			padding = clay.PaddingAll(spacing(focused ? 3 : 8)),
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = focused ? COLOR_TEXT : hovered ? {COLOR_TRACK[0], COLOR_TRACK[1], COLOR_TRACK[2], COLOR_BADGE[3]} : clay.Color{},
		cornerRadius = clay.CornerRadiusAll(size / 2),
	},
	) {
		draw_avatar :: proc() {
			if clay.UI()(
			{
				layout = {
					sizing = {
						width = clay.SizingFixed(scaled(PLAYER_AVATAR_SIZE)),
						height = clay.SizingFixed(scaled(PLAYER_AVATAR_SIZE)),
					},
				},
				image = {imageData = rawptr(player_channel_avatar)},
				backgroundColor = player_channel_avatar == nil ? COLOR_SURFACE : clay.Color{},
				cornerRadius = clay.CornerRadiusAll(scaled(PLAYER_AVATAR_SIZE / 2)),
			},
			) {}
		}
		if focused {
			inner := size - 2 * scaled(3)
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingFixed(inner), height = clay.SizingFixed(inner)},
					padding = clay.PaddingAll(spacing(5)),
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = COLOR_SURFACE,
				cornerRadius = clay.CornerRadiusAll(inner / 2),
			},
			) {draw_avatar()}
		} else {
			draw_avatar()
		}
		if !touch_mode && (focused || hovered) && selected >= 0 && selected < len(catalog.videos) {
			ch_name := catalog.videos[selected].channel
			if ch_name != "" {
				if clay.UI(clay.ID("player-channel-tooltip"))(
				{
					layout = {padding = padding(16, 16, 8, 8)},
					userData = &POPUP_SHADOW,
					backgroundColor = COLOR_TEXT,
					cornerRadius = clay.CornerRadiusAll(scaled(8)),
					floating = {
						attachTo = .Parent,
						attachment = {element = .RightCenter, parent = .LeftCenter},
						offset = {-scaled(16), 0},
						zIndex = 6,
						pointerCaptureMode = .Passthrough,
					},
				},
				) {label(ch_name, .Small, COLOR_BACKGROUND)}
			}
		}
	}
}

TIMELINE_ALPHA :: 204 // 80% opacity; keep the knob solid.
TIMELINE_HEIGHT :: 44
TIMELINE_TRACK :: 6
TIMELINE_TRACK_HOVER :: 12
TIMELINE_KNOB :: 18
TIMELINE_KNOB_HOVER :: 28

@(rodata, private = "file")
PLAYER_CONTROL_NAMES := [?]string {
	"player-channel",
	"player-toggle",
	"rate",
	"player-audio",
	"player-subtitles",
	"quality",
	"player-fullscreen",
}

// Single pass for touch release: hit means press and release landed on the same control;
// touched means either press or release touched any player control (canceling video pause).
player_control_touch_state :: proc() -> (hit, touched: bool) {
	check :: proc(id: clay.ElementId, hit, touched: ^bool) {
		over := clay.PointerOver(id)
		down := press_over(id)
		if over && down {hit^ = true}
		if over || down {touched^ = true}
	}
	for name in PLAYER_CONTROL_NAMES {check(clay.ID(name), &hit, &touched)}
	if duration_ms > 0 {
		check(clay.ID("timeline"), &hit, &touched)
		check(clay.ID("timeline-knob"), &hit, &touched)
	}
	return
}

timeline_pointer_hit :: proc() -> bool {
	return pointer_hit(clay.ID("timeline")) || pointer_hit(clay.ID("timeline-knob"))
}

timeline_pointer_hovered :: proc() -> bool {
	return !touch_mode && timeline_pointer_hit()
}

timeline_hovered :: proc() -> bool {
	return timeline_pointer_hovered() || seek_preview.active || seek_pending.active
}

// The track width depends on the labels beside it, so spans are fractions of
// the track. A floating row fills the track, and a spacer moves each span.
timeline_span :: proc(
	id: clay.ElementId,
	start_ms, end_ms: f64,
	height: f32,
	color: clay.Color,
	layer: i16,
	rounded: bool = true,
) {
	fill := color
	fill[3] = TIMELINE_ALPHA
	if clay.UI()(
	{
		layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingGrow({})}},
		floating = {attachTo = .Parent, zIndex = layer, pointerCaptureMode = .Passthrough},
	},
	) {
		if clay.UI()(
		{layout = {sizing = {width = clay.SizingPercent(f32(start_ms / duration_ms))}}},
		) {}
		if clay.UI(id)(
		{
			layout = {
				sizing = {
					width = clay.SizingPercent(f32((end_ms - start_ms) / duration_ms)),
					height = clay.SizingFixed(height),
				},
			},
			backgroundColor = fill,
			// Small non-zero radius keeps sharp corners while using the same AA edge rasterizer as the track.
			cornerRadius = clay.CornerRadiusAll(rounded ? height / 2 : 0.01),
		},
		) {}
	}
}

@(private = "file")
timeline_chapter_divider :: proc(index: int, start_ms: f64, height: f32) {
	gap_w := max(f32(2), scaled(4))
	if clay.UI()(
	{
		layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingGrow({})}},
		floating = {
			attachTo = .Parent,
			offset = {-gap_w / 2, 0},
			zIndex = 3,
			pointerCaptureMode = .Passthrough,
		},
	},
	) {
		if clay.UI()(
		{layout = {sizing = {width = clay.SizingPercent(f32(start_ms / duration_ms))}}},
		) {}
		if clay.UI(clay.ID("chapter-gap", u32(index)))(
		{
			layout = {
				sizing = {width = clay.SizingFixed(gap_w), height = clay.SizingFixed(height)},
			},
			backgroundColor = CHAPTER_GAP_COLOR,
			cornerRadius = clay.CornerRadiusAll(0.01),
		},
		) {}
	}
}

@(private = "file")
timeline_tooltip :: proc(display_pos_ms: f64, now: u64) {
	if duration_ms <= 0 {
		anim_snap(&timeline_tip_anim, 0)
		return
	}
	box := clay.GetElementData(clay.ID("timeline")).boundingBox
	if box.width <= 0 {return}
	active := timeline_hovered()
	if active {
		if seek_preview.active {
			timeline_tip_ms = seek_preview.target_ms
		} else if seek_pending.active {
			timeline_tip_ms = seek_pending.target_ms
		} else if timeline_pointer_hovered() {
			ptr := clay.GetPointerState().position
			frac := clamp((ptr[0] - box.x) / box.width, 0, 1)
			timeline_tip_ms = f64(frac) * duration_ms
		}
	}
	tip_t := anim_step(&timeline_tip_anim, active ? 1 : 0, TIMELINE_TIP_FADE_MS, now)
	if tip_t <= 0.01 {return}

	label_ms := clamp(timeline_tip_ms, 0, duration_ms)
	pos_ms :=
		seek_pending.active && !seek_preview.active && !timeline_pointer_hovered() ? clamp(display_pos_ms, 0, duration_ms) : label_ms
	time_buf: [16]u8
	time_str := model.format_time(time_buf[:], label_ms)
	tooltip_text: string
	if _, ch, ok := chapter_at(label_ms); ok && ch.title != "" {
		tooltip_text = fmt.bprintf(timeline_tooltip_buf[:], "%s · %s", time_str, ch.title)
	} else {
		tooltip_text = fmt.bprintf(timeline_tooltip_buf[:], "%s", time_str)
	}
	// Measure exact pill width so the tooltip stays centered on the knob across the full track.
	max_tip_w := min(box.width, scaled(560))
	pad_x := scaled(14)
	tip_w := min(max_tip_w, scaled(76))
	if fonts[.Caption] != nil && len(tooltip_text) > 0 {
		tw: c.int
		if ttf.GetStringSize(
			fonts[.Caption],
			raw_data(tooltip_text),
			c.size_t(len(tooltip_text)),
			&tw,
			nil,
		) {
			tip_w = min(max_tip_w, f32(tw) + 2 * pad_x)
		}
	}
	half_w := tip_w * 0.5
	frac := f32(pos_ms / duration_ms)
	// Clamp to the screen margins, not the narrow timeline edges, so the tooltip
	// stays centered over the knob across the full length of the track.
	screen_pad := mobile_portrait() ? scaled(24) : scaled(48)
	min_x := max(screen_pad, safe_left + scaled(16)) + half_w
	max_x := view_width - max(screen_pad, safe_right + scaled(16)) - half_w
	knob_x := box.x + frac * box.width
	offset_x := clamp(knob_x, min_x, max(min_x, max_x)) - box.x
	lift := scaled(6) * (1 - tip_t)
	bg := COLOR_SURFACE
	bg[3] = COLOR_SURFACE[3] * tip_t
	fg := COLOR_TEXT
	fg[3] = COLOR_TEXT[3] * tip_t
	timeline_tip_shadow = {0, 0, 0, POPUP_SHADOW[3] * tip_t}
	if clay.UI(clay.ID("timeline-tooltip"))(
	{
		layout = {
			sizing = {width = clay.SizingFit({max = max_tip_w})},
			padding = padding(14, 14, 6, 6),
			childAlignment = {x = .Center, y = .Center},
		},
		userData = &timeline_tip_shadow,
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(scaled(10)),
		floating = {
			attachTo = .Parent,
			attachment = {element = .CenterBottom, parent = .LeftTop},
			offset = {offset_x, -scaled(8) + lift},
			zIndex = 8,
			pointerCaptureMode = .Passthrough,
		},
	},
	) {
		if clay.UI()(
		{layout = {sizing = {width = clay.SizingFit({})}}, clip = {horizontal = true}},
		) {
			label(tooltip_text, .Caption, fg)
		}
	}
}

// The track is wide and the knob marks the position; a click seeks to it.
timeline_bar :: proc() {
	now := sdl.GetTicks()
	track_color := COLOR_TRACK
	track_color[3] = TIMELINE_ALPHA
	expand := anim_step(&timeline_expand_anim, timeline_hovered() ? 1 : 0, TIMELINE_EXPAND_MS, now)
	height := scaled(TIMELINE_TRACK + (TIMELINE_TRACK_HOVER - TIMELINE_TRACK) * expand)
	knob := scaled(TIMELINE_KNOB + (TIMELINE_KNOB_HOVER - TIMELINE_KNOB) * expand)

	raw_pos := duration_ms > 0 ? clamp(shown_position(), 0, duration_ms) : 0
	position: f64
	if duration_ms > 0 {
		if seek_pending.active && !seek_preview.active {
			if !timeline_pos_anim.initialized {
				anim_snap(
					&timeline_pos_anim,
					f32(clamp(model.display_position(timeline), 0, duration_ms)),
				)
			}
			position = f64(
				anim_step(&timeline_pos_anim, f32(raw_pos), TIMELINE_SEEK_GLIDE_MS, now),
			)
		} else {
			anim_snap(&timeline_pos_anim, f32(raw_pos))
			position = raw_pos
		}
		position = clamp(position, 0, duration_ms)
	} else {
		anim_snap(&timeline_pos_anim, 0)
	}

	if clay.UI(clay.ID("timeline"))(
	{
		layout = {
			sizing = {
				width = clay.SizingGrow({}),
				height = clay.SizingFixed(scaled(mobile_device ? 72 : TIMELINE_HEIGHT)),
			},
			childAlignment = {y = .Center},
		},
	},
	) {
		timeline_tooltip(position, now)
		if clay.UI(clay.ID("timeline-track"))(
		{
			layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(height)}},
			backgroundColor = track_color,
			cornerRadius = clay.CornerRadiusAll(height / 2),
		},
		) {
			if duration_ms > 0 {
				start := clamp(timeline.buffer_start_ms, 0, duration_ms)
				end := clamp(timeline.buffer_end_ms, start, duration_ms)
				if end >
				   start {timeline_span(clay.ID("timeline-buffered"), start, end, height, COLOR_BUFFERED, 1)}
				for segment, i in sponsor_segments {
					if sb.can_skip(segment, duration_ms) {
						timeline_span(
							clay.ID("sponsor-marker", u32(i)),
							max(0, segment.start_ms),
							min(duration_ms, segment.end_ms),
							height,
							COLOR_SPONSOR,
							2,
							false,
						)
					}
				}
				if position >
				   0 {timeline_span(clay.ID("timeline-progress"), 0, position, height, COLOR_ACCENT, 2)}
				if len(player_chapters) >= 2 {
					for ch, i in player_chapters {
						if i == 0 || ch.start_ms <= 0 || ch.start_ms >= duration_ms {continue}
						timeline_chapter_divider(i, ch.start_ms, height)
					}
				}
				if clay.UI()(
				{
					layout = {
						sizing = {width = clay.SizingGrow({}), height = clay.SizingGrow({})},
						childAlignment = {y = .Center},
					},
					floating = {
						attachTo = .Parent,
						offset = {-knob / 2, 0},
						zIndex = 4,
						pointerCaptureMode = .Passthrough,
					},
				},
				) {
					if clay.UI()(
					{
						layout = {
							sizing = {width = clay.SizingPercent(f32(position / duration_ms))},
						},
					},
					) {}
					if clay.UI(clay.ID("timeline-knob"))(
					{
						layout = {
							sizing = {
								width = clay.SizingFixed(knob),
								height = clay.SizingFixed(knob),
							},
						},
						backgroundColor = COLOR_ACCENT,
						cornerRadius = clay.CornerRadiusAll(knob / 2),
					},
					) {}
				}
			}
		}
	}
}

// Labels centre their line box, which puts digits below the row centre.
// Lift the ink to the centre of the track and the icons.
digits_label :: proc(text: string, color: clay.Color = COLOR_TEXT) {
	if clay.UI()(
	{layout = {padding = {bottom = u16(max(0, 2 * digit_ink_shift[.Body]))}}},
	) {label(text, .Body, color)}
}

@(private = "file")
player_icon_pill :: proc(id: clay.ElementId, glyph: Icon, ctrl: Player_Menu, lit: bool) {
	focused :=
		(!touch_mode && player_focus == .Controls && player_control_cursor == ctrl) ||
		player_menu == ctrl
	hovered := pointer_hovered(id)
	bg := focused ? COLOR_TEXT : hovered ? STEPPER_HOVER : STEPPER_FILL
	tint: ^clay.Color
	if focused {
		tint = &TINT_DARK
	} else if !lit && !hovered {
		tint = &TINT_MUTED
	}
	h := player_pill_height()
	if clay.UI(id)(
	{
		layout = {
			sizing = {width = clay.SizingFixed(h), height = clay.SizingFixed(h)},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(h / 2),
	},
	) {icon(glyph, glyph == .Captions ? 34 : 30, tint)}
}

@(private = "file")
player_text_pill :: proc(
	id: clay.ElementId,
	text: string,
	ctrl: Player_Menu,
	selectable: bool,
	lit: bool,
) {
	focused :=
		selectable &&
		((!touch_mode && player_focus == .Controls && player_control_cursor == ctrl) ||
				player_menu == ctrl)
	hovered := selectable && pointer_hovered(id)
	bg :=
		focused ? COLOR_TEXT : hovered ? STEPPER_HOVER : lit ? COLOR_CONTROL : selectable ? STEPPER_FILL : clay.Color{}
	fg := focused ? COLOR_BACKGROUND : (lit || hovered) ? COLOR_TEXT : COLOR_MUTED
	h := player_pill_height()
	if clay.UI(id)(
	{
		layout = {
			sizing = {
				width = clay.SizingFit({min = scaled(mobile_device ? 80 : 72)}),
				height = clay.SizingFixed(h),
			},
			padding = padding(14, 14, 0, 0),
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(h / 2),
	},
	) {
		if text != "" {digits_label(text, fg)}
	}
}

@(private = "file")
player_toggle_button :: proc() {
	toggle_hovered := pointer_hovered(clay.ID("player-toggle"))
	h := player_pill_height()
	if clay.UI(clay.ID("player-toggle"))(
	{
		layout = {
			sizing = {width = clay.SizingFixed(h), height = clay.SizingFixed(h)},
			padding = {left = paused ? spacing(3) : 0},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = toggle_hovered ? STEPPER_HOVER : STEPPER_FILL,
		cornerRadius = clay.CornerRadiusAll(h / 2),
	},
	) {icon(paused ? .Play : .Pause, 28)}
}

@(private = "file")
player_action_pills :: proc(speed, quality: string) {
	if speed != "" {
		player_text_pill(clay.ID("rate"), speed, .Speed, true, rate != 1)
	}
	if len(player_audio_tracks) > 1 {
		player_icon_pill(clay.ID("player-audio"), .Audio_Lines, .Audio, player_audio_index > 0)
	}
	if len(player_subtitles) > 0 {
		player_icon_pill(
			clay.ID("player-subtitles"),
			.Captions,
			.Subtitles,
			player_subtitle_index >= 0,
		)
	}
	if quality != "" {
		player_text_pill(clay.ID("quality"), quality, .Quality, len(player_qualities) > 1, false)
	}
	if player_fullscreen_supported() {
		player_icon_pill(
			clay.ID("player-fullscreen"),
			player_is_fullscreen() ? .Minimize : .Maximize,
			.Fullscreen,
			false,
		)
	}
}

player_layout :: proc(elapsed, total, speed, quality: string) {
	portrait := mobile_portrait()
	side_pad := portrait ? spacing(24) : spacing(48)
	pad_l := u16(safe_left) + side_pad
	pad_r := u16(safe_right) + side_pad
	pad_t := max(spacing(portrait ? 16 : 32), u16(safe_top) + spacing(16))
	pad_b := max(u16(safe_bottom), portrait ? spacing(12) : 0) + spacing(portrait ? 16 : 32)
	if clay.UI(clay.ID("root"))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({}), height = clay.SizingGrow({})},
			layoutDirection = .TopToBottom,
		},
	},
	) {
		if !loaded {centered_spinner()}
		if clay.UI(clay.ID("player-header"))(
		{
			layout = {
				sizing = {width = clay.SizingGrow({}), height = clay.SizingFit({})},
				padding = {pad_l, pad_r, pad_t, spacing(portrait ? 16 : 32)},
				childGap = spacing(portrait ? 16 : 24),
				childAlignment = {y = .Center},
			},
		},
		) {
			if clay.UI()(
			{layout = {sizing = {width = clay.SizingGrow({})}}, clip = {horizontal = true}},
			) {
				if selected >= 0 && selected < len(catalog.videos) {
					title_style: Text_Style =
						portrait ? .Small : (mobile_device ? .Body : .Player_Title)
					label(catalog.videos[selected].title, title_style, wrap = .Words)
				}
			}
			player_channel_button()
		}
		if clay.UI()({layout = {sizing = {height = clay.SizingGrow({})}}}) {}
		if !resolving {
			if portrait {
				// Two rows on portrait phones: full-width timeline above thumb-sized action pills.
				if clay.UI(clay.ID("controls"))(
				{
					layout = {
						sizing = {width = clay.SizingGrow({})},
						layoutDirection = .TopToBottom,
						padding = {pad_l, pad_r, spacing(16), pad_b},
						childGap = spacing(16),
					},
				},
				) {
					if clay.UI()(
					{
						layout = {
							sizing = {width = clay.SizingGrow({})},
							childGap = spacing(14),
							childAlignment = {y = .Center},
						},
					},
					) {
						digits_label(elapsed)
						timeline_bar()
						digits_label(total, COLOR_MUTED)
					}
					if clay.UI()(
					{
						layout = {
							sizing = {width = clay.SizingGrow({})},
							childGap = spacing(12),
							childAlignment = {y = .Center},
						},
					},
					) {
						player_toggle_button()
						if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
						player_action_pills(speed, quality)
					}
				}
			} else if clay.UI(clay.ID("controls"))(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					padding = {pad_l, pad_r, spacing(24), pad_b},
					childGap = spacing(18),
					childAlignment = {y = .Center},
				},
			},
			) {
				player_toggle_button()
				digits_label(elapsed)
				timeline_bar()
				digits_label(total, COLOR_MUTED)
				player_action_pills(speed, quality)
			}
		}
		if player_menu_open() {player_menu_layout()}
	}
}

// Playing controls fade out after a few quiet seconds and any input revives them.
// A zero deadline means hidden.
PLAYER_CONTROLS_MS :: 3000
controls_until: u64

show_player_controls :: proc() {
	player_controls_dismissed = false
	controls_until = sdl.GetTicks() + PLAYER_CONTROLS_MS
}

hide_player_controls :: proc() {
	player_controls_dismissed = true
	controls_until = 0
	clear_pointer_press()
	seek_pending = {}
	seek_preview = {}
	player_focus = .Timeline
	reset_timeline_animations()
	dirty = true
}

player_controls_visible :: proc() -> bool {
	if !loaded || player_menu_open() || seek_pending.active || seek_preview.active {return true}
	if player_controls_dismissed {return false}
	return(
		paused ||
		sdl.GetTicks() < controls_until ||
		clay.PointerOver(clay.ID("controls")) ||
		clay.PointerOver(clay.ID("player-header")) \
	)
}

expire_player_controls :: proc() {
	if browsing || controls_until == 0 || player_controls_visible() {return}
	controls_until = 0
	player_focus = .Timeline
	dirty = true
}
