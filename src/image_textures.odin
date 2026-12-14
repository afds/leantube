package main

import clay "../vendor/clay"
import "./model"
import "core:fmt"
import "core:hash"
import "core:strings"
import sdl "vendor:sdl3"

// Retain visible feed images, not entire pages. SDL owns reference counting.
IMAGE_TEXTURE_BYTES ::
	24 *
	1024 *
	1024 when ODIN_PLATFORM_SUBTARGET == .Default &&
	ODIN_ARCH == .arm32 else 64 *
	1024 *
	1024
Image_Key :: struct {
	source: u64,
	target: i32,
}
Image_Texture :: struct {
	texture: ^sdl.Texture,
	bytes:   i64,
	used:    u64,
}
image_textures: map[Image_Key]Image_Texture
image_texture_bytes: i64
image_texture_tick: u64

image_key :: proc(source: string, target: i32) -> Image_Key {
	if source == "" {return {}}
	return {hash.fnv64a(transmute([]u8)source), target}
}

retain_image_texture :: proc(key: Image_Key, texture: ^sdl.Texture) {
	if key == {} || texture == nil {return}
	bytes := i64(texture.w) * i64(texture.h) * 4
	if bytes > IMAGE_TEXTURE_BYTES {return}
	if previous, found := &image_textures[key]; found {
		if previous.texture == texture {
			image_texture_tick += 1
			previous.used = image_texture_tick
			return
		}
		image_texture_bytes -= previous.bytes
		sdl.DestroyTexture(previous.texture)
		delete_key(&image_textures, key)
	}
	for image_texture_bytes + bytes > IMAGE_TEXTURE_BYTES {
		oldest: Image_Key
		stamp := max(u64)
		for id, entry in image_textures {
			if entry.used < stamp {oldest, stamp = id, entry.used}
		}
		entry := image_textures[oldest]
		image_texture_bytes -= entry.bytes
		sdl.DestroyTexture(entry.texture)
		delete_key(&image_textures, oldest)
	}
	texture.refcount += 1
	image_texture_tick += 1
	image_textures[key] = {texture, bytes, image_texture_tick}
	image_texture_bytes += bytes
}

// Return an owned reference, released by the existing catalog cleanup.
take_image_texture :: proc(key: Image_Key) -> ^sdl.Texture {
	entry, found := &image_textures[key]
	if !found {return nil}
	image_texture_tick += 1
	entry.used = image_texture_tick
	entry.texture.refcount += 1
	return entry.texture
}

close_image_textures :: proc() {
	for _, entry in image_textures {sdl.DestroyTexture(entry.texture)}
	delete(image_textures)
	image_textures = nil
	image_texture_bytes, image_texture_tick = 0, 0
}

card_image_source :: proc(video: model.Video, avatar: bool) -> string {
	if model.video_is_channel(video) {
		if !avatar {return ""}
		return video.avatar_url != "" ? video.avatar_url : video.browse_id
	}
	if avatar {return video.avatar_url != "" ? video.avatar_url : model.video_channel_id(video)}
	return video.thumbnail_url != "" ? video.thumbnail_url : video.id
}

card_avatar_target :: proc(video: model.Video) -> i32 {
	return model.video_is_channel(video) ? 2 * CHANNEL_CARD_AVATAR_SIZE : 2 * CARD_AVATAR_SIZE
}

preserve_catalog_images :: proc() {
	if clay.GetCurrentContext() == nil {return}
	viewport := clay.GetElementData(clay.ID("library-scroll"))
	if !viewport.found {return}
	clip := pixel_bounds(
		{
			viewport.boundingBox.x,
			viewport.boundingBox.y,
			viewport.boundingBox.width,
			viewport.boundingBox.height,
		},
	)
	first, last := visible_rows()
	shown_first, shown_last := len(catalog.videos), 0
	defer if shown_first < shown_last {set_visible_images(shown_first, shown_last)}
	for i in first * grid_columns ..< min(last * grid_columns, len(catalog.videos)) {
		video := catalog.videos[i]
		card := clay.GetElementData(clay.ID("video", u32(i)))
		box := card.boundingBox
		visible: sdl.Rect
		if !card.found ||
		   !sdl.GetRectIntersection(
				   pixel_bounds({box.x, box.y, box.width, box.height}),
				   clip,
				   &visible,
			   ) {continue}
		index := video.cover_index
		shown_first, shown_last = min(shown_first, index), max(shown_last, index + 1)
		if index >= 0 && index < len(textures) {
			retain_image_texture(image_key(card_image_source(video, false), 0), textures[index])
		}
		if index >= 0 && index < len(card_avatars) {
			retain_image_texture(
				image_key(card_image_source(video, true), card_avatar_target(video)),
				card_avatars[index],
			)
		}
	}
	retain_image_texture(
		image_key(catalog.channel.avatar_url, 2 * CHANNEL_AVATAR_SIZE),
		channel_avatar,
	)
}

append_image_request :: proc(
	jobs: ^[dynamic]Image_Request,
	source: string,
	slot: ^^sdl.Texture,
	index: int,
	target: i32,
) -> bool {
	if source == "" || slot^ != nil {return false}
	slot^ = take_image_texture(image_key(source, target))
	if slot^ != nil {return true}
	append(
		jobs,
		Image_Request{source = strings.clone(source), index = index, target = target, page = page},
	)
	return false
}

// Restore cached images for new cards. Queue only missing images.
queue_catalog_images :: proc(first_cover: int) {
	jobs: [dynamic]Image_Request
	restored := 0
	if first_cover == 0 {
		restored = int(
			append_image_request(
				&jobs,
				catalog.channel.avatar_url,
				&channel_avatar,
				-1,
				2 * CHANNEL_AVATAR_SIZE,
			),
		)
	}
	for video in catalog.videos {
		index := video.cover_index
		if index < first_cover {continue}
		for avatar in ([2]bool{false, true}) {
			slot := avatar ? &card_avatars[index] : &textures[index]
			restored += int(
				append_image_request(
					&jobs,
					card_image_source(video, avatar),
					slot,
					index,
					avatar ? card_avatar_target(video) : 0,
				),
			)
		}
	}
	fmt.printf("images restored=%d queued=%d\n", restored, len(jobs))
	queue_images(jobs[:], first_cover == 0)
	delete(jobs)
}

// Cover, card avatar, channel, and player avatar replies share one upload path.
apply_image :: proc(renderer: ^sdl.Renderer, result: ^Network_Result) {
	slot := &channel_avatar
	if result.kind == .Channel_Avatar && result.playback != 0 {
		if browsing || result.playback != playback {return}
		slot = &player_channel_avatar
	}
	if result.kind == .Cover || result.index >= 0 {
		index := result.index
		if index < 0 || index >= len(textures) {return}
		slot = result.kind == .Cover ? &textures[index] : &card_avatars[index]
	}
	if result.surface == nil {return}
	texture := upload_surface(renderer, result.surface)
	if texture == nil {return}
	if slot^ != nil {sdl.DestroyTexture(slot^)}
	slot^ = texture
	dirty = true
}
