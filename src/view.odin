package main

import clay "../vendor/clay"
import "core:c"
import "core:math"
import sdl "vendor:sdl3"

view_width, view_height: f32
ui_scale: f32 = 1
grid_columns: int = 3
view_settle_frames: int

// Design spacing is in display units. Clay and SDL draw in native pixels.
scaled :: proc(value: f32) -> f32 {return value * ui_scale}
spacing :: proc(value: u16) -> u16 {return u16(math.round(f32(value) * ui_scale))}
padding :: proc(left, right, top, bottom: u16) -> clay.Padding {
	return {spacing(left), spacing(right), spacing(top), spacing(bottom)}
}

refresh_view :: proc(renderer: ^sdl.Renderer) -> bool {
	width, height: c.int
	if !sdl.GetRenderOutputSize(renderer, &width, &height) {return false}
	scale := ui_scale // Offscreen tests provide the display scale explicitly.
	when ODIN_PLATFORM_SUBTARGET == .Android {
		// Scale from the short edge so portrait and landscape share one readable density,
		// while Android TV (1080p/4K) keeps 1.0x/2.0x design units.
		short_edge := min(width, height)
		scale = short_edge > 0 ? f32(short_edge) / 1080 : 1
	} else {
		if window := sdl.GetRenderWindow(renderer); window != nil {
			scale = sdl.GetWindowDisplayScale(window)
			if scale <= 0 {return false}
		}
	}
	density_changed := view_width == 0 || ui_scale != scale
	height_changed := view_height != f32(height)
	changed := view_width != f32(width) || height_changed || density_changed
	view_width, view_height, ui_scale = f32(width), f32(height), scale
	clay.SetLayoutDimensions({view_width, view_height})
	if density_changed {
		if !resize_text() {return false}
		clay.ResetMeasureTextCache()
	} else if height_changed && style_font_size(.Subtitle) != text_sizes[.Subtitle] {
		clear_subtitle_texture()
		if !resize_text_style(.Subtitle) {return false}
	}
	if changed {
		clear_pointer_press()
		if !open_icons(renderer) {return false}
		// Cards fill each row; portrait uses 2 columns on tablets and tall windows.
		if view_width < view_height {
			grid_columns = max(2, int((view_width - scaled(208) + scaled(32)) / scaled(400 + 32)))
		} else {
			grid_columns = max(1, int((view_width - scaled(208) + scaled(32)) / scaled(480 + 32)))
		}
		library_focus_pending = true
		view_settle_frames = max(view_settle_frames, 2)
	}
	return true
}
