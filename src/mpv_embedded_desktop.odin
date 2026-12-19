#+build linux:default amd64, linux:default arm64
package main

import "./model"
import sb "./sponsorblock"
import "core:c"
import "core:log"
import "core:strings"
import "core:sync"
import sdl "vendor:sdl3"

MPV_Render_Context :: struct {}

MPV_Render_Param_Type :: enum c.int {
	INVALID            = 0,
	API_TYPE           = 1,
	OPENGL_INIT_PARAMS = 2,
	OPENGL_FBO         = 3,
	FLIP_Y             = 4,
	WL_DISPLAY         = 9,
}

MPV_Render_Param :: struct {
	type: MPV_Render_Param_Type,
	data: rawptr,
}

MPV_OpenGL_Init_Params :: struct {
	get_proc_address:     proc "c" (ctx: rawptr, name: cstring) -> rawptr,
	get_proc_address_ctx: rawptr,
}

MPV_OpenGL_FBO :: struct {
	fbo:             c.int,
	w, h:            c.int,
	internal_format: c.int,
}

MPV_RENDER_UPDATE_FRAME :: u64(1)

MPV_Loop_State :: struct {
	final_ms:         f64,
	cache_end_ms:     f64,
	sync_hold_until:  u64,
	stall_started_ms: u64,
	kms:              bool,
	started:          bool,
	show_osd:         bool,
	osd_dirty:        bool,
	done:             bool,
	finished:         bool,
	err_msg:          string,
}

mpv_handle_event :: proc(
	mpv: ^MPV_Handle,
	ev: ^MPV_Event,
	s: ^MPV_Loop_State,
	controls_shown: bool,
) {
	#partial switch ev.event_id {
	case .PROPERTY_CHANGE:
		if ev.data == nil {return}
		prop := cast(^MPV_Event_Property)ev.data
		if prop.data == nil {return}
		switch ev.reply_userdata {
		case 1:
			if prop.format != .DOUBLE {return}
			pos_s := (cast(^f64)prop.data)^
			if pos_s < 0 {return}
			s.final_ms = pos_s * 1000.0
			timeline.position_ms = s.final_ms
			if sync_subtitles_dirty(s.final_ms) {s.osd_dirty = true}
			if !seek_pending.active && timeline.seek_target_ms < 0 {
				if s.cache_end_ms > 0 &&
				   model.set_buffered_range(&timeline, s.final_ms, s.cache_end_ms, duration_ms) &&
				   controls_shown &&
				   !s.kms {
					s.osd_dirty = true
				}
				if target := sb.skip_target(sponsor_segments[:], s.final_ms, duration_ms);
				   target > s.final_ms {
					sb.mark_skipped(sponsor_segments[:], s.final_ms, target)
					_ = seek_to(target)
					show_notice("Skipped sponsor")
					show_player_controls()
					s.show_osd = true
					s.osd_dirty = true
				}
			}
		case 2:
			if prop.format == .DOUBLE {
				dur_s := (cast(^f64)prop.data)^
				if dur_s > 0 {duration_ms = dur_s * 1000.0; s.osd_dirty = true}
			}
		case 3:
			if prop.format == .FLAG {
				next_paused := (cast(^c.int)prop.data)^ != 0
				if next_paused != paused {
					paused = next_paused
					holding := s.sync_hold_until != 0
					if paused && !holding {show_player_controls(); s.show_osd = true}
					if controls_shown || (paused && !holding) {s.osd_dirty = true}
				}
			}
		case 4:
			if prop.format == .DOUBLE {
				cache_s := (cast(^f64)prop.data)^
				if cache_s >= 0 && !seek_pending.active && timeline.seek_target_ms < 0 {
					s.cache_end_ms = cache_s * 1000.0
					if model.set_buffered_range(
						   &timeline,
						   timeline.position_ms,
						   s.cache_end_ms,
						   duration_ms,
					   ) &&
					   controls_shown &&
					   !s.kms {
						s.osd_dirty = true
					}
				}
			}
		case 5:
			if prop.format == .FLAG {
				buffering := (cast(^c.int)prop.data)^ != 0
				now := sdl.GetTicks()
				if !s.started {
					if buffering && s.stall_started_ms == 0 {
						s.stall_started_ms = now
					}
					return
				}
				next_loaded := !buffering
				if next_loaded != loaded {
					loaded = next_loaded
					s.osd_dirty = true
					if !next_loaded {
						s.stall_started_ms = now
						log.warnf(
							"player: buffering stall pos=%.1fs cache=%.1fs",
							s.final_ms / 1000.0,
							s.cache_end_ms / 1000.0,
						)
					} else if s.stall_started_ms != 0 {
						log.infof(
							"player: buffering resumed after %dms pos=%.1fs cache=%.1fs",
							now - s.stall_started_ms,
							s.final_ms / 1000.0,
							s.cache_end_ms / 1000.0,
						)
						s.stall_started_ms = 0
					}
				}
			}
		}
	case .LOG_MESSAGE:
		if ev.data != nil && !sync.atomic_load(&mpv_stopping) {
			msg := cast(^MPV_Event_Log_Message)ev.data
			txt := strings.trim_right(string(msg.text), "\r\n")
			if txt != "" && !strings.contains(txt, "http") {
				log.warnf("mpv[%s]: %s", msg.prefix, txt)
			}
		}
	case .PLAYBACK_RESTART:
		if !s.started && s.stall_started_ms != 0 {
			if wait_ms := sdl.GetTicks() - s.stall_started_ms; wait_ms >= 2000 {
				log.warnf("player: initial buffering took %dms", wait_ms)
			}
			s.stall_started_ms = 0
		}
		s.started = true
		if !loaded {
			loaded = true
			s.osd_dirty = true
		}
		if timeline.seek_target_ms >= 0 {
			model.seek_done(&timeline)
			s.final_ms = timeline.position_ms
			cache_s: f64
			if mpv_get_property(mpv, "demuxer-cache-time", .DOUBLE, &cache_s) >= 0 && cache_s > 0 {
				s.cache_end_ms = cache_s * 1000.0
			} else if s.cache_end_ms <= s.final_ms {
				s.cache_end_ms = 0
			}
			if s.cache_end_ms > s.final_ms {
				_ = model.set_buffered_range(&timeline, s.final_ms, s.cache_end_ms, duration_ms)
			}
			if controls_shown {s.osd_dirty = true}
		}
	case .SHUTDOWN:
		s.done = true
	case .END_FILE:
		s.done = true
		if ev.data != nil {
			ef := cast(^MPV_Event_End_File)ev.data
			if ef.reason == .ERROR {
				s.err_msg = string(mpv_error_string(ef.error))
				log.errorf("player: end_file error=%s pos=%.1fs", s.err_msg, s.final_ms / 1000.0)
			} else {
				s.finished = ef.reason == .EOF
			}
		}
	}
}

@(private = "file")
mpv_wakeup_event: sdl.EventType
@(private = "file")
mpv_render_event: sdl.EventType
@(private = "file")
mpv_render_pending: bool

@(private = "file")
mpv_gl_get_proc_address :: proc "c" (_: rawptr, name: cstring) -> rawptr {
	return rawptr(sdl.GL_GetProcAddress(name))
}

@(private = "file")
mpv_on_wakeup :: proc "c" (_: rawptr) {
	if u32(mpv_wakeup_event) == 0 {return}
	ev: sdl.Event
	ev.type = mpv_wakeup_event
	_ = sdl.PushEvent(&ev)
}

@(private = "file")
mpv_on_render_update :: proc "c" (_: rawptr) {
	sync.atomic_store(&mpv_render_pending, true)
	if u32(mpv_render_event) == 0 {return}
	ev: sdl.Event
	ev.type = mpv_render_event
	_ = sdl.PushEvent(&ev)
}

// Render libmpv directly into LeanTube's single SDL3/GLES2 Wayland window.
// Eliminates the second Wayland window, fullscreen flicker, and CPU overlay path.
play_mpv_embedded :: proc(
	renderer: ^sdl.Renderer,
	mpv: ^MPV_Handle,
	start_ms: f64,
) -> (
	final_ms: f64,
	finished: bool,
	err_msg: string,
) {
	final_ms = start_ms
	if u32(mpv_wakeup_event) == 0 {
		base := sdl.RegisterEvents(2)
		if base != 0 {
			mpv_wakeup_event = sdl.EventType(base)
			mpv_render_event = sdl.EventType(base + 1)
		}
	}
	sync.atomic_store(&mpv_render_pending, false)

	// Make sure SDL's GLES2 context is current before creating the mpv render context.
	_ = sdl.FlushRenderer(renderer)
	window := sdl.GetRenderWindow(renderer)
	wl_display: rawptr
	if window != nil {
		wl_display = sdl.GetPointerProperty(
			sdl.GetWindowProperties(window),
			sdl.PROP_WINDOW_WAYLAND_DISPLAY_POINTER,
			nil,
		)
	}
	api_type := cstring("opengl")
	gl_init := MPV_OpenGL_Init_Params {
		get_proc_address = mpv_gl_get_proc_address,
	}
	params := [4]MPV_Render_Param {
		{type = .API_TYPE, data = rawptr(api_type)},
		{type = .OPENGL_INIT_PARAMS, data = &gl_init},
		wl_display != nil ? {type = .WL_DISPLAY, data = wl_display} : {type = .INVALID},
		{type = .INVALID},
	}
	render_ctx: ^MPV_Render_Context
	if err := mpv_render_context_create(&render_ctx, mpv, raw_data(params[:])); err < 0 {
		return final_ms, false, string(mpv_error_string(err))
	}
	defer {
		mpv_set_wakeup_callback(mpv, nil, nil)
		mpv_render_context_set_update_callback(render_ctx, nil, nil)
		_ = sdl.FlushRenderer(renderer)
		mpv_render_context_free(render_ctx)
		_ = sdl.FlushRenderer(renderer)
	}

	mpv_render_context_set_update_callback(render_ctx, mpv_on_render_update, nil)
	mpv_set_wakeup_callback(mpv, mpv_on_wakeup, nil)
	mpv_cmd(mpv, "loadfile", "leantube://video")

	state := MPV_Loop_State {
		final_ms = start_ms,
	}
	last_sec: i64 = -1
	dirty = true

	for running {
		defer free_all(context.temp_allocator)
		now := sdl.GetTicks()
		hidden := window_hidden(window)
		wait_ms := next_event_timeout_ms(now, -1, hidden)
		if sync.atomic_load(&mpv_render_pending) {wait_ms = 0}

		event: sdl.Event
		if sdl.WaitEventTimeout(&event, wait_ms) {
			for {
				#partial switch event.type {
				case .KEY_DOWN:
					_ = sdl.HideCursor()
					if toggle_window_fullscreen(window, event.key) {break}
					code := input_key(event.key.raw, event.key.key)
					if code == sdl.K_Q && !event.key.repeat {
						return_to_grid = true
					} else if (code == sdl.K_O || code == sdl.K_I) && !event.key.repeat {
						if player_controls_visible(
							
						) {hide_player_controls()} else {show_player_controls()}
						dirty = true
					} else {
						_ = handle_event(renderer, event)
					}
				case .FINGER_DOWN:
					_ = sdl.HideCursor()
					_ = handle_event(renderer, event)
				case .MOUSE_MOTION:
					if event.motion.which != sdl.TOUCH_MOUSEID &&
					   (event.motion.xrel != 0 || event.motion.yrel != 0) {
						_ = sdl.ShowCursor()
					}
					_ = handle_event(renderer, event)
				case:
					if event.type != mpv_wakeup_event && event.type != mpv_render_event {
						_ = handle_event(renderer, event)
					}
				}
				if !sdl.PollEvent(&event) {break}
			}
		}

		poll_network(renderer)
		for ev := mpv_wait_event(mpv, 0);
		    ev != nil && ev.event_id != .NONE;
		    ev = mpv_wait_event(mpv, 0) {
			mpv_handle_event(mpv, ev, &state, player_controls_visible())
			if state.done {return state.final_ms, state.finished, state.err_msg}
			if state.osd_dirty {dirty = true; state.osd_dirty = false}
		}

		if return_to_grid || browsing {
			mpv_stop(mpv)
			continue
		}
		apply_pending_quality(renderer)
		now = sdl.GetTicks()
		apply_pending_seek(now)
		if timeline.seek_target_ms >= 0 && timeline.buffer_end_ms == 0 {state.cache_end_ms = 0}
		expire_player_controls()
		expire_toast(now)
		cur_sec := i64(state.final_ms / 1000.0)
		if player_controls_visible() && cur_sec != last_sec {
			last_sec = cur_sec
			dirty = true
		}

		want_video := false
		if sync.atomic_exchange(&mpv_render_pending, false) {
			flags := mpv_render_context_update(render_ctx)
			want_video = (flags & MPV_RENDER_UPDATE_FRAME) != 0
		}

		hidden = window_hidden(window)
		if !hidden &&
		   (want_video || dirty || !loaded || scroll_animating() || timeline_animating()) {
			if loaded || want_video || state.started {
				_ = sdl.FlushRenderer(renderer)
				out_w, out_h: c.int
				_ = sdl.GetRenderOutputSize(renderer, &out_w, &out_h)
				fbo := MPV_OpenGL_FBO {
					fbo = 0,
					w   = out_w,
					h   = out_h,
				}
				flip_y: c.int = 1
				rparams := [3]MPV_Render_Param {
					{type = .OPENGL_FBO, data = &fbo},
					{type = .FLIP_Y, data = &flip_y},
					{type = .INVALID},
				}
				_ = mpv_render_context_render(render_ctx, raw_data(rparams[:]))
				_ = sdl.FlushRenderer(renderer)
				_ = render(renderer, clear_background = false)
				mpv_render_context_report_swap(render_ctx)
			} else {
				_ = render(renderer)
			}
			dirty = false
		}
	}
	mpv_stop(mpv)
	return state.final_ms, false, ""
}
