package main

import clay "../vendor/clay"
import "./model"
import "core:c"
import "core:math"
import sdl "vendor:sdl3"

// Exact AOSP ViewConfiguration and OverScroller.SplineOverScroller constants.
TOUCH_SLOP_DP :: f32(8)
TOUCH_FLING_MIN_VELOCITY :: f32(80)
TOUCH_FLING_MAX_VELOCITY :: f32(8000)
TOUCH_SCROLL_FRICTION :: f32(0.015)
TOUCH_INFLEXION :: f32(0.35)
TOUCH_START_TENSION :: f32(0.5)
TOUCH_END_TENSION :: f32(1.0)
TOUCH_P1 :: TOUCH_START_TENSION * TOUCH_INFLEXION
TOUCH_P2 :: f32(1.0) - TOUCH_END_TENSION * (f32(1.0) - TOUCH_INFLEXION)
TOUCH_GRAVITY_INCH :: f32(9.80665 * 39.37 * 0.84)
TOUCH_DECEL_RATE :: f32(2.3582017) // ln(0.78) / ln(0.9)
TOUCH_VELOCITY_WINDOW_NS :: u64(100_000_000)
TOUCH_SAMPLES_MAX :: 12
TOUCH_SPLINE_SAMPLES :: 100

Touch_Sample :: struct {
	y:  f32,
	ns: u64,
}

touch_mode: bool

@(private = "file")
touch_spline_pos: [TOUCH_SPLINE_SAMPLES + 1]f32
@(private = "file")
touch_spline_ready: bool

touch: struct {
	active:            bool,
	touch_id:          sdl.TouchID,
	finger_id:         sdl.FingerID,
	start_pos:         clay.Vector2,
	last_pos:          clay.Vector2,
	slop_sq:           f32,
	started_ms:        u64,
	dragging:          bool,
	scrubbing:         bool,
	long_pressed:      bool,
	tap_suppressed:    bool,
	hold_armed:        bool,
	hold_card_index:   int,
	hold_page:         u32,
	scroll_id:         clay.ElementId,
	samples:           [TOUCH_SAMPLES_MAX]Touch_Sample,
	sample_count:      int,
	sample_head:       int,
	inertia_active:    bool,
	inertia_start_ns:  u64,
	inertia_dur_s:     f32,
	inertia_start_y:   f32,
	inertia_dist:      f32,
	inertia_scroll_id: clay.ElementId,
}

@(private = "file")
ensure_touch_spline :: proc() {
	if touch_spline_ready {return}
	x_min: f32 = 0
	for i in 0 ..< TOUCH_SPLINE_SAMPLES {
		alpha := f32(i) / f32(TOUCH_SPLINE_SAMPLES)
		x_max: f32 = 1
		x: f32
		for _ in 0 ..< 24 {
			x = x_min + (x_max - x_min) / 2
			coef := 3 * x * (1 - x)
			tx := coef * ((1 - x) * TOUCH_P1 + x * TOUCH_P2) + x * x * x
			if abs(tx - alpha) < 1e-5 {break}
			if tx > alpha {x_max = x} else {x_min = x}
		}
		coef := 3 * x * (1 - x)
		touch_spline_pos[i] =
			coef * ((1 - x) * TOUCH_START_TENSION + x * TOUCH_END_TENSION) + x * x * x
	}
	touch_spline_pos[TOUCH_SPLINE_SAMPLES] = 1
	touch_spline_ready = true
}

@(private = "file")
touch_ppi :: proc(renderer: ^sdl.Renderer) -> f32 {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if window := sdl.GetRenderWindow(renderer); window != nil {
			if density := sdl.GetWindowDisplayScale(window); density > 0 {
				return 160 * density
			}
		}
	}
	return 240 * max(ui_scale, 0.5)
}

@(private = "file")
touch_event_ns :: proc(tf: sdl.TouchFingerEvent) -> u64 {
	return tf.timestamp != 0 ? tf.timestamp : sdl.GetTicksNS()
}

@(private = "file")
touch_record_sample :: proc(y: f32, ns: u64) {
	touch.samples[touch.sample_head] = {y, ns}
	touch.sample_head = (touch.sample_head + 1) % TOUCH_SAMPLES_MAX
	if touch.sample_count < TOUCH_SAMPLES_MAX {touch.sample_count += 1}
}

@(private = "file")
touch_release_velocity :: proc(now_ns: u64, ppi: f32) -> f32 {
	if touch.sample_count < 2 {return 0}
	newest_idx := (touch.sample_head + TOUCH_SAMPLES_MAX - 1) % TOUCH_SAMPLES_MAX
	newest := touch.samples[newest_idx]
	if now_ns > newest.ns && now_ns - newest.ns > TOUCH_VELOCITY_WINDOW_NS {return 0}
	oldest := newest
	for step in 1 ..< touch.sample_count {
		idx := (newest_idx + TOUCH_SAMPLES_MAX - step) % TOUCH_SAMPLES_MAX
		sample := touch.samples[idx]
		if newest.ns > sample.ns && newest.ns - sample.ns > TOUCH_VELOCITY_WINDOW_NS {break}
		oldest = sample
	}
	if newest.ns <= oldest.ns {return 0}
	dt := f32(newest.ns - oldest.ns) / 1e9
	if dt < 0.004 {return 0}
	limit := TOUCH_FLING_MAX_VELOCITY * (ppi / 160)
	return clamp((newest.y - oldest.y) / dt, -limit, limit)
}

@(private = "file")
touch_start_fling :: proc(renderer: ^sdl.Renderer, scroll_id: clay.ElementId, velocity_y: f32) {
	ensure_touch_spline()
	ppi := touch_ppi(renderer)
	if abs(velocity_y) < TOUCH_FLING_MIN_VELOCITY * (ppi / 160) {return}
	pos, _, ok := scroll_bounds(scroll_id)
	if !ok {return}
	phys := TOUCH_GRAVITY_INCH * ppi
	l := math.ln(TOUCH_INFLEXION * abs(velocity_y) / (TOUCH_SCROLL_FRICTION * phys))
	decel_minus_one := TOUCH_DECEL_RATE - 1
	dur := math.exp(l / decel_minus_one)
	dist := TOUCH_SCROLL_FRICTION * phys * math.exp(TOUCH_DECEL_RATE / decel_minus_one * l)
	if dur <= 0.02 || dist < 1 {return}
	touch.inertia_active = true
	touch.inertia_start_ns = sdl.GetTicksNS()
	touch.inertia_dur_s = dur
	touch.inertia_start_y = pos^
	touch.inertia_dist = velocity_y < 0 ? -dist : dist
	touch.inertia_scroll_id = scroll_id
}

@(private = "file")
touch_coords :: proc(
	renderer: ^sdl.Renderer,
	tx, ty: f32,
) -> (
	win_x, win_y: f32,
	point: clay.Vector2,
	ok: bool,
) {
	if window := sdl.GetRenderWindow(renderer); window != nil {
		w, h: c.int
		if !sdl.GetWindowSize(window, &w, &h) || w <= 0 || h <= 0 {return}
		win_x, win_y = tx * f32(w), ty * f32(h)
		if !sdl.RenderCoordinatesFromWindow(renderer, win_x, win_y, &point[0], &point[1]) {return}
		return win_x, win_y, point, true
	}
	if view_width <= 0 || view_height <= 0 {return}
	win_x, win_y = tx * view_width, ty * view_height
	return win_x, win_y, {win_x, win_y}, true
}

@(private = "file")
touch_active_scroll_id :: proc() -> clay.ElementId {
	if browsing {
		if card_menu {return clay.ID("card-menu-scroll")}
		if settings_open {return clay.ID("settings-scroll")}
		if library_interactive() {return clay.ID("library-scroll")}
	} else if player_menu_open() {
		return clay.ID("player-menu-scroll")
	}
	return {}
}

@(private = "file")
touch_scroll_target :: proc() -> clay.ElementId {
	id := touch_active_scroll_id()
	return id != {} && clay.PointerOver(id) ? id : {}
}

@(private = "file")
touch_card_under_pointer :: proc() -> (index: int, ok: bool) {
	if !library_interactive() {return 0, false}
	first, last := visible_rows()
	for i in first * grid_columns ..< min(last * grid_columns, len(catalog.videos)) {
		if clay.PointerOver(clay.ID("watch-later", u32(i))) ||
		   clay.PointerOver(clay.ID("card-avatar", u32(i))) {
			return 0, false
		}
		if clay.PointerOver(clay.ID("video", u32(i))) {
			return i, !model.video_is_channel(catalog.videos[i])
		}
	}
	return 0, false
}

@(private = "file")
touch_slop :: proc(renderer: ^sdl.Renderer) -> f32 {
	// AOSP ViewConfiguration.getScaledTouchSlop(): 8dp at display density.
	return max(scaled(TOUCH_SLOP_DP), TOUCH_SLOP_DP * (touch_ppi(renderer) / 160))
}

stop_touch :: proc() {
	if !touch.active && !touch.inertia_active && !seek_preview.active {return}
	touch = {}
	seek_preview = {}
	dirty = true
}

touch_down :: proc(renderer: ^sdl.Renderer, tf: sdl.TouchFingerEvent) {
	if tf.touchID == sdl.MOUSE_TOUCHID {return}
	if touch.active {
		// Second pointer down cancels single-tap and long-press (AOSP GestureDetector / Compose).
		touch.hold_armed = false
		touch.tap_suppressed = true
		return
	}
	touch_mode = true
	stop_autoscroll()
	card_press.active = false
	was_coasting := false
	if touch.inertia_active {
		if pos, _, ok := scroll_bounds(touch.inertia_scroll_id); ok {
			remaining := abs(touch.inertia_start_y + touch.inertia_dist - pos^)
			was_coasting = remaining > scaled(32)
		}
	}
	_, _, point, ok := touch_coords(renderer, tf.x, tf.y)
	if !ok {
		touch.inertia_active = false
		return
	}
	now := sdl.GetTicks()
	slop := touch_slop(renderer)
	clay.SetPointerState(point, true)
	touch = {
		active         = true,
		touch_id       = tf.touchID,
		finger_id      = tf.fingerID,
		start_pos      = point,
		last_pos       = point,
		slop_sq        = slop * slop,
		started_ms     = now,
		tap_suppressed = was_coasting,
		scroll_id      = touch_scroll_target(),
	}
	touch_record_sample(point[1], touch_event_ns(tf))
	if !browsing &&
	   !player_menu_open() &&
	   player_controls_visible() &&
	   duration_ms > 0 &&
	   timeline_pointer_hit() {
		if target, valid := timeline_point_target(point[0]); valid {
			touch.scrubbing = true
			seek_preview = {target, true}
			show_player_controls()
			dirty = true
			return
		}
	}
	if !was_coasting {
		if idx, found := touch_card_under_pointer(); found {
			touch.hold_armed = true
			touch.hold_card_index = idx
			touch.hold_page = page
		}
	}
	dirty = true
}

touch_motion :: proc(renderer: ^sdl.Renderer, tf: sdl.TouchFingerEvent) {
	if !touch.active || tf.touchID != touch.touch_id || tf.fingerID != touch.finger_id {return}
	_, _, point, ok := touch_coords(renderer, tf.x, tf.y)
	if !ok {return}
	ns := touch_event_ns(tf)
	if touch.scrubbing {
		show_player_controls()
		if target, valid := timeline_point_target(point[0]); valid {seek_preview = {target, true}}
		touch.last_pos = point
		dirty = true
		return
	}
	if touch.long_pressed || (touch.tap_suppressed && touch.scroll_id == {}) {return}
	if !touch.dragging {
		dx, dy := point[0] - touch.start_pos[0], point[1] - touch.start_pos[1]
		if dx * dx + dy * dy > touch.slop_sq {
			touch.hold_armed = false
			if touch.scroll_id != {} {
				touch.dragging = true
				clay.SetPointerState({-1, -1}, false)
				touch.last_pos = point
				touch.sample_count = 0
				touch.sample_head = 0
				touch_record_sample(point[1], ns)
				dirty = true
				return
			} else if !touch.tap_suppressed {
				// Matches AOSP GestureDetector (mAlwaysInTapRegion = false) and View.onTouchEvent:
				// once a finger leaves touch slop, the tap is permanently canceled for this gesture.
				touch.tap_suppressed = true
				clay.SetPointerState({-1, -1}, false)
				dirty = true
			}
		} else if !touch.tap_suppressed {
			// Keep pointer position live within slop so sliding off a button un-presses it immediately.
			clay.SetPointerState(point, true)
			dirty = true
		}
	}
	if touch.dragging {
		if pos, limit, valid := scroll_bounds(touch.scroll_id); valid {
			before := pos^
			pos^ = clamp(before + (point[1] - touch.last_pos[1]), -limit, 0)
			if pos^ != before {dirty = true}
		}
		touch_record_sample(point[1], ns)
		touch.last_pos = point
	}
}

touch_up :: proc(renderer: ^sdl.Renderer, tf: sdl.TouchFingerEvent, canceled: bool) {
	if !touch.active || tf.touchID != touch.touch_id || tf.fingerID != touch.finger_id {return}
	defer {
		clear_pointer_press()
		clay.SetPointerState({-1, -1}, false)
	}
	prev := touch
	scrub_target := seek_preview.target_ms
	velocity_y :=
		prev.dragging ? touch_release_velocity(touch_event_ns(tf), touch_ppi(renderer)) : 0
	touch = {}

	if canceled {
		seek_preview = {}
		dirty = true
		return
	}
	if prev.scrubbing {
		if _, _, point, ok := touch_coords(renderer, tf.x, tf.y); ok {
			if target, valid := timeline_point_target(point[0]); valid {scrub_target = target}
		}
		seek_preview = {}
		_ = seek_to(scrub_target)
		show_player_controls()
		dirty = true
		return
	}
	if prev.long_pressed {return}
	if prev.dragging {
		touch_start_fling(renderer, prev.scroll_id, velocity_y)
		dirty = true
		return
	}
	if prev.tap_suppressed {
		dirty = true
		return
	}
	win_x, win_y, point, ok := touch_coords(renderer, tf.x, tf.y)
	if !ok {return}
	// Cancel if finger lifted outside touch slop (even without an intermediate motion event).
	dx, dy := point[0] - prev.start_pos[0], point[1] - prev.start_pos[1]
	if dx * dx + dy * dy > prev.slop_sq {
		dirty = true
		return
	}
	// Lock tap activation to the element pressed on finger down (AOSP View / Compose).
	pointer_press = prev.start_pos
	if !browsing && !player_menu_open() {
		if !player_controls_visible() {
			show_player_controls()
		} else {
			clay.SetPointerState(point, false)
			hit, touched := player_control_touch_state()
			if hit {
				controls_pointer(renderer, win_x, win_y, false, true, immediate_card = true)
			} else if !touched {
				_ = player_pause(!paused)
				show_player_controls()
			}
		}
		dirty = true
		return
	}
	controls_pointer(renderer, win_x, win_y, false, true, immediate_card = true)
	dirty = true
}

poll_touch_hold :: proc(now: u64) {
	if !touch.active || !touch.hold_armed || touch.dragging || touch.long_pressed {return}
	if !library_interactive() ||
	   touch.hold_page != page ||
	   touch.hold_card_index < 0 ||
	   touch.hold_card_index >= len(catalog.videos) {
		touch.hold_armed = false
		return
	}
	if now - touch.started_ms < CARD_HOLD_MS {return}
	touch.hold_armed = false
	touch.long_pressed = true
	selected = touch.hold_card_index
	rail_focus = false
	channel_focus = false
	open_card_menu()
	clay.SetPointerState({-1, -1}, false)
}

apply_touch_inertia :: proc(now_ns: u64) {
	if !touch.inertia_active {return}
	if touch.inertia_scroll_id != touch_active_scroll_id() {
		touch.inertia_active = false
		return
	}
	if now_ns <= touch.inertia_start_ns {return}
	pos, limit, ok := scroll_bounds(touch.inertia_scroll_id)
	if !ok {
		touch.inertia_active = false
		return
	}
	elapsed := f32(now_ns - touch.inertia_start_ns) / 1e9
	if elapsed >= touch.inertia_dur_s {
		pos^ = clamp(touch.inertia_start_y + touch.inertia_dist, -limit, 0)
		touch.inertia_active = false
		return
	}
	scaled_t := (elapsed / touch.inertia_dur_s) * f32(TOUCH_SPLINE_SAMPLES)
	idx := min(int(scaled_t), TOUCH_SPLINE_SAMPLES - 1)
	frac := scaled_t - f32(idx)
	spline := touch_spline_pos[idx] + frac * (touch_spline_pos[idx + 1] - touch_spline_pos[idx])
	target := touch.inertia_start_y + touch.inertia_dist * spline
	clamped := clamp(target, -limit, 0)
	pos^ = clamped
	if clamped != target {touch.inertia_active = false}
}
