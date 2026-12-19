#+build linux:default amd64, linux:default arm64
package main

import clay "../vendor/clay"
import sb "./sponsorblock"
import yt "./youtube"
import "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import sdl "vendor:sdl3"

AMLOGIC_VPU_CARD :: "/dev/dri/by-path/platform-ff900000.vpu-card"
AMLOGIC_HDMI_AUDIO :: "alsa/hdmi:CARD=ODROIDN2,DEV=0"

active_mpv: ^MPV_Handle
mpv_stopping: bool

MPV_Handle :: struct {}

MPV_Format :: enum c.int {
	NONE       = 0,
	STRING     = 1,
	OSD_STRING = 2,
	FLAG       = 3,
	INT64      = 4,
	DOUBLE     = 5,
}

MPV_Event_ID :: enum c.int {
	NONE             = 0,
	SHUTDOWN         = 1,
	LOG_MESSAGE      = 2,
	END_FILE         = 7,
	FILE_LOADED      = 8,
	VIDEO_RECONFIG   = 17,
	PLAYBACK_RESTART = 21,
	PROPERTY_CHANGE  = 22,
}

MPV_Event_Property :: struct {
	name:   cstring,
	format: MPV_Format,
	data:   rawptr,
}


MPV_End_File_Reason :: enum c.int {
	EOF      = 0,
	STOP     = 2,
	QUIT     = 3,
	ERROR    = 4,
	REDIRECT = 5,
}

MPV_Event :: struct {
	event_id:       MPV_Event_ID,
	error:          c.int,
	reply_userdata: u64,
	data:           rawptr,
}

MPV_Event_Log_Message :: struct {
	prefix: cstring,
	level:  cstring,
	text:   cstring,
}

MPV_Event_End_File :: struct {
	reason:                   MPV_End_File_Reason,
	error:                    c.int,
	playlist_entry_id:        i64,
	playlist_insert_id:       i64,
	playlist_insert_num_ents: c.int,
}

foreign import libmpv "system:mpv"
foreign libmpv {
	mpv_create :: proc() -> ^MPV_Handle ---
	mpv_initialize :: proc(ctx: ^MPV_Handle) -> c.int ---
	mpv_terminate_destroy :: proc(ctx: ^MPV_Handle) ---
	mpv_set_option_string :: proc(ctx: ^MPV_Handle, name: cstring, data: cstring) -> c.int ---
	mpv_set_property_string :: proc(ctx: ^MPV_Handle, name: cstring, data: cstring) -> c.int ---
	mpv_command :: proc(ctx: ^MPV_Handle, args: [^]cstring) -> c.int ---
	mpv_get_property :: proc(ctx: ^MPV_Handle, name: cstring, format: MPV_Format, data: rawptr) -> c.int ---
	mpv_observe_property :: proc(ctx: ^MPV_Handle, reply_userdata: u64, name: cstring, format: MPV_Format) -> c.int ---
	mpv_get_property_string :: proc(ctx: ^MPV_Handle, name: cstring) -> cstring ---
	mpv_free :: proc(data: rawptr) ---
	mpv_wait_event :: proc(ctx: ^MPV_Handle, timeout: f64) -> ^MPV_Event ---
	mpv_error_string :: proc(err: c.int) -> cstring ---
	mpv_request_log_messages :: proc(ctx: ^MPV_Handle, min_level: cstring) -> c.int ---
	mpv_stream_cb_add_ro :: proc(ctx: ^MPV_Handle, protocol: cstring, user_data: rawptr, open_fn: MPV_Stream_CB_Open_Ro_Fn) -> c.int ---
	mpv_set_wakeup_callback :: proc(ctx: ^MPV_Handle, cb: proc "c" (d: rawptr), d: rawptr) ---
	mpv_render_context_create :: proc(res: ^^MPV_Render_Context, mpv: ^MPV_Handle, params: [^]MPV_Render_Param) -> c.int ---
	mpv_render_context_free :: proc(ctx: ^MPV_Render_Context) ---
	mpv_render_context_set_update_callback :: proc(ctx: ^MPV_Render_Context, cb: proc "c" (cb_ctx: rawptr), cb_ctx: rawptr) ---
	mpv_render_context_update :: proc(ctx: ^MPV_Render_Context) -> u64 ---
	mpv_render_context_render :: proc(ctx: ^MPV_Render_Context, params: [^]MPV_Render_Param) -> c.int ---
	mpv_render_context_report_swap :: proc(ctx: ^MPV_Render_Context) ---
}

@(private)
run_chvt :: proc(vt: string) {
	if p, err := os.process_start({command = {"sudo", "-n", "/usr/bin/chvt", vt}}); err == nil {
		_, _ = os.process_wait(p)
	}
}

@(private)
mpv_cmd :: proc(mpv: ^MPV_Handle, args: ..cstring) {
	buf: [14]cstring
	n := min(len(args), len(buf) - 1)
	for i in 0 ..< n {buf[i] = args[i]}
	buf[n] = nil
	_ = mpv_command(mpv, raw_data(buf[:]))
}

@(private)
mpv_stop :: proc(mpv: ^MPV_Handle) {
	sync.atomic_store(&mpv_stopping, true)
	_ = mpv_request_log_messages(mpv, "no")
	mpv_cmd(mpv, "stop")
}

@(private)
mpv_prop_str :: proc(mpv: ^MPV_Handle, name: cstring) -> string {
	s := mpv_get_property_string(mpv, name)
	if s == nil {return ""}
	defer mpv_free(rawptr(s))
	return strings.clone(string(s))
}

KMS_MODESET_HOLD_MS :: u64(4500)

@(private)
display_native_size :: proc() -> (w, h: i32, density: f32, refresh_hz: f32) {
	if mode := sdl.GetDesktopDisplayMode(sdl.GetPrimaryDisplay());
	   mode != nil && mode.w > 0 && mode.h > 0 {
		d := mode.pixel_density > 0 ? mode.pixel_density : 1
		hz := mode.refresh_rate > 0 ? mode.refresh_rate : 60
		return i32(math.round(f32(mode.w) * d)), i32(math.round(f32(mode.h) * d)), d, hz
	}
	return 1920, 1080, 1, 60
}

@(private)
pick_drm_rate :: proc(fps: f64) -> (label: string, hz: f64) {
	if fps <= 0 {return "60", 60}
	if fps < 23.99 {return "23.98", 23.976}
	if fps < 24.5 {return "24", 24}
	if fps < 27.5 {return "25", 25}
	if fps < 40.0 {return "60", 60}
	if fps < 55.0 {return "50", 50}
	return "60", 60
}

@(private)
probe_stream :: proc(sources: ^MPV_Stream_Sources) -> (fps: f64, is_pq: bool) {
	mpv := mpv_create()
	if mpv == nil {return 0, false}
	defer mpv_terminate_destroy(mpv)
	_ = mpv_set_option_string(mpv, "config", "no")
	_ = mpv_set_option_string(mpv, "terminal", "no")
	_ = mpv_set_option_string(mpv, "vo", "null")
	_ = mpv_set_option_string(mpv, "ao", "null")
	_ = mpv_set_option_string(mpv, "pause", "yes")
	if mpv_initialize(mpv) < 0 {return 0, false}
	if mpv_stream_cb_add_ro(mpv, "leantube", sources, mpv_stream_open) < 0 {return 0, false}
	mpv_cmd(mpv, "loadfile", "leantube://video")
	loaded := false
	for _ in 0 ..< 80 {
		ev := mpv_wait_event(mpv, 0.05)
		if ev == nil {
			if loaded {break}
			continue
		}
		#partial switch ev.event_id {
		case .FILE_LOADED:
			loaded = true
			_ = mpv_get_property(mpv, "container-fps", .DOUBLE, &fps)
			gamma := mpv_prop_str(mpv, "video-params/gamma")
			if gamma == "pq" {is_pq = true}
			delete(gamma)
		case .VIDEO_RECONFIG:
			if fps <= 0 {_ = mpv_get_property(mpv, "container-fps", .DOUBLE, &fps)}
			gamma := mpv_prop_str(mpv, "video-params/gamma")
			if gamma == "pq" {is_pq = true}
			delete(gamma)
			return fps, is_pq
		case .END_FILE, .SHUTDOWN:
			return fps, is_pq
		}
	}
	return fps, is_pq
}

@(private)
push_overlay_fade :: proc(
	mpv: ^MPV_Handle,
	ov: ^Overlay_State,
	buf: ^[dynamic]u8,
	id: cstring,
	y, h: i32,
	flip: bool,
	osd_w, osd_h: i64,
) {
	if h < 2 {
		mpv_cmd(mpv, "overlay-remove", id)
		return
	}
	// 64 samples of cubic smoothstep stretched via GPU linear filtering (256 bytes).
	// Keeps mpv's OSD atlas height <= 512px instead of jumping to 1024px.
	FADE_SAMPLES :: 64
	if len(buf) != FADE_SAMPLES * 4 {
		resize(buf, FADE_SAMPLES * 4)
		for row in 0 ..< FADE_SAMPLES {
			src_y := flip ? FADE_SAMPLES - 1 - row : row
			t := f32(src_y) / f32(FADE_SAMPLES - 1)
			alpha := u8(clamp(t * t * (3 - 2 * t) * f32(PLAYER_FADE_ALPHA), 0, 255))
			base := row * 4
			buf[base + 0] = 0
			buf[base + 1] = 0
			buf[base + 2] = 0
			buf[base + 3] = alpha
		}
	}
	sh := i64(ov.surface.h)
	dy := i64(y) * osd_h / sh
	dh := max(i64(1), i64(h) * osd_h / sh)
	mpv_cmd(
		mpv,
		"overlay-add",
		id,
		"0",
		fmt.ctprintf("%d", dy),
		fmt.ctprintf("&0x%x", uintptr(raw_data(buf^))),
		"0",
		"bgra",
		"1",
		"64",
		"4",
		fmt.ctprintf("%d", osd_w),
		fmt.ctprintf("%d", dh),
	)
}

@(private)
push_overlay_rect :: proc(
	mpv: ^MPV_Handle,
	ov: ^Overlay_State,
	id: cstring,
	x, y, w, h: i32,
	osd_w, osd_h: i64,
) {
	rx := clamp(x, 0, ov.surface.w)
	ry := clamp(y, 0, ov.surface.h)
	rw := clamp(w, 0, ov.surface.w - rx)
	rh := clamp(h, 0, ov.surface.h - ry)
	if rw <= 0 || rh <= 0 {
		mpv_cmd(mpv, "overlay-remove", id)
		return
	}
	sw, sh := i64(ov.surface.w), i64(ov.surface.h)
	dx := i64(rx) * osd_w / sw
	dy := i64(ry) * osd_h / sh
	dw := max(i64(1), i64(rw) * osd_w / sw)
	dh := max(i64(1), i64(rh) * osd_h / sh)
	off := int(ry) * int(ov.surface.pitch) + int(rx) * 4
	ptr := rawptr(uintptr(ov.surface.pixels) + uintptr(off))
	// mpv blends BGRA overlays as premultiplied alpha (GL_ONE, GL_ONE_MINUS_SRC_ALPHA),
	// while SDL's software renderer outputs straight alpha.
	_ = sdl.PremultiplyAlpha(
		rw,
		rh,
		.BGRA32,
		ptr,
		ov.surface.pitch,
		.BGRA32,
		ptr,
		ov.surface.pitch,
		false,
	)
	mpv_cmd(
		mpv,
		"overlay-add",
		id,
		fmt.ctprintf("%d", dx),
		fmt.ctprintf("%d", dy),
		fmt.ctprintf("&0x%x", uintptr(ov.surface.pixels)),
		fmt.ctprintf("%d", off),
		"bgra",
		fmt.ctprintf("%d", rw),
		fmt.ctprintf("%d", rh),
		fmt.ctprintf("%d", ov.surface.pitch),
		fmt.ctprintf("%d", dw),
		fmt.ctprintf("%d", dh),
	)
}

@(private)
push_leantube_osd :: proc(
	mpv: ^MPV_Handle,
	ov: ^Overlay_State,
	visible: bool,
	static_dirty: bool,
) {
	osd_w, osd_h: i64
	_ = mpv_get_property(mpv, "osd-width", .INT64, &osd_w)
	_ = mpv_get_property(mpv, "osd-height", .INT64, &osd_h)
	if osd_w <= 0 || osd_h <= 0 {osd_w, osd_h = i64(ov.surface.w), i64(ov.surface.h)}

	sync_subtitle_overlay :: proc(mpv: ^MPV_Handle, ov: ^Overlay_State, osd_w, osd_h: i64) {
		if subtitle_bounds.w > 0 && subtitle_bounds.h > 0 {
			if !ov.sub_pushed ||
			   ov.sub_key != render_assets.sub_key ||
			   ov.sub_rect != subtitle_bounds {
				push_overlay_rect(
					mpv,
					ov,
					"7",
					subtitle_bounds.x,
					subtitle_bounds.y,
					subtitle_bounds.w,
					subtitle_bounds.h,
					osd_w,
					osd_h,
				)
				ov.sub_pushed = true
				ov.sub_key = render_assets.sub_key
				ov.sub_rect = subtitle_bounds
			}
		} else if ov.sub_pushed {
			mpv_cmd(mpv, "overlay-remove", "7")
			ov.sub_pushed = false
			ov.sub_key = 0
			ov.sub_rect = {}
		}
	}

	if !visible {
		if ov.static_pushed || ov.toast_pushed || ov.menu_pushed || ov.tooltip_pushed {
			for id in ([?]cstring{"8", "6", "5", "4", "3", "2", "1"}) {
				mpv_cmd(mpv, "overlay-remove", id)
			}
			ov.static_pushed = false
			ov.toast_pushed = false
			ov.menu_pushed = false
			ov.tooltip_pushed = false
		}
		subtitle_bounds = {}
		if player_subtitle_index >= 0 {
			saved_dismissed := player_controls_dismissed
			player_controls_dismissed = true
			if !render(ov.renderer) {subtitle_bounds = {}}
			player_controls_dismissed = saved_dismissed
		}
		sync_subtitle_overlay(mpv, ov, osd_w, osd_h)
		return
	}
	// Prevent player_controls_visible() from expiring mid-render and flashing blank.
	saved_until := controls_until
	saved_dismissed := player_controls_dismissed
	player_controls_dismissed = false
	if min_until := sdl.GetTicks() + 1000; controls_until < min_until {
		controls_until = min_until
	}
	fast_bottom :=
		ov.static_pushed &&
		!static_dirty &&
		!player_menu_open() &&
		!ov.menu_pushed &&
		!ov.toast_pushed &&
		notice == "" &&
		player_subtitle_index < 0 &&
		!ov.sub_pushed
	ok: bool
	if fast_bottom {
		// Only clear and rasterize the bottom controls + tooltip band (~10% of a 4K surface)
		// so seek and hover animations stay within a 16ms CPU budget on ARM.
		band_h := clamp(i32(math.ceil(scaled(320))), 0, ov.surface.h)
		band_y := ov.surface.h - band_h
		band_rect := sdl.Rect{0, band_y, ov.surface.w, band_h}
		if sdl.MUSTLOCK(ov.surface) {_ = sdl.LockSurface(ov.surface)}
		row_off := int(band_y) * int(ov.surface.pitch)
		mem.zero(
			rawptr(uintptr(ov.surface.pixels) + uintptr(row_off)),
			int(band_h) * int(ov.surface.pitch),
		)
		if sdl.MUSTLOCK(ov.surface) {sdl.UnlockSurface(ov.surface)}
		_ = sdl.SetRenderClipRect(ov.renderer, &band_rect)
		ok = render(ov.renderer, clear_background = false)
		_ = sdl.SetRenderClipRect(ov.renderer, nil)
	} else {
		ok = render(ov.renderer)
	}
	controls_until = saved_until
	player_controls_dismissed = saved_dismissed
	if !ok {return}

	hdr := clay.GetElementData(clay.ID("player-header"))
	ctrl := clay.GetElementData(clay.ID("controls"))
	toast := clay.GetElementData(clay.ID("toast"))
	qmenu := clay.GetElementData(clay.ID("player-menu"))
	tip := clay.GetElementData(clay.ID("timeline-tooltip"))

	// Upload GPU-stretched 1px fades + static header only when opened or changed.
	if !ov.static_pushed || static_dirty {
		if hdr.found && hdr.boundingBox.height > 0 {
			top_fade_h := clamp(
				i32(math.ceil(hdr.boundingBox.y + hdr.boundingBox.height + scaled(32))),
				0,
				ov.surface.h,
			)
			push_overlay_fade(mpv, ov, &ov.fade_top, "1", 0, top_fade_h, true, osd_w, osd_h)
			// Trim empty Clay padding(48,48,32,32) to keep atlas height <= 512px at 4K.
			hpx := i32(math.floor(scaled(44)))
			hpy := i32(math.floor(scaled(28)))
			push_overlay_rect(
				mpv,
				ov,
				"3",
				i32(math.floor(hdr.boundingBox.x)) + hpx,
				i32(math.floor(hdr.boundingBox.y)) + hpy,
				i32(math.ceil(hdr.boundingBox.width)) - 2 * hpx,
				i32(math.ceil(hdr.boundingBox.height)) - 2 * hpy,
				osd_w,
				osd_h,
			)
		} else {
			mpv_cmd(mpv, "overlay-remove", "1")
			mpv_cmd(mpv, "overlay-remove", "3")
		}
		if ctrl.found && ctrl.boundingBox.height > 0 {
			bot_y := clamp(i32(math.floor(ctrl.boundingBox.y - scaled(80))), 0, ov.surface.h)
			push_overlay_fade(
				mpv,
				ov,
				&ov.fade_bot,
				"2",
				bot_y,
				ov.surface.h - bot_y,
				false,
				osd_w,
				osd_h,
			)
		} else {
			mpv_cmd(mpv, "overlay-remove", "2")
		}
		ov.static_pushed = true
	}

	// Only the compact controls bar updates on 1s ticks (~1.6 MB at native 4K).
	// Trim empty Clay padding(48,48,24,32) so header + controls stay <= 512px tall.
	if ctrl.found && ctrl.boundingBox.height > 0 {
		cpx := i32(math.floor(scaled(44)))
		cpt := i32(math.floor(scaled(20)))
		cpb := i32(math.floor(scaled(28)))
		push_overlay_rect(
			mpv,
			ov,
			"4",
			i32(math.floor(ctrl.boundingBox.x)) + cpx,
			i32(math.floor(ctrl.boundingBox.y)) + cpt,
			i32(math.ceil(ctrl.boundingBox.width)) - 2 * cpx,
			i32(math.ceil(ctrl.boundingBox.height)) - cpt - cpb,
			osd_w,
			osd_h,
		)
	} else {
		mpv_cmd(mpv, "overlay-remove", "4")
	}

	push_padded_overlay :: proc(
		mpv: ^MPV_Handle,
		ov: ^Overlay_State,
		id: cstring,
		elem: clay.ElementData,
		pushed: ^bool,
		pad_dp: f32,
		max_bottom: i32,
		osd_w, osd_h: i64,
	) {
		if elem.found && elem.boundingBox.height > 0 {
			pad := i32(math.ceil(scaled(pad_dp)))
			rx := i32(math.floor(elem.boundingBox.x)) - pad
			ry := i32(math.floor(elem.boundingBox.y)) - pad
			rw := i32(math.ceil(elem.boundingBox.width)) + 2 * pad
			rh := i32(math.ceil(elem.boundingBox.height)) + 2 * pad
			if max_bottom > 0 && ry + rh > max_bottom {
				rh = max(0, max_bottom - ry)
			}
			push_overlay_rect(mpv, ov, id, rx, ry, rw, rh, osd_w, osd_h)
			pushed^ = true
		} else if pushed^ {
			mpv_cmd(mpv, "overlay-remove", id)
			pushed^ = false
		}
	}

	ctrl_top :=
		ctrl.found && ctrl.boundingBox.height > 0 ? i32(math.floor(ctrl.boundingBox.y)) + i32(math.floor(scaled(20))) : 0
	push_padded_overlay(mpv, ov, "5", toast, &ov.toast_pushed, 24, 0, osd_w, osd_h)
	push_padded_overlay(mpv, ov, "6", qmenu, &ov.menu_pushed, 24, ctrl_top, osd_w, osd_h)
	push_padded_overlay(mpv, ov, "8", tip, &ov.tooltip_pushed, 12, ctrl_top, osd_w, osd_h)

	sync_subtitle_overlay(mpv, ov, osd_w, osd_h)
}

play_mpv_stream :: proc(
	ui_renderer: ^sdl.Renderer,
	stream: yt.Stream,
	start_ms: f64,
	start_paused: bool = false,
	start_rate: f64 = 1,
) -> (
	final_ms: f64,
	finished: bool,
	err_msg: string,
	stream_rejected: bool,
) {
	final_ms = start_ms
	kms := os.exists(AMLOGIC_VPU_CARD)

	// Sources must outlive mpv_terminate_destroy so close_fn finishes first.
	sources := MPV_Stream_Sources {
		video_url = stream.url,
		audio_url = stream.audio_url,
		ua        = yt.stream_user_agent(stream.client),
	}

	disp_w, disp_h, disp_scale, disp_hz := display_native_size()
	drm_mode: cstring = "preferred"
	drm_mode_owned := false
	is_pq := false
	mode_switched := false
	if kms {
		fps := f64(stream.fps)
		is_pq = stream.is_pq
		// YouTube rounds 23.976 and 24.000 to integer 24; 25fps is unambiguous.
		if stream.fps <= 24 {
			probed_fps, probed_pq := probe_stream(&sources)
			if probed_fps > 0 {fps = probed_fps}
			if probed_pq {is_pq = true}
		}
		rate_label, target_hz := pick_drm_rate(fps)
		mode_switched = is_pq || math.abs(target_hz - f64(disp_hz)) > 0.5
		drm_mode = fmt.caprintf("%dx%d@%s", disp_w, disp_h, rate_label)
		drm_mode_owned = true
		log.infof(
			"player: start %dx%d@%d client=%s drm=%s switch=%v pq=%v audio=%v",
			stream.width,
			stream.height,
			stream.fps,
			stream.client,
			drm_mode,
			mode_switched,
			is_pq,
			stream.audio_url != "",
		)
		run_chvt("7")
		time.sleep(60 * time.Millisecond)
	}
	defer if drm_mode_owned {delete(drm_mode)}
	defer if kms {
		_ = posix.unsetenv("MPV_DRM_HDR10")
		run_chvt("1")
	}

	mpv := mpv_create()
	if mpv == nil {return final_ms, false, "Cannot create player", false}
	sync.atomic_store(&mpv_stopping, false)
	active_mpv = mpv
	defer {
		sync.atomic_store(&mpv_stopping, true)
		active_mpv = nil
		mpv_terminate_destroy(mpv)
		sync.atomic_store(&mpv_stopping, false)
	}

	_ = mpv_set_option_string(mpv, "config", "no")
	_ = mpv_set_option_string(mpv, "terminal", "no")
	_ = mpv_set_option_string(mpv, "osd-level", "0")
	_ = mpv_set_option_string(mpv, "cache", "yes")
	_ = mpv_set_option_string(mpv, "cache-pause-initial", "yes")
	_ = mpv_set_option_string(mpv, "demuxer-max-bytes", "150MiB")
	_ = mpv_set_option_string(mpv, "demuxer-readahead-secs", "30")

	if stream.audio_url != "" {
		// audio-files is a colon-separated path list, so escape the scheme colon.
		if err := mpv_set_option_string(mpv, "audio-files", "leantube\\://audio"); err < 0 {
			return final_ms, false, "Cannot attach the separate audio stream", false
		}
	}

	if kms {
		if is_pq {
			_ = posix.setenv("MPV_DRM_HDR10", "1", true)
			_ = mpv_set_option_string(mpv, "target-trc", "pq")
			_ = mpv_set_option_string(mpv, "target-prim", "bt.2020")
			_ = mpv_set_option_string(mpv, "target-peak", "1000")
		}
		_ = mpv_set_option_string(mpv, "vo", "gpu")
		_ = mpv_set_option_string(mpv, "gpu-context", "drm")
		_ = mpv_set_option_string(mpv, "hwdec", "v4l2request")
		_ = mpv_set_option_string(mpv, "hwdec-extra-frames", "10")
		_ = mpv_set_option_string(mpv, "vd-queue-enable", "yes")
		_ = mpv_set_option_string(mpv, "vd-queue-max-samples", "4")
		_ = mpv_set_option_string(mpv, "gpu-hwdec-interop", "drmprime-overlay")
		_ = mpv_set_option_string(mpv, "drm-device", AMLOGIC_VPU_CARD)
		_ = mpv_set_option_string(mpv, "drm-mode", drm_mode)
		_ = mpv_set_option_string(mpv, "force-window", "immediate")
		if mode_switched {
			_ = mpv_set_option_string(mpv, "pause", "yes")
		}
		_ = mpv_set_option_string(mpv, "ao", "alsa")
		_ = mpv_set_option_string(mpv, "audio-device", AMLOGIC_HDMI_AUDIO)
		_ = mpv_set_option_string(mpv, "audio-channels", "auto")
		_ = mpv_set_option_string(mpv, "audio-stream-silence", "yes")
	} else {
		_ = mpv_set_option_string(mpv, "vo", "libmpv")
		_ = mpv_set_option_string(mpv, "hwdec", "auto-safe")
		_ = mpv_set_option_string(mpv, "video-timing-offset", "0")
		_ = mpv_set_option_string(mpv, "volume", fmt.ctprintf("%d", player_volume))
		if player_muted {_ = mpv_set_option_string(mpv, "mute", "yes")}
	}

	start_pos_ms := start_ms
	if skip := sb.skip_target(sponsor_segments[:], start_pos_ms, stream.duration_ms);
	   skip > start_pos_ms {
		sb.mark_skipped(sponsor_segments[:], start_pos_ms, skip)
		start_pos_ms = skip
	}
	if start_pos_ms > 0 {
		start_cstr := fmt.ctprintf("%.3f", start_pos_ms / 1000.0)
		_ = mpv_set_option_string(mpv, "start", start_cstr)
	}
	if start_paused {
		_ = mpv_set_option_string(mpv, "pause", "yes")
	}
	if start_rate > 0 && start_rate != 1 {
		_ = mpv_set_option_string(mpv, "speed", fmt.ctprintf("%.2f", start_rate))
	}

	if err := mpv_initialize(mpv); err < 0 {
		return final_ms, false, string(mpv_error_string(err)), false
	}
	sync_hold_until := (kms && mode_switched) ? sdl.GetTicks() + KMS_MODESET_HOLD_MS : 0
	if err := mpv_stream_cb_add_ro(mpv, "leantube", &sources, mpv_stream_open); err < 0 {
		return final_ms, false, string(mpv_error_string(err)), false
	}
	_ = mpv_request_log_messages(mpv, "warn")
	_ = mpv_observe_property(mpv, 1, "time-pos", .DOUBLE)
	_ = mpv_observe_property(mpv, 2, "duration", .DOUBLE)
	_ = mpv_observe_property(mpv, 3, "pause", .FLAG)
	_ = mpv_observe_property(mpv, 4, "demuxer-cache-time", .DOUBLE)
	_ = mpv_observe_property(mpv, 5, "paused-for-cache", .FLAG)

	browsing = false
	loaded = false
	paused = start_paused || (kms && mode_switched)
	rate = start_rate > 0 ? start_rate : 1
	stream_width = stream.width
	stream_height = stream.height
	duration_ms = stream.duration_ms
	timeline = {
		position_ms    = start_pos_ms,
		seek_target_ms = -1,
	}

	if !kms && ui_renderer != nil {
		emb_ms, emb_fin, emb_err := play_mpv_embedded(ui_renderer, mpv, start_pos_ms)
		return emb_ms, emb_fin, emb_err, sync.atomic_load(&sources.forbidden)
	}

	// KMS playback (Odroid): DRM plane + software OSD + evdev remote.
	ov: Overlay_State
	ov_ok := false
	defer if ov_ok {overlay_end(&ov)}

	mpv_cmd(mpv, "loadfile", "leantube://video")

	evdev := evdev_open()
	defer evdev_close(&evdev)

	state := MPV_Loop_State {
		final_ms        = start_pos_ms,
		sync_hold_until = sync_hold_until,
		kms             = true,
	}
	osd_visible := false
	osd_static_dirty := false
	last_channel_focus := false
	last_osd_sec: i64 = -1
	last_osd_push_ms: u64
	next_avatar_sync_at: u64
	hide_player_controls()

	for {
		defer free_all(context.temp_allocator)
		now := sdl.GetTicks()
		keys: [16]Evdev_Key
		count := evdev_poll(&evdev, keys[:])
		for i in 0 ..< count {
			k := keys[i]
			code: sdl.Keycode
			switch k.code {
			case KEY_STOP, KEY_STOPCD, KEY_Q:
				if !k.repeat {mpv_stop(mpv)}
				continue
			case KEY_O, KEY_I, KEY_INFO:
				if !k.repeat {
					if player_controls_visible(
						
					) {hide_player_controls()} else {show_player_controls()}
					osd_visible = player_controls_visible()
					state.osd_dirty = true
				}
				continue
			case KEY_ESC, KEY_BACKSPACE, KEY_BACK, KEY_EXIT, BTN_RIGHT:
				if !k.repeat {code = sdl.K_AC_BACK}
			case KEY_ENTER, KEY_KPENTER, KEY_OK:
				if !k.repeat {code = sdl.K_RETURN}
			case KEY_SPACE:
				if !k.repeat {code = sdl.K_SPACE}
			case KEY_PLAYPAUSE:
				if !k.repeat {code = sdl.K_MEDIA_PLAY_PAUSE}
			case KEY_PLAY:
				if !k.repeat {code = sdl.K_MEDIA_PLAY}
			case KEY_PAUSE:
				if !k.repeat {code = sdl.K_MEDIA_PAUSE}
			case KEY_LEFT:
				code = sdl.K_LEFT
			case KEY_RIGHT:
				code = sdl.K_RIGHT
			case KEY_REWIND:
				code = sdl.K_MEDIA_REWIND
			case KEY_FASTFORWARD:
				code = sdl.K_MEDIA_FAST_FORWARD
			case KEY_UP:
				code = sdl.K_UP
			case KEY_DOWN:
				code = sdl.K_DOWN
			case KEY_MENU, KEY_M:
				if !k.repeat {code = sdl.K_MENU}
			}
			if code == 0 {continue}
			if state.sync_hold_until != 0 &&
			   (code == sdl.K_RETURN ||
					   code == sdl.K_SPACE ||
					   code == sdl.K_MEDIA_PLAY_PAUSE ||
					   code == sdl.K_MEDIA_PLAY ||
					   code == sdl.K_MEDIA_PAUSE) {
				state.sync_hold_until = 0
			}
			player_key(code)
			osd_visible = player_controls_visible()
			state.osd_dirty = true
		}
		if return_to_grid || browsing {
			if !sync.atomic_load(&mpv_stopping) {mpv_stop(mpv)}
		} else {
			poll_network(ui_renderer)
		}
		wait_s := 0.02
		if state.osd_dirty {
			wait_s = 0.0
		} else if timeline_animating() {
			since_push := sdl.GetTicks() - last_osd_push_ms
			wait_s = since_push >= 16 ? 0.0 : f64(16 - since_push) / 1000.0
		}
		for ev := mpv_wait_event(mpv, wait_s);
		    ev != nil && ev.event_id != .NONE;
		    ev = mpv_wait_event(mpv, 0) {
			mpv_handle_event(mpv, ev, &state, osd_visible)
			if state.done {return state.final_ms, state.finished, state.err_msg, sync.atomic_load(&sources.forbidden)}
			if !ov_ok && loaded {
				ov, ov_ok = overlay_begin(disp_w, disp_h, disp_scale)
				if ov_ok && player_subtitle_index >= 0 {state.osd_dirty = true}
			}
			if state.show_osd {
				osd_visible = true
				state.show_osd = false
			}
		}

		apply_pending_quality(ui_renderer)
		now = sdl.GetTicks()
		if state.sync_hold_until != 0 && loaded && now >= state.sync_hold_until {
			state.sync_hold_until = 0
			_ = mpv_set_property_string(mpv, "pause", "no")
		}
		if return_to_grid || browsing {
			if !sync.atomic_load(&mpv_stopping) {mpv_stop(mpv)}
			continue
		}
		apply_pending_seek(now)
		if timeline.seek_target_ms >= 0 && timeline.buffer_end_ms == 0 {state.cache_end_ms = 0}
		if dirty {state.osd_dirty = true; dirty = false}
		if ov_ok {
			if player_channel_avatar == nil && now >= next_avatar_sync_at {
				next_avatar_sync_at = now + 500
				if overlay_sync_avatar(&ov) && osd_visible {
					state.osd_dirty = true
					osd_static_dirty = true
				}
			}
			channel_focused := player_focus == .Channel
			if channel_focused != last_channel_focus {
				last_channel_focus = channel_focused
				osd_static_dirty = true
				state.osd_dirty = true
			}
			had_toast := toast_until != 0
			expire_toast(now)
			if had_toast && toast_until == 0 {state.osd_dirty = true}
			expire_player_controls()
			next_visible := player_controls_visible()
			if next_visible != osd_visible {
				osd_visible = next_visible
				state.osd_dirty = true
			}
			if osd_visible && timeline_animating() {
				state.osd_dirty = true
			}
			cur_sec := i64(state.final_ms / 1000.0)
			if osd_visible && cur_sec != last_osd_sec {
				last_osd_sec = cur_sec
				state.osd_dirty = true
			}
			if state.osd_dirty {
				state.osd_dirty = false
				sdirty := osd_static_dirty
				osd_static_dirty = false
				push_leantube_osd(mpv, &ov, osd_visible, sdirty)
				last_osd_push_ms = sdl.GetTicks()
			}
		}
	}
}
