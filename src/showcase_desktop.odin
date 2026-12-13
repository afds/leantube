#+build linux:default amd64, linux:default arm64
package main

import "./model"
import sb "./sponsorblock"
import yt "./youtube"
import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

UI_SHOWCASE :: #config(UI_SHOWCASE, false)
SHOWCASE_CORNER_RADIUS :: f32(20)

@(private = "file")
Showcase_Video :: struct {
	title, channel, channel_id:  string,
	duration_label, meta:        string,
	watched_percent:             f32,
	thumbnail_path, avatar_path: string,
}

@(private = "file")
Showcase_Manifest :: struct {
	account_avatar:    string,
	selected:          int,
	subscriptions_out: string,
	player_out:        string,
	videos:            []Showcase_Video,
	player:            struct {
		title, channel_id, avatar_path, frame_path: string,
		duration_ms, position_s, buffered_ahead_s:  f64,
		rate:                                       f64,
		width, height:                              int,
		audio_tracks:                               []string,
		subtitles:                                  []string,
		sponsors:                                   []struct {
			start_ms, end_ms: f64,
		},
	},
}

@(private = "file")
load_showcase_texture :: proc(
	renderer: ^sdl.Renderer,
	path: string,
	target: i32 = 0,
) -> ^sdl.Texture {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {return nil}
	defer delete(bytes)
	surface := decode_image(bytes, target)
	if surface == nil {return nil}
	defer sdl.DestroySurface(surface)
	return upload_surface(renderer, surface)
}

@(private = "file")
round_surface_corners :: proc(surface: ^sdl.Surface, radius: f32) {
	w, h := int(surface.w), int(surface.h)
	cx, cy := f32(w) * 0.5, f32(h) * 0.5
	hx, hy := cx - radius, cy - radius
	margin := min(int(math.ceil(radius)) + 2, min(w, h) / 2)
	buf := ([^]u8)(surface.pixels)
	pitch := int(surface.pitch)
	for py in 0 ..< h {
		if py >= margin && py < h - margin {continue}
		qy := abs((f32(py) + 0.5) - cy) - hy
		if qy <= 0 {continue}
		row := buf[py * pitch:]
		for side in 0 ..< 2 {
			x0 := side == 0 ? 0 : w - margin
			x1 := side == 0 ? margin : w
			for px in x0 ..< x1 {
				qx := abs((f32(px) + 0.5) - cx) - hx
				if qx <= 0 {continue}
				d := math.sqrt(qx * qx + qy * qy) - radius
				cov := clamp(0.5 - d, 0, 1)
				row[px * 4 + 3] = u8(math.round(f32(row[px * 4 + 3]) * cov))
			}
		}
	}
}

@(private = "file")
save_showcase_png :: proc(renderer: ^sdl.Renderer, path: string) {
	raw := sdl.RenderReadPixels(renderer, nil)
	assert(raw != nil, string(sdl.GetError()))
	defer sdl.DestroySurface(raw)
	pixels := sdl.ConvertSurface(raw, .RGBA32)
	assert(pixels != nil, string(sdl.GetError()))
	defer sdl.DestroySurface(pixels)
	round_surface_corners(pixels, SHOWCASE_CORNER_RADIUS)
	cpath := strings.clone_to_cstring(path)
	defer delete(cpath)
	assert(sdl.SavePNG(pixels, cpath), string(sdl.GetError()))
}

run_showcase :: proc(renderer: ^sdl.Renderer) {
	assert(len(os.args) >= 2, "expected showcase manifest path")
	data, read_err := os.read_entire_file(os.args[1], context.allocator)
	assert(read_err == nil, "could not read showcase manifest")
	defer delete(data)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	manifest: Showcase_Manifest
	assert(
		json.unmarshal(data, &manifest, allocator = mem.dynamic_arena_allocator(&arena)) == nil,
		"invalid showcase manifest",
	)

	// Subscriptions grid.
	auth_accounts = make([dynamic]Auth_Token)
	append(&auth_accounts, Auth_Token{})
	auth_active = 0
	signed_in = true
	account_avatars[0] = load_showcase_texture(renderer, manifest.account_avatar, 132)
	assert(account_avatars[0] != nil, "could not load showcase account avatar")
	defer {
		close_account_avatars()
		delete(auth_accounts)
		clear_player_channel()
	}

	rail_active = .Subscriptions
	rail_cursor = .Subscriptions
	selected = manifest.selected
	library_focus_pending = true

	count := len(manifest.videos)
	assert(count > 0, "expected at least one showcase video")
	resize(&textures, count)
	resize(&card_avatars, count)
	for v, i in manifest.videos {
		append(
			&catalog.videos,
			model.Video {
				title = strings.clone(v.title),
				channel = strings.clone(v.channel),
				duration_label = strings.clone(v.duration_label),
				meta = strings.clone(v.meta),
				watched_percent = v.watched_percent,
				cover_index = i,
			},
		)
		append(
			&catalog.videos[i].actions,
			model.Card_Action {
				kind = .Browse,
				label = strings.clone("Go to channel"),
				target = strings.clone(v.channel_id),
			},
		)
		textures[i] = load_showcase_texture(renderer, v.thumbnail_path, 536)
		assert(textures[i] != nil, "could not load showcase thumbnail")
		card_avatars[i] = load_showcase_texture(renderer, v.avatar_path, 2 * CARD_AVATAR_SIZE)
		assert(card_avatars[i] != nil, "could not load showcase channel avatar")
	}

	assert(render(renderer), string(sdl.GetError()))
	save_showcase_png(renderer, manifest.subscriptions_out)

	// Player overlay over the video frame.
	p := manifest.player
	browsing = false
	loaded = true
	paused = true
	selected = 0
	delete(catalog.videos[0].title)
	catalog.videos[0].title = strings.clone(p.title)
	duration_ms = p.duration_ms
	rate = p.rate
	stream_width, stream_height = p.width, p.height
	append(
		&player_qualities,
		yt.Video_Quality{width = p.width, height = p.height, fps = 30},
		yt.Video_Quality{width = 1920, height = 1080, fps = 30},
	)
	defer clear_player_qualities()
	timeline = {
		position_ms    = p.position_s * 1000,
		seek_target_ms = -1,
	}
	if p.buffered_ahead_s > 0 {
		_ = model.set_buffered_range(
			&timeline,
			timeline.position_ms,
			min(duration_ms, timeline.position_ms + p.buffered_ahead_s * 1000),
			duration_ms,
		)
	}
	for s in p.sponsors {
		append(&sponsor_segments, sb.Segment{start_ms = s.start_ms, end_ms = s.end_ms})
	}
	for label in p.audio_tracks {
		append(&player_audio_tracks, yt.Audio_Track{label = strings.clone(label)})
	}
	if len(player_audio_tracks) > 0 {player_audio_index = 0}
	for label in p.subtitles {
		append(&player_subtitles, yt.Subtitle_Track{label = strings.clone(label)})
	}
	player_channel_id = strings.clone(p.channel_id)
	player_channel_avatar = load_showcase_texture(renderer, p.avatar_path, 2 * PLAYER_AVATAR_SIZE)
	assert(player_channel_avatar != nil, "could not load showcase player channel avatar")

	frame := load_showcase_texture(renderer, p.frame_path, 1920)
	assert(frame != nil, "could not load showcase player frame")
	defer sdl.DestroyTexture(frame)

	assert(set_color(renderer, COLOR_BACKGROUND) && sdl.RenderClear(renderer))
	assert(sdl.RenderTexture(renderer, frame, nil, nil), string(sdl.GetError()))
	assert(render(renderer, clear_background = false), string(sdl.GetError()))
	save_showcase_png(renderer, manifest.player_out)
}
