#+build linux:default amd64, linux:default arm64
package main

import "./model"
import yt "./youtube"
import "core:fmt"
import sdl "vendor:sdl3"

DEV_SMOKE :: #config(DEV_SMOKE, false)
POINTER_CARD_HOLD :: false
DESKTOP_PLAYER_RECOVERIES :: 2
desktop_recoveries: int
desktop_recovery_at: u64

start_text_input :: proc(window: ^sdl.Window) -> bool {return(
		window == nil ||
		sdl.StartTextInput(window) \
	)}
stop_text_input :: proc(window: ^sdl.Window) {if window != nil {_ = sdl.StopTextInput(window)}}
update_text_input :: proc() {}

player_pause :: proc(value: bool) -> bool {
	if active_mpv != nil {
		_ = mpv_set_property_string(active_mpv, "pause", value ? "yes" : "no")
	}
	paused = value
	return true
}
player_rate_supported :: proc() -> bool {return true}
player_rate :: proc(value: f64) -> bool {
	if active_mpv != nil {
		_ = mpv_set_property_string(active_mpv, "speed", fmt.ctprintf("%.2f", value))
	}
	return true
}
player_seek :: proc(ms: f64) -> bool {
	if active_mpv != nil {
		mpv_cmd(active_mpv, "seek", fmt.ctprintf("%.3f", ms / 1000.0), "absolute")
	}
	return true
}

load_video :: proc(
	stream: yt.Stream,
	renderer: ^sdl.Renderer,
	position_ms: f64 = 0,
	start_paused: bool = false,
) {
	when !UI_TEST && !DEV_SMOKE {
		if stream.url != "" {
			resolving = false
			video_id :=
				selected >= 0 && selected < len(catalog.videos) ? catalog.videos[selected].id : ""
			cur_stream := stream
			cur_pos := position_ms
			cur_paused := start_paused
			cur_rate: f64 = 1
			final_ms: f64
			finished: bool
			err_msg: string
			stream_rejected: bool
			for {
				final_ms, finished, err_msg, stream_rejected = play_mpv_stream(
					renderer,
					cur_stream,
					cur_pos,
					cur_paused,
					cur_rate,
				)
				if pending_stream_switch &&
				   player_quality_index >= 0 &&
				   player_quality_index < len(player_qualities) {
					pending_stream_switch = false
					q := player_qualities[player_quality_index]
					cur_stream.url = q.url
					cur_stream.width = q.width
					cur_stream.height = q.height
					cur_stream.fps = q.fps
					cur_stream.is_pq = q.is_pq
					cur_stream.audio_url = player_audio_url
					cur_pos = max(0, final_ms)
					cur_paused = paused
					cur_rate = rate
					continue
				}
				break
			}
			dur_ms := duration_ms > 0 ? duration_ms : stream.duration_ms
			premature_eof := finished && dur_ms > 0 && final_ms < dur_ms - 5000
			now := sdl.GetTicks()
			resume_ms := timeline.seek_target_ms >= 0 ? timeline.seek_target_ms : max(0, final_ms)
			can_recover :=
				!(resume_ms < 5000 && desktop_recoveries >= 1) &&
				desktop_recoveries < DESKTOP_PLAYER_RECOVERIES &&
				(desktop_recovery_at == 0 || now - desktop_recovery_at >= 30_000)
			should_recover :=
				running &&
				!return_to_grid &&
				!browsing &&
				(stream_rejected || err_msg != "" || premature_eof) &&
				can_recover
			if should_recover {
				was_paused := paused
				desktop_recovery_at = now
				desktop_recoveries += 1
				fmt.eprintf(
					"player recovery attempt=%d position_s=%.3f client=%s rejected=%v\n",
					desktop_recoveries,
					resume_ms / 1000,
					stream.client,
					stream_rejected,
				)
				stale: sdl.Event
				for sdl.PollEvent(&stale) {}
				stop_playback(from_recovery = true)
				resolve_selected(resume_ms, was_paused)
				return
			}
			if signed_in && video_id != "" && err_msg == "" && !stream_rejected && final_ms >= 0 {
				if dur_ms > 0 {
					for &video in catalog.videos {
						if video.id == video_id {
							video.watched_percent =
								finished ? 100 : f32(clamp(final_ms / dur_ms * 100, 0, 100))
							video.resume_ms = finished ? 0 : final_ms
						}
					}
				}
				_ = queue_watch_history(
					video_id,
					position_ms / 1000,
					final_ms / 1000,
					account_revision,
					playback,
					finished,
				)
			}
			stale: sdl.Event
			for sdl.PollEvent(&stale) {}
			if !browsing {stop_playback()}
			if err_msg != "" {show_notice(err_msg)}
			return
		}
	}
	start_video()
	if stream.duration_ms > 0 {duration_ms = stream.duration_ms}
	timeline.position_ms = position_ms
	paused = start_paused
}

start_video :: proc() {
	if selected < 0 || selected >= len(catalog.videos) {return}
	desktop_recoveries, desktop_recovery_at = 0, 0
	when !ODIN_TEST && !UI_TEST && !DEV_SMOKE {
		resolve_selected(model.video_resume_position(catalog.videos[selected]))
		return
	}
	browsing = false
	loaded = true
	paused = true
	duration_ms = catalog.videos[selected].duration_ms
	// The host has no stream. Show a typical label so the layout reserves it.
	stream_width, stream_height = 3840, 2160
	timeline = {
		position_ms    = model.video_resume_position(catalog.videos[selected]),
		seek_target_ms = -1,
	}
	rate = 1
	dirty = true
}

switch_player_quality :: proc(stream: yt.Stream, _: ^sdl.Renderer) {
	if active_mpv != nil {
		pending_stream_switch = true
		mpv_stop(active_mpv)
		return
	}
	stream_width, stream_height = stream.width, stream.height
	dirty = true
}

stop_playback :: proc(from_recovery := false) {
	stop_touch()
	if !from_recovery {clear_player_qualities()}
	browsing = true
	resolving = false
	delete(sponsor_segments); sponsor_segments = nil
	return_to_grid = false
	seek_pending = {}
	library_focus_pending = true
	if !from_recovery {desktop_recoveries, desktop_recovery_at = 0, 0}
	dirty = true
}

window_hidden :: proc(window: ^sdl.Window) -> bool {
	return window != nil && sdl.GetWindowFlags(window) & {.HIDDEN, .MINIMIZED, .OCCLUDED} != {}
}

run_dev :: proc(renderer: ^sdl.Renderer) {

	assert(render(renderer), string(sdl.GetError()))
	dirty = false
	started := sdl.GetTicks()
	window := sdl.GetRenderWindow(renderer)
	for running {
		hidden := window_hidden(window)
		wheel: f32
		event: sdl.Event
		wait_ms := next_event_timeout_ms(sdl.GetTicks(), DEV_SMOKE ? 100 : -1, hidden)
		if sdl.WaitEventTimeout(&event, wait_ms) {
			for {
				#partial switch event.type {
				case .KEY_DOWN, .WINDOW_MOUSE_ENTER, .FINGER_DOWN:
					_ = sdl.HideCursor()
				case .MOUSE_MOTION:
					if event.motion.which != sdl.TOUCH_MOUSEID &&
					   (event.motion.xrel != 0 || event.motion.yrel != 0) {
						_ = sdl.ShowCursor()
					}
				}
				wheel += handle_event(renderer, event)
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
		if DEV_SMOKE {
			assert(sdl.GetTicks() - started < 15000, "native search UI startup timed out")
			if !search_loading {
				assert(len(catalog.videos) > 0, "native search returned no videos")
				for texture in textures {
					if texture !=
					   nil {fmt.println("native search, cover upload, and Wayland UI passed"); return}
				}
			}
		}
	}
}
