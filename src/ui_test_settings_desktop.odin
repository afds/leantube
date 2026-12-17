#+build linux:default amd64, linux:default arm64
package main

import clay "../vendor/clay"
import "./model"
import yt "./youtube"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

check_settings_ui :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) {
	saved_config := app_config
	saved_dir := config_directory
	dir := fmt.aprintf("/tmp/leantube-ui-config-%s", os.args[1])
	path := fmt.aprintf("%s/config.json", dir)
	defer {
		close_settings()
		app_config = saved_config
		config_directory = saved_dir
		_ = os.remove(path)
		_ = os.remove(dir)
		delete(path)
		delete(dir)
	}
	config_directory = dir
	reset_config()

	open_settings()
	snapshot(renderer, surface, "settings")
	menu := clay.GetElementData(clay.ID("settings-menu"))
	assert(menu.found && menu.boundingBox.width > 0 && menu.boundingBox.height > 0)
	assert(menu.boundingBox.x >= 0 && menu.boundingBox.y >= 0)
	assert(menu.boundingBox.x + menu.boundingBox.width <= view_width)
	assert(menu.boundingBox.y + menu.boundingBox.height <= view_height)

	// Cycle default section and default quality via keyboard.
	assert(settings_selected == 0)
	key(sdl.K_RIGHT)
	assert(app_config.default_section != .Subscriptions)
	key(sdl.K_DOWN)
	assert(settings_selected == 1)
	key(sdl.K_RIGHT)
	assert(app_config.default_quality == .P2160)

	// Move Subscriptions up above Search and hide Search.
	key(sdl.K_DOWN)
	assert(settings_selected == 2)
	key(sdl.K_RETURN)
	assert(!config_section_visible(.Search))
	key(sdl.K_DOWN)
	key(sdl.K_LEFT)
	assert(app_config.sections[0].id == .Subscriptions)
	assert(render(renderer))
	assert(!clay.GetElementData(clay.ID("navigation-item", u32(Navigation.Search))).found)

	key(sdl.K_AC_BACK)
	assert(!settings_open)
}

check_channels_ui :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) {
	saved_catalog := catalog
	saved_textures := textures
	saved_avatars := card_avatars
	saved_selected := selected
	saved_rail := rail_active
	catalog = {}
	textures = nil
	card_avatars = nil
	defer {
		clear_catalog()
		catalog = saved_catalog
		textures = saved_textures
		card_avatars = saved_avatars
		selected = saved_selected
		rail_active = saved_rail
		catalog_revision += 1
		labels_release()
		library_focus_pending = true
	}

	count := 9
	resize(&textures, count)
	resize(&card_avatars, count)
	for i in 0 ..< count {
		append(
			&catalog.videos,
			model.Video {
				browse_id = fmt.aprintf("UCchannel%014d", i),
				title = fmt.aprintf("Subscribed Channel %d", i + 1),
				meta = strings.clone("1.2M subscribers · 420 videos"),
				cover_index = i,
			},
		)
		card_avatars[i] = load_texture(renderer, "tests/ui/cover.webp")
		assert(card_avatars[i] != nil)
	}
	selected = 0
	rail_active = .Channels
	catalog_revision += 1
	labels_release()
	library_focus_pending = true
	snapshot(renderer, surface, "channels")

	first := clay.GetElementData(clay.ID("video", 0))
	avatar := clay.GetElementData(clay.ID("channel-card-avatar", 0))
	assert(first.found && avatar.found)
	assert(avatar.boundingBox.width == avatar.boundingBox.height)
	assert(first.boundingBox.height < scaled(140), "channel cards should stay compact")
}

check_quality_ui :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) {
	// Single-quality streams must not open a 1-item quality menu.
	single := yt.Stream {
		url    = strings.clone("https://media.example/720"),
		width  = 1280,
		height = 720,
		fps    = 30,
	}
	append(
		&single.qualities,
		yt.Video_Quality {
			url = strings.clone("https://media.example/720"),
			width = 1280,
			height = 720,
			fps = 30,
		},
	)
	set_player_stream_qualities(&single)
	yt.stream_destroy(&single)
	assert(render(renderer))
	assert(!clay.GetElementData(clay.ID("player-audio")).found, "single audio must stay hidden")
	assert(
		!clay.GetElementData(clay.ID("player-subtitles")).found,
		"missing subtitles must stay hidden",
	)
	key(sdl.K_MENU)
	assert(!player_menu_open(), "single-quality stream must not open quality selector")

	stream := yt.Stream {
		url    = strings.clone("https://media.example/2160"),
		width  = 3840,
		height = 2160,
		fps    = 60,
		is_pq  = true,
	}
	append(
		&stream.qualities,
		yt.Video_Quality {
			url = strings.clone("https://media.example/2160"),
			width = 3840,
			height = 2160,
			fps = 60,
			is_pq = true,
			hdr = true,
		},
		yt.Video_Quality {
			url = strings.clone("https://media.example/1080"),
			width = 1920,
			height = 1080,
			fps = 60,
		},
		yt.Video_Quality {
			url = strings.clone("https://media.example/720"),
			width = 1280,
			height = 720,
			fps = 30,
		},
		yt.Video_Quality {
			url = strings.clone("https://media.example/480"),
			width = 854,
			height = 480,
			fps = 30,
		},
	)
	append(
		&stream.audio_tracks,
		yt.Audio_Track {
			url = strings.clone("https://media.example/audio-en"),
			label = strings.clone("English"),
			is_original = true,
		},
		yt.Audio_Track {
			url = strings.clone("https://media.example/audio-es"),
			label = strings.clone("Spanish"),
		},
	)
	stream.audio_url = strings.clone("https://media.example/audio-en")
	append(
		&stream.subtitles,
		yt.Subtitle_Track {
			url = strings.clone("https://media.example/sub-en"),
			label = strings.clone("English"),
		},
		yt.Subtitle_Track {
			url = strings.clone("https://media.example/sub-auto"),
			label = strings.clone("English"),
			is_auto = true,
		},
	)
	append(
		&stream.chapters,
		yt.Chapter{start_ms = 0, title = strings.clone("Intro")},
		yt.Chapter{start_ms = duration_ms * 0.35, title = strings.clone("Mixing")},
		yt.Chapter{start_ms = duration_ms * 0.70, title = strings.clone("Taste test")},
	)
	set_player_stream_qualities(&stream)
	yt.stream_destroy(&stream)
	defer clear_player_qualities()

	assert(render(renderer))
	assert(clay.GetElementData(clay.ID("quality")).found)
	assert(clay.GetElementData(clay.ID("player-audio")).found)
	assert(clay.GetElementData(clay.ID("player-subtitles")).found)
	assert(
		clay.GetElementData(clay.ID("chapter-gap", 1)).found,
		"chapter divider must appear on timeline",
	)

	// Remote D-pad: DOWN enters controls (Speed -> Audio -> Subtitles -> Quality).
	show_player_controls()
	key(sdl.K_DOWN)
	assert(player_focus == .Controls && player_control_cursor == .Speed)
	key(sdl.K_RETURN)
	assert(player_menu == .Speed)
	key(sdl.K_DOWN)
	key(sdl.K_RETURN)
	assert(!player_menu_open() && rate == 1.25)

	// Move right to Audio and switch to Spanish.
	key(sdl.K_RIGHT)
	assert(player_control_cursor == .Audio)
	key(sdl.K_RETURN)
	assert(player_menu == .Audio)
	key(sdl.K_DOWN)
	key(sdl.K_RETURN)
	apply_pending_quality(renderer)
	assert(player_audio_index == 1 && player_audio_url == "https://media.example/audio-es")

	// Move right to Subtitles, enable English, inject a cue, verify xenon-style rendering.
	key(sdl.K_RIGHT)
	assert(player_control_cursor == .Subtitles)
	key(sdl.K_RETURN)
	assert(player_menu == .Subtitles)
	key(sdl.K_DOWN)
	key(sdl.K_RETURN)
	assert(player_subtitle_index == 0)
	append(
		&subtitle_cues,
		yt.Subtitle_Cue {
			start_ms = 0,
			end_ms = duration_ms + 1000,
			text = strings.clone("Caffeine-free Red Bull test"),
		},
	)
	assert(render(renderer))
	assert(subtitle_bounds.w > 0 && subtitle_bounds.h > 0, "active subtitle must draw")
	visible_sub_y := subtitle_bounds.y
	hide_player_controls()
	assert(render(renderer))
	assert(subtitle_bounds.y > visible_sub_y, "subtitle must drop lower when controls hide")
	show_player_controls()

	// Move from timeline to channel via UP, and back down to timeline.
	key(sdl.K_UP)
	assert(player_focus == .Channel)
	key(sdl.K_DOWN)
	assert(player_focus == .Timeline)

	// Open Quality menu via Menu key and pick 720p.
	key(sdl.K_MENU)
	assert(player_menu == .Quality && player_controls_visible())
	snapshot(renderer, surface, "player-quality")
	qmenu := clay.GetElementData(clay.ID("player-menu"))
	assert(qmenu.found && qmenu.boundingBox.x >= 0 && qmenu.boundingBox.y >= 0)
	assert(qmenu.boundingBox.x + qmenu.boundingBox.width <= view_width)
	assert(qmenu.boundingBox.y + qmenu.boundingBox.height <= view_height)

	// Move down to 720p and apply it.
	key(sdl.K_DOWN)
	key(sdl.K_DOWN)
	key(sdl.K_RETURN)
	apply_pending_quality(renderer)
	assert(!player_menu_open())
	assert(stream_width == 1280 && stream_height == 720)
	assert(player_quality_index == 2)

	// Desktop click on video toggles play/pause; double-click toggles fullscreen without delay;
	// fullscreen pill renders and toggles fullscreen.
	saved_fs_avail, saved_fs := desktop_fullscreen_available, desktop_fullscreen
	defer {desktop_fullscreen_available, desktop_fullscreen = saved_fs_avail, saved_fs}
	desktop_fullscreen_available, desktop_fullscreen = true, false
	assert(render(renderer))
	fs_btn := clay.GetElementData(clay.ID("player-fullscreen"))
	assert(
		fs_btn.found && fs_btn.boundingBox.width > 0,
		"desktop player must show fullscreen button",
	)
	pointer_down(
		renderer,
		fs_btn.boundingBox.x + fs_btn.boundingBox.width / 2,
		fs_btn.boundingBox.y + fs_btn.boundingBox.height / 2,
	)
	pointer_up(
		renderer,
		fs_btn.boundingBox.x + fs_btn.boundingBox.width / 2,
		fs_btn.boundingBox.y + fs_btn.boundingBox.height / 2,
		1,
	)
	assert(desktop_fullscreen, "fullscreen button click must toggle fullscreen")
	pointer_down(
		renderer,
		fs_btn.boundingBox.x + fs_btn.boundingBox.width / 2,
		fs_btn.boundingBox.y + fs_btn.boundingBox.height / 2,
	)
	pointer_up(
		renderer,
		fs_btn.boundingBox.x + fs_btn.boundingBox.width / 2,
		fs_btn.boundingBox.y + fs_btn.boundingBox.height / 2,
		1,
	)
	assert(!desktop_fullscreen)

	video_was_paused := paused
	pointer_down(renderer, view_width / 2, view_height / 2)
	pointer_up(renderer, view_width / 2, view_height / 2, 1)
	assert(paused != video_was_paused, "single click on video must toggle play/pause")
	pointer_down(renderer, view_width / 2, view_height / 2)
	pointer_up(renderer, view_width / 2, view_height / 2, 2)
	assert(
		paused == video_was_paused && desktop_fullscreen,
		"double click on video must restore play/pause and toggle fullscreen",
	)
	desktop_fullscreen = false

	// Mouse clicks activate on release over the pressed control, cancel on drag-off,
	// scope hover to the pressed control, and dismiss popups on mouse down.
	assert(render(renderer))
	toggle_box := clay.GetElementData(clay.ID("player-toggle")).boundingBox
	rate_box := clay.GetElementData(clay.ID("rate")).boundingBox
	track_box := clay.GetElementData(clay.ID("timeline")).boundingBox
	tx, ty := toggle_box.x + toggle_box.width / 2, toggle_box.y + toggle_box.height / 2
	rx, ry := rate_box.x + rate_box.width / 2, rate_box.y + rate_box.height / 2
	mouse_btn :: proc(renderer: ^sdl.Renderer, kind: sdl.EventType, x, y: f32) {
		ev := sdl.Event {
			type = kind,
		}
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = x, y
		handle_event(renderer, ev)
	}
	mouse_move :: proc(renderer: ^sdl.Renderer, x, y: f32, held: bool) {
		ev := sdl.Event {
			type = .MOUSE_MOTION,
		}
		ev.motion.x, ev.motion.y = x, y
		if held {ev.motion.state = {.LEFT}}
		handle_event(renderer, ev)
	}
	was_paused := paused
	mouse_btn(renderer, .MOUSE_BUTTON_DOWN, tx, ty)
	assert(paused == was_paused, "mouse down must not activate toggle button yet")
	mouse_move(renderer, rx, ry, true)
	assert(!pointer_hovered(clay.ID("rate")), "dragging onto another control must not hover it")
	mouse_btn(renderer, .MOUSE_BUTTON_UP, rx, ry)
	assert(paused == was_paused && !player_menu_open(), "drag-off must cancel click")

	// Press and release on the same control opens its menu; outside mouse-down dismisses
	// without activating the button underneath on release.
	mouse_btn(renderer, .MOUSE_BUTTON_DOWN, rx, ry)
	assert(!player_menu_open(), "rate pill must activate on mouse up")
	mouse_btn(renderer, .MOUSE_BUTTON_UP, rx, ry)
	assert(player_menu == .Speed, "mouse up on pressed pill must open menu")
	assert(render(renderer))
	mouse_btn(renderer, .MOUSE_BUTTON_DOWN, tx, ty)
	assert(!player_menu_open() && paused == was_paused, "outside mouse down must dismiss menu")
	mouse_btn(renderer, .MOUSE_BUTTON_UP, tx, ty)
	assert(paused == was_paused, "releasing after menu dismissal must not click underneath")

	// Direct timeline scrubbing starts on mouse down, tracks drag, and commits on mouse up.
	scrub_x1 := track_box.x + track_box.width * 0.25
	scrub_x2 := track_box.x + track_box.width * 0.60
	scrub_y := track_box.y + track_box.height / 2
	mouse_btn(renderer, .MOUSE_BUTTON_DOWN, scrub_x1, scrub_y)
	assert(mouse_scrubbing && seek_preview.active)
	mouse_move(renderer, scrub_x2, scrub_y, true)
	assert(math.abs(seek_preview.target_ms - duration_ms * 0.60) < 250)
	mouse_btn(renderer, .MOUSE_BUTTON_UP, scrub_x2, scrub_y)
	assert(!mouse_scrubbing && !seek_preview.active)
	assert(math.abs(timeline.seek_target_ms - duration_ms * 0.60) < 250)
	model.seek_done(&timeline)
	clay.SetPointerState({-1, -1}, false)
}
