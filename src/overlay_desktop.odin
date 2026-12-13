#+build linux:default amd64, linux:default arm64
package main

import "core:math"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

Overlay_State :: struct {
	surface:        ^sdl.Surface,
	renderer:       ^sdl.Renderer,
	saved_assets:   Render_Assets,
	saved_avatar:   ^sdl.Texture,
	saved_w:        f32,
	saved_h:        f32,
	saved_scale:    f32,
	fade_top:       [dynamic]u8,
	fade_bot:       [dynamic]u8,
	static_pushed:  bool,
	toast_pushed:   bool,
	menu_pushed:    bool,
	sub_pushed:     bool,
	tooltip_pushed: bool,
	sub_key:        u64,
	sub_rect:       sdl.Rect,
}

@(private = "file")
mask_circle_surface :: proc(src: ^sdl.Surface) -> ^sdl.Surface {
	surf := sdl.ConvertSurface(src, .RGBA32)
	if surf == nil {return nil}
	if sdl.MUSTLOCK(surf) && !sdl.LockSurface(surf) {
		sdl.DestroySurface(surf)
		return nil
	}
	defer if sdl.MUSTLOCK(surf) {sdl.UnlockSurface(surf)}
	cx := f32(surf.w) * 0.5
	cy := f32(surf.h) * 0.5
	r := min(cx, cy) - 0.5
	pixels := ([^]u8)(surf.pixels)
	pitch := int(surf.pitch)
	for py in 0 ..< surf.h {
		dy := f32(py) + 0.5 - cy
		row := pixels[int(py) * pitch:]
		for px in 0 ..< surf.w {
			dx := f32(px) + 0.5 - cx
			d := math.sqrt(dx * dx + dy * dy) - r
			cov := clamp(0.5 - d, 0, 1)
			off := int(px) * 4 + 3
			row[off] = u8(math.round(f32(row[off]) * cov))
		}
	}
	return surf
}

overlay_sync_avatar :: proc(ov: ^Overlay_State) -> bool {
	if ov.renderer == nil || player_channel_avatar != nil {return false}
	sources := [2]string {
		player_channel_id,
		selected >= 0 && selected < len(catalog.videos) ? catalog.videos[selected].avatar_url : "",
	}
	for source in sources {
		if source == "" || !cached_image_exists(image_loader.cache, source) {continue}
		surface := read_cached_image(image_loader.cache, source, 2 * PLAYER_AVATAR_SIZE)
		if surface == nil {continue}
		masked := mask_circle_surface(surface)
		sdl.DestroySurface(surface)
		if masked == nil {continue}
		tex := upload_surface(ov.renderer, masked)
		sdl.DestroySurface(masked)
		if tex != nil {
			player_channel_avatar = tex
			return true
		}
	}
	return false
}

overlay_begin :: proc(w, h: i32, scale: f32) -> (ov: Overlay_State, ok: bool) {
	ov.surface = sdl.CreateSurface(w, h, .BGRA32)
	if ov.surface == nil {return {}, false}
	ov.renderer = sdl.CreateSoftwareRenderer(ov.surface)
	if ov.renderer == nil {
		sdl.DestroySurface(ov.surface)
		return {}, false
	}
	_ = sdl.SetRenderDrawBlendMode(ov.renderer, sdl.BLENDMODE_BLEND)

	ov.saved_assets = render_assets
	ov.saved_avatar = player_channel_avatar
	ov.saved_w = view_width
	ov.saved_h = view_height
	ov.saved_scale = ui_scale

	engine := ttf.CreateRendererTextEngine(ov.renderer)
	if engine == nil {
		sdl.DestroyRenderer(ov.renderer)
		sdl.DestroySurface(ov.surface)
		return {}, false
	}
	render_assets = {
		text_engine = engine,
	}
	player_channel_avatar = nil
	overlay_external_fades = true
	overlay_surface = ov.surface
	view_width, view_height, ui_scale = 0, 0, scale
	_ = overlay_sync_avatar(&ov)
	return ov, true
}

overlay_end :: proc(ov: ^Overlay_State) {
	if ov.renderer == nil {return}
	overlay_external_fades = false
	overlay_surface = nil
	clear_text_cache()
	delete(ov.fade_top)
	delete(ov.fade_bot)
	close_icons()
	close_fade()
	if player_channel_avatar != nil {
		sdl.DestroyTexture(player_channel_avatar)
		player_channel_avatar = nil
	}
	if render_assets.text_engine != nil {
		ttf.DestroyRendererTextEngine(render_assets.text_engine)
	}

	render_assets = ov.saved_assets
	player_channel_avatar = ov.saved_avatar
	if ov.saved_w > 0 &&
	   ov.saved_h > 0 &&
	   ov.saved_scale == ui_scale &&
	   i32(ov.saved_h) == ov.surface.h {
		view_width, view_height, ui_scale = ov.saved_w, ov.saved_h, ov.saved_scale
	} else {
		view_width, view_height, ui_scale = 0, 0, ov.saved_scale
	}

	sdl.DestroyRenderer(ov.renderer)
	sdl.DestroySurface(ov.surface)
	ov^ = {}
}
