package main

import clay "../vendor/clay"
import "core:math"
import sdl "vendor:sdl3"

AUTOSCROLL_DEADZONE :: 12
AUTOSCROLL_MAX_SPEED :: 4500

autoscroll: struct {
	active:         bool,
	anchor, cursor: clay.Vector2,
	last_ms:        u64,
}

library_interactive :: proc() -> bool {
	return(
		browsing &&
		!card_menu &&
		!settings_open &&
		!account_menu &&
		!channel_sort_open &&
		!login_screen &&
		!search_editing \
	)
}

scroll_bounds :: proc(id: clay.ElementId) -> (pos: ^f32, limit: f32, ok: bool) {
	if id == {} {return}
	scroll := clay.GetScrollContainerData(id)
	if !scroll.found || scroll.scrollPosition == nil {return}
	limit = max(f32(0), scroll.contentDimensions.height - scroll.scrollContainerDimensions.height)
	if limit <= 0 {return}
	return &scroll.scrollPosition^[1], limit, true
}

begin_autoscroll :: proc(renderer: ^sdl.Renderer, x, y: f32) {
	if !library_interactive() {return}
	if _, _, ok := scroll_bounds(clay.ID("library-scroll")); !ok {return}
	point: clay.Vector2
	if !sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {return}
	clay.SetPointerState({-1, -1}, false)
	autoscroll = {
		active  = true,
		anchor  = point,
		cursor  = point,
		last_ms = sdl.GetTicks(),
	}
	dirty = true
}

autoscroll_moving :: proc() -> bool {
	return(
		autoscroll.active &&
		abs(autoscroll.cursor[1] - autoscroll.anchor[1]) > scaled(AUTOSCROLL_DEADZONE) \
	)
}

scroll_animating :: proc() -> bool {return(
		autoscroll_moving() ||
		touch.inertia_active ||
		view_settle_frames > 0 ||
		timeline_animating() \
	)}

update_autoscroll_cursor :: proc(renderer: ^sdl.Renderer, x, y: f32) {
	if !autoscroll.active {return}
	point: clay.Vector2
	if !sdl.RenderCoordinatesFromWindow(renderer, x, y, &point[0], &point[1]) {return}
	was_moving := autoscroll_moving()
	autoscroll.cursor = point
	if autoscroll_moving() {
		if !was_moving {autoscroll.last_ms = sdl.GetTicks()}
		dirty = true
	}
}

stop_autoscroll :: proc() {
	if !autoscroll.active {return}
	autoscroll.active = false
	dirty = true
}

apply_autoscroll :: proc(now: u64) {
	if !autoscroll.active {return}
	if !library_interactive() {autoscroll.active = false; return}
	pos, limit, ok := scroll_bounds(clay.ID("library-scroll"))
	if !ok {autoscroll.active = false; return}
	dt := f32(min(now - autoscroll.last_ms, 50)) / 1000
	autoscroll.last_ms = now
	if dt <= 0 {return}
	dy := autoscroll.cursor[1] - autoscroll.anchor[1]
	deadzone := scaled(AUTOSCROLL_DEADZONE)
	if abs(dy) <= deadzone {return}
	excess := (abs(dy) - deadzone) / max(ui_scale, 0.25)
	speed := min(scaled(excess * 4.5 + excess * excess * 0.018), scaled(AUTOSCROLL_MAX_SPEED))
	delta := (dy > 0 ? -speed : speed) * dt
	pos^ = clamp(pos^ + delta, -limit, 0)
}

render_autoscroll_indicator :: proc(renderer: ^sdl.Renderer) -> bool {
	if !autoscroll.active || !browsing {return true}
	size := scaled(36)
	outer := sdl.FRect {
		math.round(autoscroll.anchor[0] - size / 2),
		math.round(autoscroll.anchor[1] - size / 2),
		size,
		size,
	}
	bg := clay.Color{24, 24, 24, 215}
	if !rounded_shape(renderer, outer, clay.CornerRadiusAll(size / 2), bg) {return false}
	glyph := render_assets.icons[.Move_Vertical]
	if glyph == nil {return true}
	icon_size := scaled(22)
	dst := sdl.FRect {
		math.round(autoscroll.anchor[0] - icon_size / 2),
		math.round(autoscroll.anchor[1] - icon_size / 2),
		icon_size,
		icon_size,
	}
	return sdl.RenderTexture(renderer, glyph, nil, &dst)
}

// Rows are virtualized, so reveal from row geometry instead of element bounds.
reveal_selected_video :: proc() -> bool {
	scroll := clay.GetScrollContainerData(clay.ID("library-scroll"))
	if !scroll.found || scroll.scrollPosition == nil {return false}
	row := selected / grid_columns
	if row >= len(row_heights) {return false}
	top := row_offsets[row]
	bottom := top + row_heights[row]
	position := scroll.scrollPosition^[1]
	height := scroll.scrollContainerDimensions.height
	if top < -position {
		position = -top
	} else if bottom > -position + height {
		position = -(bottom - height)
	}
	content := scroll.contentDimensions.height
	position = content > height ? clamp(position, height - content, 0) : 0
	if position == scroll.scrollPosition^[1] {return false}
	scroll.scrollPosition^[1] = position
	return true
}

reveal_scroll_item :: proc(scroll_id, item_id: clay.ElementId) -> bool {
	scroll := clay.GetScrollContainerData(scroll_id)
	viewport := clay.GetElementData(scroll_id)
	item := clay.GetElementData(item_id)
	if !scroll.found || !viewport.found || !item.found {return false}
	offset: f32
	if item.boundingBox.y < viewport.boundingBox.y {
		offset = viewport.boundingBox.y - item.boundingBox.y
	} else if bottom := item.boundingBox.y + item.boundingBox.height;
	   bottom > viewport.boundingBox.y + viewport.boundingBox.height {
		offset = viewport.boundingBox.y + viewport.boundingBox.height - bottom
	}
	scroll.scrollPosition^[1] += offset
	return offset != 0
}
