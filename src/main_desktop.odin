#+build linux:default amd64, linux:default arm64
package main

import "./model"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

main :: proc() {
	context.logger = init_logging()
	defer close_logging()
	if os.exists("app/fonts/Geist.ttf") {
		app_directory = "app"
	} else if home := os.get_env("HOME", context.allocator); home != "" {
		app_directory = strings.concatenate({home, "/.local/share/leantube"})
		delete(home)
	} else {
		app_directory = "app"
	}
	when UI_TEST || UI_SHOWCASE {
		auth_directory = "build/ui-test"
	} else {
		if base, err := os.user_config_dir(context.temp_allocator); err == nil && base != "" {
			auth_directory = strings.concatenate({strings.trim_right(base, "/"), "/leantube"})
		}
		if auth_directory == "" {auth_directory = app_directory}
		if base, err := os.user_cache_dir(context.temp_allocator); err == nil && base != "" {
			cache_directory = strings.concatenate(
				{strings.trim_right(base, "/"), "/leantube/images"},
			)
		}
		if base, err := os.user_state_dir(context.temp_allocator); err == nil && base != "" {
			state_directory = strings.concatenate({strings.trim_right(base, "/"), "/leantube"})
		}
	}
	window: ^sdl.Window
	surface: ^sdl.Surface
	renderer: ^sdl.Renderer
	defer {
		if renderer != nil {sdl.DestroyRenderer(renderer)}
		if surface != nil {sdl.DestroySurface(surface)}
		if window != nil {sdl.DestroyWindow(window)}
		sdl.Quit()
	}
	when !UI_TEST {
		driver: cstring = UI_SHOWCASE ? "offscreen" : "wayland"
		assert(sdl.SetHintWithPriority(sdl.HINT_VIDEO_DRIVER, driver, .OVERRIDE))
		assert(sdl.SetHint(sdl.HINT_RENDER_DRIVER, "opengles2"))
		assert(sdl.Init({.VIDEO}), string(sdl.GetError()))
		assert(string(sdl.GetCurrentVideoDriver()) == string(driver))
		is_tv := os.exists(AMLOGIC_VPU_CARD)
		allow_opus_audio = true
		playback_limits = {
			{codec = "vp9", width = 3840, height = 2160, fps = 60},
			{codec = "hevc", width = 3840, height = 2160, fps = 60},
			{codec = "h264", width = 3840, height = 2160, fps = 60},
			{
				codec = "av1",
				width = is_tv ? 0 : 3840,
				height = is_tv ? 0 : 2160,
				fps = is_tv ? 0 : 60,
			},
		}
		win_flags: sdl.WindowFlags =
			UI_SHOWCASE ? {} : is_tv ? {.FULLSCREEN, .HIGH_PIXEL_DENSITY} : {.RESIZABLE, .HIGH_PIXEL_DENSITY}
		win_w: i32 = UI_SHOWCASE || is_tv ? 1920 : 1280
		win_h: i32 = UI_SHOWCASE || is_tv ? 1080 : 720
		assert(
			sdl.CreateWindowAndRenderer("LeanTube", win_w, win_h, win_flags, &window, &renderer),
			string(sdl.GetError()),
		)
		when !UI_SHOWCASE {
			_ = sdl.SetRenderVSync(renderer, 1)
			if is_tv {_ = sdl.HideCursor()}
		}
	} else {
		width, height: i32 = 1920, 1080
		if os.args[1] == "720p" {width, height = 1280, 720}
		if os.args[1] == "1440p" {width, height = 2560, 1440}
		if os.args[1] == "4k" {width, height, ui_scale = 3840, 2160, 2}
		surface = sdl.CreateSurface(width, height, .RGBA32)
		assert(surface != nil)
		renderer = sdl.CreateSoftwareRenderer(surface)
		assert(renderer != nil)
	}
	assert(sdl.SetRenderDrawBlendMode(renderer, sdl.BLENDMODE_BLEND))
	when UI_TEST {check_rounded_edges(renderer, surface)}
	assert(open_text(renderer), string(sdl.GetError()))
	defer close_text()
	defer close_fade()
	defer close_icons()
	defer clear_catalog()
	defer {
		close_login_screen()
		stop_network(); close_search(); clear_recent_searches(); delete(sponsor_segments)
		clear_browse_history()
		delete(browse_id); delete(browse_params); delete(browse_filter)
	}
	when UI_TEST {seed_ui_test_catalog(renderer)}
	memory := open_clay()
	defer delete(memory)
	when UI_SHOWCASE {
		run_showcase(renderer)
	} else when UI_TEST {
		instant_animations = true
		check_layout(renderer, surface)
		instant_animations = false
	} else {
		_ = load_config()
		_ = load_recent_searches()
		if start_network() {
			start_default_section(window)
		} else {
			show_notice("Network unavailable")
		}
		run_desktop(renderer)
		if window != nil {_ = sdl.HideWindow(window)}
	}
}

window_hidden :: proc(window: ^sdl.Window) -> bool {
	return window != nil && sdl.GetWindowFlags(window) & {.HIDDEN, .MINIMIZED, .OCCLUDED} != {}
}

toggle_window_fullscreen :: proc(window: ^sdl.Window, ev: sdl.KeyboardEvent) -> bool {
	if window == nil || ev.repeat {return false}
	if ev.mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI) != {} {return false}
	code := input_key(ev.raw, ev.key)
	if code != sdl.K_F11 && (code != sdl.K_F || search_editing) {return false}
	flags := sdl.GetWindowFlags(window)
	if .RESIZABLE not_in flags {return false}
	_ = sdl.SetWindowFullscreen(window, .FULLSCREEN not_in flags)
	dirty = true
	return true
}

run_desktop :: proc(renderer: ^sdl.Renderer) {
	assert(render(renderer), string(sdl.GetError()))
	dirty = false
	window := sdl.GetRenderWindow(renderer)
	for running {
		defer free_all(context.temp_allocator)
		hidden := window_hidden(window)
		wheel: f32
		event: sdl.Event
		wait_ms := next_event_timeout_ms(sdl.GetTicks(), -1, hidden)
		if sdl.WaitEventTimeout(&event, wait_ms) {
			for {
				handled := false
				#partial switch event.type {
				case .KEY_DOWN:
					_ = sdl.HideCursor()
					handled = toggle_window_fullscreen(window, event.key)
				case .WINDOW_MOUSE_ENTER, .FINGER_DOWN:
					_ = sdl.HideCursor()
				case .MOUSE_MOTION:
					if event.motion.which != sdl.TOUCH_MOUSEID &&
					   (event.motion.xrel != 0 || event.motion.yrel != 0) {
						_ = sdl.ShowCursor()
					}
				}
				if !handled {wheel += handle_event(renderer, event)}
				if !sdl.PollEvent(&event) {break}
			}
		}
		if return_to_grid {stop_playback()}
		apply_pending_quality(renderer)
		poll_network(renderer)
		poll_card_press(sdl.GetTicks())
		poll_login_tick()
		apply_pending_seek(sdl.GetTicks())
		expire_player_controls()
		expire_toast(sdl.GetTicks())
		if timeline.seek_target_ms >= 0 {
			timeline.position_ms = timeline.seek_target_ms
			model.seek_done(&timeline)
		}
		hidden = window_hidden(window)
		if !hidden && (dirty || loading_active() || scroll_animating()) {
			assert(render(renderer, wheel), string(sdl.GetError()))
			dirty = false
		}
	}
}
