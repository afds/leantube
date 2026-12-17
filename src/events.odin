package main

import clay "../vendor/clay"
import "core:sync/chan"
import sdl "vendor:sdl3"

@(private = "file")
clamp_deadline :: proc(timeout: ^i32, now, deadline: u64) {
	remaining := deadline > now ? i32(min(deadline - now, u64(max(i32)))) : 0
	if timeout^ < 0 || remaining < timeout^ {timeout^ = remaining}
}

// Compute the exact wait until the next UI deadline or animation frame.
next_event_timeout_ms :: proc(now: u64, idle_cap_ms: i32 = -1, hidden: bool = false) -> i32 {
	if (!hidden && (dirty || scroll_animating())) ||
	   return_to_grid ||
	   chan.len(network_results) > 0 {return 0}
	if !hidden && loading_active() {return 16}
	timeout := idle_cap_ms
	if card_press.active {clamp_deadline(&timeout, now, card_press.started + CARD_HOLD_MS)}
	if touch.active &&
	   touch.hold_armed {clamp_deadline(&timeout, now, touch.started_ms + CARD_HOLD_MS)}
	if card_action_done_until != 0 {clamp_deadline(&timeout, now, card_action_done_until)}
	if login_screen && !login_waiting && login_next_poll != 0 {
		clamp_deadline(&timeout, now, login_next_poll)
	}
	if seek_pending.active {clamp_deadline(&timeout, now, seek_pending.at + SEEK_SETTLE_MS)}
	if !browsing &&
	   controls_until != 0 &&
	   (!player_controls_visible() ||
			   (loaded && !paused && !player_menu_open() && now < controls_until)) {
		clamp_deadline(&timeout, now, controls_until)
	}
	if sub_wait := next_subtitle_wait_ms(timeline.position_ms); sub_wait >= 0 {
		if timeout < 0 || sub_wait < timeout {timeout = sub_wait}
	}
	if toast_until != 0 {clamp_deadline(&timeout, now, toast_until)}
	return timeout
}

handle_event :: proc(renderer: ^sdl.Renderer, event: sdl.Event) -> (wheel: f32) {
	#partial switch event.type {
	case .QUIT:
		running = false
	case .WINDOW_EXPOSED, .WINDOW_RESTORED:
		dirty = true
	case .WINDOW_RESIZED,
	     .WINDOW_PIXEL_SIZE_CHANGED,
	     .WINDOW_DISPLAY_SCALE_CHANGED,
	     .WINDOW_SAFE_AREA_CHANGED,
	     .DISPLAY_ORIENTATION:
		stop_touch()
		view_settle_frames = max(view_settle_frames, 2)
		dirty = true
	case .WINDOW_FOCUS_LOST:
		card_press.active = false
		clear_pointer_press()
		stop_autoscroll()
		stop_touch()
	case .KEY_DOWN:
		clear_pointer_press()
		stop_autoscroll()
		stop_touch()
		code := input_key(event.key.raw, event.key.key)
		ok := code == sdl.K_RETURN || code == sdl.K_KP_ENTER
		back := code == sdl.K_AC_BACK || code == sdl.K_ESCAPE
		if !back {touch_mode = false}
		if (ok || back) && event.key.repeat {return}
		clay.SetPointerState({-1, -1}, false)
		if ok && can_press_card() {
			if !card_press.active {begin_card_press(false, sdl.GetTicks())}
		} else {
			card_press.active = false
			key(code, sdl.GetRenderWindow(renderer), event.key.mod)
		}
	case .KEY_UP:
		code := input_key(event.key.raw, event.key.key)
		if code == sdl.K_RETURN || code == sdl.K_KP_ENTER {
			finish_card_press(false, sdl.GetTicks())
		}
	case .TEXT_INPUT:
		if browsing {append_search_text(string(event.text.text))}
	case .MOUSE_WHEEL:
		if event.wheel.which == sdl.TOUCH_MOUSEID {return}
		card_press.active = false
		clear_pointer_press()
		stop_touch()
		if browsing || player_menu_open() {
			controls_pointer(renderer, event.wheel.mouse_x, event.wheel.mouse_y, false, false)
			wheel = event.wheel.y
			if event.wheel.direction == .FLIPPED {wheel = -wheel}
		} else if player_volume_supported() {
			dy := event.wheel.y
			if event.wheel.direction == .FLIPPED {dy = -dy}
			if dy != 0 {adjust_player_volume_with_notice(dy > 0 ? 5 : -5)}
		}
	case .MOUSE_MOTION:
		if event.motion.which == sdl.TOUCH_MOUSEID {return}
		touch_mode = false
		if autoscroll.active {
			update_autoscroll_cursor(renderer, event.motion.x, event.motion.y)
		} else if mouse_scrubbing {
			if .LEFT in event.motion.state {
				mouse_scrub_update(renderer, event.motion.x, event.motion.y)
			} else {
				pointer_up(renderer, event.motion.x, event.motion.y)
			}
		} else {
			if .LEFT not_in event.motion.state {pointer_press = nil}
			controls_pointer(
				renderer,
				event.motion.x,
				event.motion.y,
				.LEFT in event.motion.state,
				false,
			)
		}
	case .MOUSE_BUTTON_DOWN:
		if event.button.which == sdl.TOUCH_MOUSEID {return}
		touch_mode = false
		stop_touch()
		switch event.button.button {
		case sdl.BUTTON_LEFT:
			stop_autoscroll()
			pointer_down(renderer, event.button.x, event.button.y)
		case sdl.BUTTON_MIDDLE:
			card_press.active = false
			clear_pointer_press()
			begin_autoscroll(renderer, event.button.x, event.button.y)
		case sdl.BUTTON_RIGHT:
			stop_autoscroll()
			card_press.active = false
			clear_pointer_press()
			if browsing {
				if card_menu {close_card_menu()}
				controls_pointer(renderer, event.button.x, event.button.y, false, false, true)
			}
		case sdl.BUTTON_X1:
			stop_autoscroll()
			card_press.active = false
			clear_pointer_press()
			key(sdl.K_AC_BACK, sdl.GetRenderWindow(renderer))
		case sdl.BUTTON_X2:
			stop_autoscroll()
			card_press.active = false
			clear_pointer_press()
			key(sdl.K_AC_FORWARD, sdl.GetRenderWindow(renderer))
		}
	case .MOUSE_BUTTON_UP:
		if event.button.which == sdl.TOUCH_MOUSEID {return}
		switch event.button.button {
		case sdl.BUTTON_LEFT:
			pointer_up(renderer, event.button.x, event.button.y, event.button.clicks)
		case sdl.BUTTON_MIDDLE:
			stop_autoscroll()
		}
	case .FINGER_DOWN:
		clear_pointer_press()
		touch_down(renderer, event.tfinger)
	case .FINGER_MOTION:
		touch_motion(renderer, event.tfinger)
	case .FINGER_UP:
		touch_up(renderer, event.tfinger, false)
	case .FINGER_CANCELED:
		touch_up(renderer, event.tfinger, true)
	}
	return
}
