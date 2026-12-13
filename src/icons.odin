package main

import clay "../vendor/clay"
import "core:c"
import "core:math"
import sdl "vendor:sdl3"
import img "vendor:sdl3/image"

Icon :: enum {
	Play,
	Pause,
	Audio_Lines,
	Captions,
	Account,
	Search,
	Close,
	Subscriptions,
	Channels,
	Watch_Later,
	Watch_Later_Saved,
	History,
	Check,
	Home,
	Playlists,
	Liked,
	Settings,
	Spinner,
	Show,
	Hide,
	Chevron_Up,
	Chevron_Down,
	Move_Vertical,
}
ICON_DATA :: [Icon][]u8 {
	.Play              = #load("../app/icons/play.svg"),
	.Pause             = #load("../app/icons/pause.svg"),
	.Audio_Lines       = #load("../app/icons/audio-lines.svg"),
	.Captions          = #load("../app/icons/captions.svg"),
	.Account           = #load("../app/icons/user-round.svg"),
	.Search            = #load("../app/icons/search.svg"),
	.Close             = #load("../app/icons/x.svg"),
	.Subscriptions     = #load("../app/icons/gallery-vertical-end.svg"),
	.Channels          = #load("../app/icons/users-round.svg"),
	.Watch_Later       = #load("../app/icons/clock.svg"),
	.Watch_Later_Saved = #load("../app/icons/clock-check.svg"),
	.History           = #load("../app/icons/rotate-ccw-clock.svg"),
	.Check             = #load("../app/icons/check.svg"),
	.Home              = #load("../app/icons/house.svg"),
	.Playlists         = #load("../app/icons/list-video.svg"),
	.Liked             = #load("../app/icons/thumbs-up.svg"),
	.Settings          = #load("../app/icons/settings.svg"),
	.Spinner           = #load("../app/icons/loader-circle.svg"),
	.Show              = #load("../app/icons/eye.svg"),
	.Hide              = #load("../app/icons/eye-off.svg"),
	.Chevron_Up        = #load("../app/icons/chevron-up.svg"),
	.Chevron_Down      = #load("../app/icons/chevron-down.svg"),
	.Move_Vertical     = #load("../app/icons/move-vertical.svg"),
}


// SDL textures scale linearly by default. Opaque covers still need blending
// for the rounded edge coverage.
upload_surface :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) -> ^sdl.Texture {
	texture := sdl.CreateTextureFromSurface(renderer, surface)
	if texture != nil && !sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND) {
		sdl.DestroyTexture(texture)
		return nil
	}
	return texture
}

load_texture :: proc(renderer: ^sdl.Renderer, path: cstring) -> ^sdl.Texture {
	surface := img.Load(path)
	defer sdl.DestroySurface(surface)
	return surface == nil ? nil : upload_surface(renderer, surface)
}

open_icons :: proc(renderer: ^sdl.Renderer) -> bool {
	pixels := c.int(math.ceil(scaled(48)))
	if render_assets.icon_pixels == pixels {return true}
	close_icons()
	for data, i in ICON_DATA {
		stream := sdl.IOFromConstMem(raw_data(data), len(data))
		if stream == nil {return false}
		surface := img.LoadSizedSVG_IO(stream, pixels, pixels)
		_ = sdl.CloseIO(stream)
		if surface == nil {return false}
		render_assets.icons[i] = sdl.CreateTextureFromSurface(renderer, surface)
		sdl.DestroySurface(surface)
		if render_assets.icons[i] == nil {return false}
	}
	render_assets.icon_pixels = pixels
	return true
}

close_icons :: proc() {
	for texture in render_assets.icons {if texture != nil {sdl.DestroyTexture(texture)}}
	render_assets.icons = {}
	render_assets.icon_pixels = 0
}

// Float in the center without changing the parent's content layout.
centered_spinner :: proc() {
	if clay.UI()(
	{
		floating = {
			attachTo = .Parent,
			attachment = {element = .CenterCenter, parent = .CenterCenter},
			pointerCaptureMode = .Passthrough,
		},
	},
	) {icon(.Spinner)}
}

// Icons are white. A tint borrows a static color, so it outlives the layout.
icon :: proc(id: Icon, size: f32 = 48, tint: ^clay.Color = nil) {
	if clay.UI()(
	{
		layout = {
			sizing = {
				width = clay.SizingFixed(scaled(size)),
				height = clay.SizingFixed(scaled(size)),
			},
		},
		image = {imageData = rawptr(render_assets.icons[id])},
		userData = tint,
	},
	) {}
}
