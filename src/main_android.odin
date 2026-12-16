#+build linux:android
package main

import "./http"
import "base:runtime"
import "core:c"
import "core:log"
import "core:sync"
import "core:sys/android"
import sdl "vendor:sdl3"

APP_ID :: #config(APP_ID, "org.hyperpuncher.leantube")
APP_VERSION :: #config(APP_VERSION, "dev")

@(private = "file")
android_backgrounded: i32
@(private = "file")
android_device_reset: i32

@(private = "file")
android_event_filter :: proc "c" (_: rawptr, event: ^sdl.Event) -> bool {
	if event == nil {return true}
	#partial switch event.type {
	case .TERMINATING:
		context = runtime.default_context()
		running = false
		return false
	case .WILL_ENTER_BACKGROUND:
		sync.atomic_store(&android_backgrounded, 1)
		context = runtime.default_context()
		if !browsing && !paused {
			_ = player_pause(true)
		}
		return false
	case .DID_ENTER_BACKGROUND:
		sync.atomic_store(&android_backgrounded, 1)
		return false
	case .WILL_ENTER_FOREGROUND, .DID_ENTER_FOREGROUND:
		sync.atomic_store(&android_backgrounded, 0)
		context = runtime.default_context()
		dirty = true
		return false
	case .RENDER_DEVICE_RESET:
		sync.atomic_store(&android_device_reset, 1)
		return false
	}
	return true
}

@(export)
SDL_main :: proc "c" (argc: c.int, argv: [^]cstring) -> c.int {
	_ = argc
	_ = argv
	context = runtime.default_context()
	run_android()
	return 0
}

@(private = "file")
run_android :: proc() {
	running = true
	browsing = true
	dirty = true
	return_to_grid = false
	touch_mode = !sdl.IsTV()
	sync.atomic_store(&android_backgrounded, 0)
	sync.atomic_store(&android_device_reset, 0)
	_ = android.redirect_stdio_to_logcat("LeanTube")
	_ = sdl.SetHint(sdl.HINT_ANDROID_TRAP_BACK_BUTTON, "1")
	_ = sdl.SetHint(sdl.HINT_RENDER_VSYNC, "1")
	// SDL3's Android WaitEventTimeoutNS pushes POLL_SENTINEL inside its wait loop,
	// which triggers LIFECYCLE_WAKE and turns idle waits into a 100% CPU spin.
	_ = sdl.SetHint(sdl.HINT_POLL_SENTINEL, "0")
	if sdl.IsTV() {
		_ = sdl.SetHint(sdl.HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight")
	}
	context.logger = init_logging()
	defer close_logging()
	_ = sdl.SetAppMetadata("LeanTube", APP_VERSION, APP_ID)

	env := cast(^android.JNIEnv)sdl.GetAndroidJNIEnv()
	if !http.init_android(env) || !init_android_player_bridge(env) {
		log.error("android JNI bridge initialization failed")
		return
	}
	defer {
		close_android_player_bridge(cast(^android.JNIEnv)sdl.GetAndroidJNIEnv())
		http.close_android(cast(^android.JNIEnv)sdl.GetAndroidJNIEnv())
	}

	if storage := sdl.GetAndroidInternalStoragePath(); storage != nil {
		app_directory = string(storage)
		auth_directory = app_directory
	}

	if !sdl.Init({.VIDEO}) {
		log.errorf("SDL init failed: %s", sdl.GetError())
		return
	}

	// Request GLES2 and an 8-bit alpha channel up front so CreateRenderer
	// does not reconfigure the window and the surface composites cleanly
	// over the hardware Media3/ExoPlayer SurfaceView behind it.
	_ = sdl.GL_SetAttribute(.CONTEXT_PROFILE_MASK, c.int(sdl.GL_CONTEXT_PROFILE_ES))
	_ = sdl.GL_SetAttribute(.CONTEXT_MAJOR_VERSION, 2)
	_ = sdl.GL_SetAttribute(.CONTEXT_MINOR_VERSION, 0)
	_ = sdl.GL_SetAttribute(.RED_SIZE, 8)
	_ = sdl.GL_SetAttribute(.GREEN_SIZE, 8)
	_ = sdl.GL_SetAttribute(.BLUE_SIZE, 8)
	_ = sdl.GL_SetAttribute(.ALPHA_SIZE, 8)

	win_flags: sdl.WindowFlags = {.OPENGL, .TRANSPARENT, .FULLSCREEN}
	if !sdl.IsTV() {win_flags += {.RESIZABLE}}
	window := sdl.CreateWindow("LeanTube", 0, 0, win_flags)
	if window == nil {
		log.errorf("window failed: %s", sdl.GetError())
		sdl.Quit()
		return
	}
	renderer := sdl.CreateRenderer(window, "opengles2")
	if renderer == nil {
		log.errorf("renderer failed: %s", sdl.GetError())
		sdl.DestroyWindow(window)
		sdl.Quit()
		return
	}
	_ = sdl.SetRenderVSync(renderer, 1)
	_ = sdl.SetRenderDrawBlendMode(renderer, sdl.BLENDMODE_BLEND)

	clay_memory := open_clay()
	defer {
		if search_editing {finish_search_input(window)}
		stop_playback()
		close_login_screen()
		stop_network()
		close_search()
		clear_recent_searches()
		clear_browse_history()
		delete(browse_id)
		delete(browse_params)
		delete(browse_filter)
		clear_catalog()
		close_fade()
		close_icons()
		close_text()
		sdl.DestroyRenderer(renderer)
		sdl.DestroyWindow(window)
		sdl.Quit()
		delete(clay_memory)
	}

	sdl.SetEventFilter(android_event_filter, nil)

	if !open_text(renderer) {
		log.errorf("UI assets failed: %s", sdl.GetError())
		return
	}
	_ = load_config()
	_ = load_recent_searches()
	init_player()
	if start_network() {
		start_default_section(window)
	} else {
		show_notice("Network unavailable")
	}

	if !render(renderer) {
		log.errorf("initial frame failed: %s", sdl.GetError())
		return
	}
	dirty = false

	previous_frame := sdl.GetTicks()
	for running {
		defer free_all(context.temp_allocator)
		if return_to_grid {stop_touch(); stop_playback()}
		hidden := sync.atomic_load(&android_backgrounded) != 0
		if sync.atomic_exchange(&android_device_reset, 0) != 0 {
			close_fade()
			close_icons()
			close_text()
			close_image_textures()
			for &tex in textures {
				if tex != nil {sdl.DestroyTexture(tex); tex = nil}
			}
			for &tex in card_avatars {
				if tex != nil {sdl.DestroyTexture(tex); tex = nil}
			}
			if channel_avatar != nil {sdl.DestroyTexture(channel_avatar); channel_avatar = nil}
			if player_channel_avatar != nil {
				sdl.DestroyTexture(player_channel_avatar)
				player_channel_avatar = nil
			}
			if login_qr != nil {sdl.DestroyTexture(login_qr); login_qr = nil}
			for &tex in account_avatars {
				if tex != nil {sdl.DestroyTexture(tex); tex = nil}
			}
			if !open_text(renderer) {break}
			if len(catalog.videos) > 0 {queue_catalog_images(0)}
			dirty = true
		}

		wheel: f32
		event: sdl.Event
		idle_cap: i32 = browsing ? -1 : (player_controls_visible() || resolving ? 100 : 250)
		wait_ms := next_event_timeout_ms(sdl.GetTicks(), idle_cap, hidden)
		if sdl.WaitEventTimeout(&event, wait_ms) {
			for {
				if event.type == .KEY_DOWN && !event.key.repeat {
					code := input_key(event.key.raw, event.key.key)
					if (code == sdl.K_AC_BACK || code == sdl.K_ESCAPE) &&
					   browsing &&
					   !card_menu &&
					   !settings_open &&
					   !account_menu &&
					   !login_screen &&
					   !search_editing &&
					   len(browse_history) == 0 &&
					   !(rail_active == .Playlists &&
							   browse_id != NAV_ITEMS[.Playlists].browse_id) {
						_ = sdl.MinimizeWindow(window)
						if !sdl.PollEvent(&event) {break}
						continue
					}
				}
				wheel += handle_event(renderer, event)
				if !sdl.PollEvent(&event) {break}
			}
		}
		apply_pending_quality(renderer)
		poll_network(renderer)
		poll_player()
		poll_card_press(sdl.GetTicks())
		poll_login_tick()
		apply_pending_seek(sdl.GetTicks())
		auto_skip_sponsor()
		expire_player_controls()
		now := sdl.GetTicks()
		expire_toast(now)
		frame_dt := f32(min(now - previous_frame, 50)) / 1000
		previous_frame = now
		if !hidden && (dirty || loading_active() || scroll_animating()) {
			if !render(renderer, wheel, frame_dt) {break}
			dirty = false
		}
	}
}
