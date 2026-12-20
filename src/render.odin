package main

import clay "../vendor/clay"
import "./model"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

clay_error :: proc "c" (error: clay.ErrorData) {
	context = runtime.default_context()
	context.logger = app_logger
	log.errorf("layout error: %s", string(error.errorText.chars[:error.errorText.length]))
	running = false
}
slice_paragraph_direction :: proc(slice: clay.StringSlice, raw: string) -> Bidi_Direction {
	if slice.baseChars != nil && uintptr(slice.chars) > uintptr(slice.baseChars) {
		prefix_len := int(uintptr(slice.chars) - uintptr(slice.baseChars))
		if dir := paragraph_direction(string(slice.baseChars[:prefix_len])); dir != .Auto {
			return dir
		}
	}
	return paragraph_direction(raw)
}

measure_text :: proc "c" (
	text: clay.StringSlice,
	config: ^clay.TextElementConfig,
	data: rawptr,
) -> clay.Dimensions {
	context = runtime.default_context()
	font := fonts[Text_Style(config.fontId)]
	if text.length == 0 {return {0, f32(ttf.GetFontHeight(font))}}
	raw := string(text.chars[:text.length])
	base := has_rtl(raw) ? slice_paragraph_direction(text, raw) : .Auto
	width, ok := measure_text_width(font, raw, base)
	if !ok {running = false; return {}}
	// Keep line height fixed to the primary font so tall fallback symbols do not blow out rows.
	return {f32(width), f32(ttf.GetFontHeight(font))}
}
// All platforms share one Clay context with the same limits.
open_clay :: proc() -> []u8 {
	clay.SetMaxElementCount(2048)
	clay.SetMaxMeasureTextCacheWordCount(8192)
	memory := make([]u8, int(clay.MinMemorySize()))
	clay.Initialize(
		clay.CreateArenaWithCapacityAndMemory(uint(len(memory)), raw_data(memory)),
		{},
		{handler = clay_error},
	)
	clay.SetMeasureTextFunction(measure_text, nil)
	return memory
}

label :: proc(
	text: string,
	style: Text_Style = .Body,
	color: clay.Color = COLOR_TEXT,
	wrap: clay.TextWrapMode = .None,
	align: clay.TextAlignment = .Left,
) {
	clay.Text(
		text,
		{
			fontId = u16(style),
			fontSize = text_sizes[style],
			textColor = color,
			wrapMode = wrap,
			textAlignment = align,
		},
	)
}

loading_active :: proc() -> bool {
	if login_screen {return login_waiting || login_next_poll > 0}
	return browsing ? (search_loading && len(catalog.videos) == 0) || card_menu_waiting : !loaded
}

// Preview screenshots can use white, so a fade has no dark video behind it.
WHITE_PREVIEW :: #config(UI_WHITE, false)

set_color :: proc(renderer: ^sdl.Renderer, color: clay.Color) -> bool {
	return sdl.SetRenderDrawColor(renderer, u8(color[0]), u8(color[1]), u8(color[2]), u8(color[3]))
}

// Opaque fills skip the destination read. The software renderer otherwise
// blends through a temporary surface for each rectangle.
fill_rect :: proc(renderer: ^sdl.Renderer, rect: sdl.FRect, color: clay.Color) -> bool {
	rect := rect
	opaque := color[3] == 255
	if overlay_surface != nil && !opaque {
		return rounded_shape(renderer, rect, {}, color)
	}
	if opaque && !sdl.SetRenderDrawBlendMode(renderer, sdl.BLENDMODE_NONE) {return false}
	defer if opaque {_ = sdl.SetRenderDrawBlendMode(renderer, sdl.BLENDMODE_BLEND)}
	return set_color(renderer, color) && sdl.RenderFillRect(renderer, &rect)
}

// Render the fade at screen resolution. Subpixel alpha dithering must not
// be stretched into visible stripes.
// Renderer-owned assets grouped so secondary renderers swap one struct.
Render_Assets :: struct {
	text_engine:     ^ttf.TextEngine,
	text_cache:      map[Text_Cache_Key]Text_Cache_Entry,
	text_cache_tick: u64,
	icons:           [Icon]^sdl.Texture,
	icon_pixels:     c.int,
	fade_textures:   [2]^sdl.Texture,
	fade_heights:    [2]i32,
	sub_texture:     ^sdl.Texture,
	sub_w, sub_h:    c.int,
	sub_key:         u64,
}
render_assets: Render_Assets

PLAYER_FADE_ALPHA :: 216 // 85% opacity in SDL's 8-bit alpha.
overlay_external_fades: bool

bayer_value :: proc(x, y: int) -> u8 {
	quad := [4]u8{0, 2, 3, 1}
	value: u8
	for bit in u32(0) ..< 3 {
		quadrant := ((x >> bit) & 1) | (((y >> bit) & 1) << 1)
		value = value * 4 + quad[quadrant]
	}
	return value
}

// Rebuild only when the layout size changes.
open_fade :: proc(renderer: ^sdl.Renderer, slot: int, height: f32) -> bool {
	rows := max(2, i32(math.round(height)))
	if render_assets.fade_textures[slot] != nil &&
	   render_assets.fade_heights[slot] == rows {return true}
	if render_assets.fade_textures[slot] != nil {
		sdl.DestroyTexture(render_assets.fade_textures[slot])
		render_assets.fade_textures[slot] = nil
	}
	// Tile the eight-pixel dither period, never stretch it horizontally.
	columns :: 8
	pixels := make([]u8, columns * int(rows) * 4)
	defer delete(pixels)
	for y in 0 ..< int(rows) {
		// Bake the header flip so SDL can tile both fades directly.
		source_y := slot == 1 ? int(rows) - 1 - y : y
		// Smoothstep with less than one alpha level of ordered dither.
		t := f32(source_y) / f32(rows - 1)
		alpha := t * t * (3 - 2 * t) * 255
		for x in 0 ..< columns {
			threshold := (f32(bayer_value(x, source_y)) + 0.5) / 64
			base := (y * columns + x) * 4
			pixels[base + 3] = u8(clamp(alpha + threshold, 0, 255))
		}
	}
	texture := sdl.CreateTexture(renderer, .RGBA32, .STATIC, columns, rows)
	if texture == nil {return false}
	if !sdl.UpdateTexture(texture, nil, raw_data(pixels), columns * 4) ||
	   !sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND) ||
	   !sdl.SetTextureAlphaMod(texture, PLAYER_FADE_ALPHA) ||
	   !sdl.SetTextureScaleMode(texture, .NEAREST) {
		sdl.DestroyTexture(texture)
		return false
	}
	render_assets.fade_textures[slot], render_assets.fade_heights[slot] = texture, rows
	return true
}

close_fade :: proc() {
	for &texture in render_assets.fade_textures {
		if texture != nil {sdl.DestroyTexture(texture); texture = nil}
	}
	render_assets.fade_heights = {}
}

// Fade from clear to 85% black. Extend beyond the controls without moving
// them, and flip the same curve to darken the header at the top.
player_fade :: proc(renderer: ^sdl.Renderer, id: string, flip: bool, extend: f32) -> bool {
	data := clay.GetElementData(clay.ID(id))
	if !data.found {return true}
	box := data.boundingBox
	if !flip {box.y -= extend}
	box.height += extend
	if !open_fade(renderer, int(flip), box.height) {return false}
	texture := render_assets.fade_textures[int(flip)]
	rect := sdl.FRect{box.x, box.y, box.width, box.height}
	return sdl.RenderTextureTiled(renderer, texture, nil, 1, &rect)
}

render :: proc(
	renderer: ^sdl.Renderer,
	wheel: f32 = 0,
	dt: f32 = 1.0 / 60,
	clear_background: bool = true,
) -> bool {
	if !refresh_view(renderer) {return false}
	if view_settle_frames > 0 {view_settle_frames -= 1}
	if login_screen {
		if login_code != "" {_ = ensure_login_qr(renderer)}
		if !set_color(renderer, COLOR_BACKGROUND) || !sdl.RenderClear(renderer) {return false}
		clay.BeginLayout()
		login_layout()
		toast_layout()
		commands := clay.EndLayout(0)
		return render_commands(renderer, commands)
	}
	color: clay.Color
	if browsing {color = COLOR_BACKGROUND}
	when WHITE_PREVIEW {
		if !browsing {color = {255, 255, 255, 255}}
	}
	if clear_background &&
	   (!set_color(renderer, color) || !sdl.RenderClear(renderer)) {return false}
	// Clay borrows these stack strings until the render commands have been drawn.
	elapsed_buf, total_buf, speed_buf: [16]u8
	elapsed, total, speed, quality: string
	// Each scroll update must have a layout. Idle updates without layouts
	// make Clay discard the container and its saved scroll position.
	// Clay multiplies scrollDelta by 10px, so scale wheel notches to ~120 display px.
	now := sdl.GetTicks()
	apply_touch_inertia(sdl.GetTicksNS())
	if browsing {
		apply_autoscroll(now)
		clay.UpdateScrollContainers(false, {0, wheel * scaled(12)}, dt)
	} else if player_menu_open() && wheel != 0 {
		if pos, limit, ok := scroll_bounds(clay.ID("player-menu-scroll")); ok {
			pos^ = clamp(pos^ + wheel * scaled(120), -limit, 0)
		}
	}
	if browsing &&
	   library_focus_pending &&
	   row_revision == catalog_revision &&
	   row_columns == grid_columns &&
	   row_scale == ui_scale &&
	   row_width == grid_metrics().card_width &&
	   len(row_heights) > 0 {
		if scroll := clay.GetScrollContainerData(clay.ID("library-scroll"));
		   scroll.found && scroll.scrollContainerDimensions.height > 0 {
			_ = reveal_selected_video()
			library_focus_pending = false
		}
	}
	controls_visible := !browsing && player_controls_visible()
	clay.BeginLayout()
	if browsing {
		grid_layout()
	} else if controls_visible {
		elapsed = model.format_time(elapsed_buf[:], shown_position())
		total = model.format_time(total_buf[:], duration_ms, "--:--")
		quality = model.quality_label(stream_width, stream_height)
		if player_rate_supported() {speed = fmt.bprintf(speed_buf[:], "%g×", rate)}
		player_layout(elapsed, total, speed, quality)
	}
	toast_layout()
	commands := clay.EndLayout(0)
	if controls_visible &&
	   !overlay_external_fades &&
	   (!player_fade(renderer, "player-header", true, scaled(32)) ||
			   !player_fade(renderer, "controls", false, scaled(80))) {return false}
	if browsing {
		relayout := false
		if library_focus_pending {
			library_focus_pending = false
			relayout |= reveal_selected_video()
		}
		if card_menu && card_menu_focus_pending {
			card_menu_focus_pending = false
			relayout |= reveal_scroll_item(
				clay.ID("card-menu-scroll"),
				clay.ID("card-action", u32(card_menu_selected)),
			)
		}
		if settings_open && settings_focus_pending {
			settings_focus_pending = false
			relayout |= reveal_scroll_item(
				clay.ID("settings-scroll"),
				clay.ID("settings-row", u32(settings_selected)),
			)
		}
		if relayout {
			clay.BeginLayout()
			grid_layout()
			toast_layout()
			commands = clay.EndLayout(0)
		}
	}
	if !browsing && controls_visible && player_menu_open() && player_menu_focus_pending {
		player_menu_focus_pending = false
		if reveal_scroll_item(
			clay.ID("player-menu-scroll"),
			clay.ID("player-menu-option", u32(player_menu_selected)),
		) {
			clay.BeginLayout()
			player_layout(elapsed, total, speed, quality)
			toast_layout()
			commands = clay.EndLayout(0)
		}
	}
	if !browsing && !draw_subtitles(renderer, controls_visible) {return false}
	// Keep two screens in reserve for both remote and wheel scrolling.
	if browsing && notice == "" {
		scroll := clay.GetScrollContainerData(clay.ID("library-scroll"))
		if scroll.found &&
		   scroll.contentDimensions.height + scroll.scrollPosition^[1] <=
			   scroll.scrollContainerDimensions.height * 3 {
			load_more()
		}
	}
	ok := render_commands(renderer, commands)
	if ok && browsing {preserve_catalog_images()}
	return ok
}

render_commands :: proc(
	renderer: ^sdl.Renderer,
	input: clay.ClayArray(clay.RenderCommand),
) -> bool {
	commands := input
	clips: [16]sdl.Rect
	clip_depth := 1
	clips[0] = sdl.Rect{0, 0, i32(view_width), i32(view_height)}
	if sdl.RenderClipEnabled(renderer) {
		outer: sdl.Rect
		if sdl.GetRenderClipRect(renderer, &outer) {
			_ = sdl.GetRectIntersection(clips[0], outer, &clips[0])
		}
	}
	defer _ = sdl.SetRenderClipRect(renderer, nil)
	for i in 0 ..< commands.length {
		command := clay.RenderCommandArray_Get(&commands, i)
		box := command.boundingBox
		rect := sdl.FRect{box.x, box.y, box.width, box.height}
		if command.commandType == .Rectangle ||
		   command.commandType == .Image ||
		   command.commandType == .Custom ||
		   command.commandType == .Text {
			visible: sdl.Rect
			if !sdl.GetRectIntersection(
				pixel_bounds(rect),
				clips[clip_depth - 1],
				&visible,
			) {continue}
		}
		#partial switch command.commandType {
		case .Rectangle:
			data := command.renderData.rectangle
			if command.userData != nil {
				shadow := rect
				shadow.y += scaled(6)
				if !rounded_shape(
					renderer,
					shadow,
					data.cornerRadius,
					(cast(^clay.Color)command.userData)^,
					edge_width = scaled(24),
				) {return false}
			}
			if data.cornerRadius != (clay.CornerRadius{}) {
				if !rounded_shape(
					renderer,
					rect,
					data.cornerRadius,
					data.backgroundColor,
				) {return false}
			} else if !fill_rect(renderer, rect, data.backgroundColor) {return false}
		case .Image:
			data := command.renderData.image
			texture := cast(^sdl.Texture)data.imageData
			if texture == nil {
				if !rounded_shape(renderer, rect, data.cornerRadius, COLOR_SURFACE) {return false}
				continue
			}
			if rect.w <= 0 || rect.h <= 0 {continue}
			if texture == render_assets.icons[.Spinner] {
				if !sdl.RenderTextureRotated(
					renderer,
					texture,
					nil,
					&rect,
					f64(sdl.GetTicks() % 1000) * 0.36,
					nil,
					.NONE,
				) {return false}
				continue
			}
			width, height := f32(texture.w), f32(texture.h)
			// Fill the destination without stretching. Crop only during drawing;
			// the original texture and downloaded file remain unchanged.
			scale := max(rect.w / width, rect.h / height)
			source := sdl.FRect{0, 0, rect.w / scale, rect.h / scale}
			source.x = (width - source.w) / 2
			source.y = (height - source.h) / 2
			if data.cornerRadius != (clay.CornerRadius{}) &&
			   !(overlay_surface != nil && texture == player_channel_avatar) {
				if !rounded_shape(
					renderer,
					rect,
					data.cornerRadius,
					{255, 255, 255, 255},
					texture,
					{source.x / width, source.y / height, source.w / width, source.h / height},
				) {return false}
			} else {
				tint := cast(^clay.Color)command.userData
				if tint != nil &&
				   !sdl.SetTextureColorMod(
						   texture,
						   u8(tint[0]),
						   u8(tint[1]),
						   u8(tint[2]),
					   ) {return false}
				drawn := sdl.RenderTexture(renderer, texture, &source, &rect)
				if tint != nil && !sdl.SetTextureColorMod(texture, 255, 255, 255) {return false}
				if !drawn {return false}
			}
		case .Custom:
			data := command.renderData.custom
			if data.customData == &search_editor {
				if !render_search_text(renderer, rect, clips[clip_depth - 1]) {return false}
				continue
			}
			percent := (cast(^f32)data.customData)^
			if !rounded_progress(
				renderer,
				rect,
				data.cornerRadius,
				percent,
				clips[clip_depth - 1],
			) {
				return false
			}
		case .Text:
			text := command.renderData.text
			if text.stringContents.length == 0 {continue}
			clip := clips[clip_depth - 1]
			continued := false
			if i + 1 < commands.length {
				next := clay.RenderCommandArray_Get(&commands, i + 1)
				continued =
					next.commandType == .Text &&
					next.renderData.text.stringContents.baseChars ==
						text.stringContents.baseChars &&
					next.boundingBox.y >= f32(clip.y + clip.h)
			}
			font := fonts[Text_Style(text.fontId)]
			available := f32(clip.x + clip.w) - box.x
			raw := string(text.stringContents.chars[:text.stringContents.length])
			display, owned := raw, false
			if continued || box.width > available {
				display, owned = fit_text(font, raw, c.int(max(0, available)), continued)
			}
			defer if owned {delete(display)}
			if display == "" {continue}
			color := text.textColor
			base :=
				has_rtl(display) ? slice_paragraph_direction(text.stringContents, display) : .Auto
			if !draw_text_line(
				font,
				display,
				box.x,
				box.y,
				{u8(color[0]), u8(color[1]), u8(color[2]), u8(color[3])},
				base,
			) {
				return false
			}
		case .ScissorStart:
			assert(clip_depth < len(clips))
			parent := clips[clip_depth - 1]
			next := pixel_bounds(rect)
			// Floating clipTo=.AttachedParent emits ScissorStart with both flags false; clip both axes.
			if command.renderData.clip.horizontal || command.renderData.clip.vertical {
				if !command.renderData.clip.horizontal {next.x = parent.x; next.w = parent.w}
				if !command.renderData.clip.vertical {next.y = parent.y; next.h = parent.h}
			}
			clipped: sdl.Rect
			if !sdl.GetRectIntersection(parent, next, &clipped) {clipped = {}}
			clips[clip_depth] = clipped
			clip_depth += 1
			if !sdl.SetRenderClipRect(renderer, &clipped) {return false}
		case .ScissorEnd:
			clip_depth -= 1
			if !sdl.SetRenderClipRect(renderer, &clips[clip_depth - 1]) {return false}
		}
	}
	if !render_autoscroll_indicator(renderer) {return false}
	return sdl.RenderPresent(renderer)
}
