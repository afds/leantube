#+build linux:default amd64, linux:default arm64
package main

import clay "../vendor/clay"
import "./model"
import "core:math"
import sdl "vendor:sdl3"

@(private = "file")
send_finger :: proc(
	renderer: ^sdl.Renderer,
	kind: sdl.EventType,
	px, py: f32,
	finger: sdl.FingerID = 1,
	timestamp_ns: u64 = 0,
) {
	ev: sdl.Event
	ev.tfinger = {
		type      = kind,
		timestamp = timestamp_ns,
		touchID   = 1,
		fingerID  = finger,
		x         = px / view_width,
		y         = py / view_height,
		pressure  = kind == .FINGER_UP || kind == .FINGER_CANCELED ? 0 : 1,
	}
	_ = handle_event(renderer, ev)
}

check_touch_ui :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) {
	saved_selected := selected
	saved_browsing, saved_loaded, saved_paused := browsing, loaded, paused
	saved_duration, saved_timeline := duration_ms, timeline
	saved_controls := controls_until
	saved_touch_mode := touch_mode
	defer {
		stop_touch()
		touch_mode = saved_touch_mode
		close_card_menu()
		browsing, loaded, paused = saved_browsing, saved_loaded, saved_paused
		duration_ms, timeline = saved_duration, saved_timeline
		controls_until = saved_controls
		selected = saved_selected
		clay.SetPointerState({-1, -1}, false)
		assert(render(renderer))
	}

	browsing, loaded, paused = true, false, false
	selected = 0
	if scroll := clay.GetScrollContainerData(clay.ID("library-scroll")); scroll.found {
		scroll.scrollPosition^ = {}
	}
	assert(render(renderer))

	card0 := clay.GetElementData(clay.ID("video", 0)).boundingBox
	cx, cy := card0.x + card0.width / 2, card0.y + card0.height / 2

	// Synthesized mouse events from touch (TOUCH_MOUSEID) must be ignored.
	synth: sdl.Event
	synth.button = {
		type   = .MOUSE_BUTTON_DOWN,
		which  = sdl.TOUCH_MOUSEID,
		button = sdl.BUTTON_LEFT,
		x      = cx,
		y      = cy,
	}
	_ = handle_event(renderer, synth)
	assert(browsing && !loaded, "TOUCH_MOUSEID mouse click must be ignored")

	// Vertical drag scrolls directly, flick coasts via OverScroller, and coast-tap only stops scroll.
	t0 := u64(1_000_000_000)
	send_finger(renderer, .FINGER_DOWN, cx, cy + scaled(200), 1, t0)
	send_finger(renderer, .FINGER_MOTION, cx, cy + scaled(200) - scaled(30), 1, t0 + 16_000_000)
	send_finger(renderer, .FINGER_MOTION, cx, cy + scaled(200) - scaled(180), 1, t0 + 48_000_000)
	send_finger(renderer, .FINGER_UP, cx, cy + scaled(200) - scaled(180), 1, t0 + 56_000_000)
	scroll_after_drag := clay.GetScrollContainerData(clay.ID("library-scroll")).scrollPosition^[1]
	assert(
		scroll_after_drag < -scaled(100) && browsing && !loaded && touch.inertia_active,
		"drag flick must scroll and start inertia without opening a video",
	)
	apply_touch_inertia(touch.inertia_start_ns + 50_000_000)
	assert(
		clay.GetScrollContainerData(clay.ID("library-scroll")).scrollPosition^[1] <
		scroll_after_drag,
		"inertia must continue scrolling",
	)
	send_finger(renderer, .FINGER_DOWN, cx, cy)
	send_finger(renderer, .FINGER_UP, cx, cy)
	assert(
		!touch.inertia_active && browsing && !loaded,
		"tap while coasting must only stop scroll",
	)

	// Touch mode hides idle card selection highlight; long-press opens card menu and keeps it on release.
	clay.GetScrollContainerData(clay.ID("library-scroll")).scrollPosition^ = {}
	assert(render(renderer))
	card0 = clay.GetElementData(clay.ID("video", 0)).boundingBox
	cx, cy = card0.x + card0.width / 2, card0.y + card0.height / 2
	red: u8
	assert(
		sdl.ReadSurfacePixel(
			surface,
			i32(card0.x + scaled(24)),
			i32(card0.y + card0.height - scaled(6)),
			&red,
			nil,
			nil,
			nil,
		),
	)
	assert(red == u8(COLOR_BACKGROUND[0]), "idle touch mode must not highlight the selected card")
	send_finger(renderer, .FINGER_DOWN, cx, cy)
	poll_card_press(touch.started_ms + CARD_HOLD_MS)
	send_finger(renderer, .FINGER_UP, cx, cy)
	assert(
		card_menu && browsing && !loaded,
		"long-press must open card menu and keep it on release",
	)
	close_card_menu()

	tap :: proc(renderer: ^sdl.Renderer, x, y: f32) {
		send_finger(renderer, .FINGER_DOWN, x, y)
		send_finger(renderer, .FINGER_UP, x, y)
	}
	drag :: proc(renderer: ^sdl.Renderer, x1, y1, x2, y2: f32) {
		send_finger(renderer, .FINGER_DOWN, x1, y1)
		send_finger(renderer, .FINGER_MOTION, x2, y2)
		send_finger(renderer, .FINGER_UP, x2, y2)
	}
	box_center :: proc(id: clay.ElementId) -> (f32, f32) {
		b := clay.GetElementData(id).boundingBox
		return b.x + b.width / 2, b.y + b.height / 2
	}

	// Non-scrollable controls: drag-off, slop-and-return, and multi-touch must cancel tap.
	sx, sy := box_center(clay.ID("navigation-item", u32(Navigation.Settings)))
	hx, hy := box_center(clay.ID("navigation-item", u32(Navigation.Home)))
	saved_rail := rail_active
	drag(renderer, hx, hy, sx, sy)
	assert(!settings_open && rail_active == saved_rail, "drag onto another button must cancel")
	send_finger(renderer, .FINGER_DOWN, sx, sy)
	send_finger(renderer, .FINGER_MOTION, sx + scaled(40), sy)
	send_finger(renderer, .FINGER_MOTION, sx, sy)
	send_finger(renderer, .FINGER_UP, sx, sy)
	assert(!settings_open, "leaving touch slop and returning must cancel tap")
	send_finger(renderer, .FINGER_DOWN, sx, sy, 1)
	send_finger(renderer, .FINGER_DOWN, hx, hy, 2)
	send_finger(renderer, .FINGER_UP, sx, sy, 1)
	assert(!settings_open, "second finger down must cancel single tap")
	// Clean tap opens Settings; drag out does not dismiss; close button dismisses.
	tap(renderer, sx, sy)
	assert(settings_open && render(renderer))
	menu_box := clay.GetElementData(clay.ID("settings-menu")).boundingBox
	drag(renderer, menu_box.x + scaled(20), menu_box.y + scaled(20), scaled(4), scaled(4))
	assert(settings_open, "dragging out of modal must not dismiss it")
	close_x, close_y := box_center(clay.ID("settings-close"))
	tap(renderer, close_x, close_y)
	assert(!settings_open && render(renderer))

	// Cancel aborts cleanly; clean tap opens playback.
	send_finger(renderer, .FINGER_DOWN, cx, cy)
	send_finger(renderer, .FINGER_CANCELED, cx, cy)
	assert(browsing && !loaded && !touch.active)
	send_finger(renderer, .FINGER_DOWN, cx, cy)
	send_finger(renderer, .FINGER_UP, cx, cy)
	assert(!browsing && loaded, "touch tap on a video card must open playback")

	// Player touch: first tap reveals controls, second toggles pause, timeline drag previews then seeks once.
	duration_ms = 100000
	timeline = {
		position_ms    = 10000,
		seek_target_ms = -1,
	}
	paused = false
	controls_until = 0
	send_finger(renderer, .FINGER_DOWN, view_width / 2, view_height / 2)
	send_finger(renderer, .FINGER_UP, view_width / 2, view_height / 2)
	assert(player_controls_visible() && !paused, "first tap in player must reveal controls only")
	assert(render(renderer))
	// Dragging off a player button or past slop on video area must not pause.
	ptx, pty := box_center(clay.ID("player-toggle"))
	drag(renderer, ptx, pty, view_width / 2, view_height / 2)
	drag(renderer, view_width / 2, view_height / 2, view_width / 2 + scaled(60), view_height / 2)
	assert(!paused, "player drag-off and drag-slop must cancel pause toggle")

	send_finger(renderer, .FINGER_DOWN, view_width / 2, view_height / 2)
	send_finger(renderer, .FINGER_UP, view_width / 2, view_height / 2)
	assert(paused, "tapping empty video area with controls visible must toggle pause")

	hit := clay.GetElementData(clay.ID("timeline")).boundingBox
	ty := hit.y + hit.height / 2
	send_finger(renderer, .FINGER_DOWN, hit.x + hit.width * 0.25, ty)
	send_finger(renderer, .FINGER_MOTION, hit.x + hit.width * 0.60, ty)
	assert(
		touch.scrubbing && math.abs(shown_position() - 60000) < 500 && timeline.seek_target_ms < 0,
		"scrub must preview without spamming seeks",
	)
	send_finger(renderer, .FINGER_UP, hit.x + hit.width * 0.60, ty)
	assert(!touch.scrubbing && math.abs(timeline.seek_target_ms - 60000) < 500)
	model.seek_done(&timeline)
}
