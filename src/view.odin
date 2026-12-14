package main

import clay "../vendor/clay"
import "core:c"
import "core:math"
import sdl "vendor:sdl3"

view_width, view_height: f32
safe_left, safe_top, safe_right, safe_bottom: f32
ui_scale: f32 = 1
grid_columns: int = 3
view_settle_frames: int
mobile_device: bool

mobile_portrait :: proc() -> bool {return mobile_device && view_width < view_height}
mobile_landscape :: proc() -> bool {return mobile_device && view_width >= view_height}
safe_width :: proc() -> f32 {return max(0, view_width - safe_left - safe_right)}
safe_height :: proc() -> f32 {return max(0, view_height - safe_top - safe_bottom)}
video_viewport_height :: proc() -> f32 {
	return view_width > 0 ? min(view_height, view_width * 9 / 16) : view_height
}

// Design spacing is in display units. Clay and SDL draw in native pixels.
scaled :: proc(value: f32) -> f32 {return value * ui_scale}
spacing :: proc(value: u16) -> u16 {return u16(math.round(f32(value) * ui_scale))}
padding :: proc(left, right, top, bottom: u16) -> clay.Padding {
	return {spacing(left), spacing(right), spacing(top), spacing(bottom)}
}
safe_padding :: proc(left, right, top, bottom: u16) -> clay.Padding {
	return {
		u16(safe_left) + spacing(left),
		u16(safe_right) + spacing(right),
		u16(safe_top) + spacing(top),
		u16(safe_bottom) + spacing(bottom),
	}
}

refresh_view :: proc(renderer: ^sdl.Renderer) -> bool {
	width, height: c.int
	if !sdl.GetRenderOutputSize(renderer, &width, &height) {return false}
	scale := ui_scale // Offscreen tests provide the display scale explicitly.
	inset_l, inset_t, inset_r, inset_b: f32
	compact := false
	when ODIN_PLATFORM_SUBTARGET == .Android {
		short_edge := min(width, height)
		density: f32 = 1
		if window := sdl.GetRenderWindow(renderer); window != nil {
			if d := sdl.GetWindowDisplayScale(window); d > 0 {density = d}
			safe: sdl.Rect
			if sdl.GetWindowSafeArea(window, &safe) && safe.w > 0 && safe.h > 0 {
				inset_l = max(0, f32(safe.x))
				inset_t = max(0, f32(safe.y))
				inset_r = max(0, f32(width) - f32(safe.x + safe.w))
				inset_b = max(0, f32(height) - f32(safe.y + safe.h))
			}
		}
		shortest_dp := density > 0 ? f32(short_edge) / density : 1080
		compact = !sdl.IsTV() && shortest_dp < 600
		// Phones scale from Android display density for readable dp typography and
		// 48dp touch targets; tablets and Android TV keep short_edge / 1080.
		scale = compact ? density * 0.63 : (short_edge > 0 ? f32(short_edge) / 1080 : 1)
	} else {
		if window := sdl.GetRenderWindow(renderer); window != nil {
			scale = sdl.GetWindowDisplayScale(window)
			if scale <= 0 {return false}
		}
	}
	density_changed := view_width == 0 || ui_scale != scale
	size_changed := view_width != f32(width) || view_height != f32(height)
	insets_changed :=
		safe_left != inset_l ||
		safe_top != inset_t ||
		safe_right != inset_r ||
		safe_bottom != inset_b ||
		mobile_device != compact
	changed := size_changed || density_changed || insets_changed
	view_width, view_height, ui_scale = f32(width), f32(height), scale
	safe_left, safe_top, safe_right, safe_bottom = inset_l, inset_t, inset_r, inset_b
	became_mobile := compact && !mobile_device
	mobile_device = compact
	if became_mobile {config_enforce_mobile_limit()}
	clay.SetLayoutDimensions({view_width, view_height})
	if density_changed {
		if !resize_text() {return false}
		clay.ResetMeasureTextCache()
	} else if size_changed && style_font_size(.Subtitle) != text_sizes[.Subtitle] {
		clear_subtitle_texture()
		if !resize_text_style(.Subtitle) {return false}
	}
	if changed {
		clear_pointer_press()
		if !open_icons(renderer) {return false}
		usable_w := safe_width()
		// Phones use 1 full-width column in portrait; tablets and tall windows use 2+.
		if mobile_portrait() {
			grid_columns = 1
		} else if view_width < view_height {
			grid_columns = max(2, int((usable_w - scaled(208) + scaled(32)) / scaled(400 + 32)))
		} else {
			grid_columns = max(1, int((usable_w - scaled(208) + scaled(32)) / scaled(480 + 32)))
		}
		library_focus_pending = true
		view_settle_frames = max(view_settle_frames, 2)
	}
	return true
}
