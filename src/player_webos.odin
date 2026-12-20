#+build linux:default arm32
package main

import "./model"
import reader "./playback"
import sb "./sponsorblock"
import yt "./youtube"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import sdl "vendor:sdl3"

POINTER_CARD_HOLD :: true

native_video_codec :: proc(codec: string) -> cstring {
	switch codec {
	case "h264":
		return "H264"
	case "hevc":
		return "H265"
	case "vp9":
		return "VP9"
	case "av1":
		return "AV1"
	}
	return nil
}

// Formats decoded and frame-checked through Starfish on a webOS 3.5 UJ630V,
// whose firmware has no capability query. HEVC is untested; AV1 shows black.
@(rodata)
FALLBACK_LIMITS := [4]yt.Video_Limit {
	{"h264", 1920, 1080, 60},
	{"hevc", 0, 0, 0},
	{"vp9", 3840, 2160, 60},
	{"av1", 0, 0, 0},
}

init_player :: proc() {
	has_acb := os.exists("/usr/lib/libAcbAPI.so.1")
	for codec, i in ([]string{"h264", "hevc", "vp9", "av1"}) {
		width, height, fps: c.int
		playback_limits[i] = FALLBACK_LIMITS[i]
		if sf_video_limits(native_video_codec(codec), &width, &height, &fps) {
			playback_limits[i] = {codec, int(width), int(height), int(fps)}
		} else if codec == "vp9" && !has_acb {
			// webOS 1.x/2.x lacks both libAcbAPI and VP9 hardware decoding.
			playback_limits[i] = {codec, 0, 0, 0}
		}
		fmt.printf(
			"native codec=%s width=%d height=%d fps=%d\n",
			codec,
			playback_limits[i].width,
			playback_limits[i].height,
			playback_limits[i].fps,
		)
	}
}

player_reader: ^reader.Session
player_api: ^Starfish
player_status: ^Decoder_Status
player_bound, player_buffering, player_eos: bool
player_clock, player_applied_rate: f64
player_pending_seek: f64 = -1
player_last_play, player_progress_at: u64
when PLAYBACK_BENCH {player_report_at: u64}
Player_Transition :: struct {
	started_ms, loaded_ms, presentation_ms: u64,
	queue_kept:                             bool,
}
player_transition: Player_Transition

// A signed media URL can stop working mid-stream, for example after an address
// change or a CDN rejection. Re-resolve at the current position before giving up.
PLAYER_RECOVERIES :: 2
player_recoveries: int
player_recovery_at: u64

player_history: Watch_Progress

report_player_history :: proc(finished: bool = false) {
	report_watch_progress(&player_history, finished)
}

player_failed :: proc(stage: string = "native") {
	fmt.eprintf(
		"player failure stage=%s position_s=%.3f reader=%d native=%d\n",
		stage,
		player_clock,
		player_reader == nil ? 0 : sync.atomic_load(&player_reader.state.failure),
		player_status == nil ? 0 : sync.atomic_load(&player_status.error),
	)
	show_notice("Video playback failed")
	return_to_grid = true
	dirty = true
}

recover_playback :: proc(stage: string) -> bool {
	now := sdl.GetTicks()
	position_ms := timeline.seek_target_ms >= 0 ? timeline.seek_target_ms : player_clock * 1000
	if (position_ms < 5000 && player_recoveries >= 1) ||
	   player_recoveries >= PLAYER_RECOVERIES ||
	   (player_recovery_at > 0 && now - player_recovery_at < 30_000) {return false}
	paused_now := paused
	player_recovery_at = now
	player_recoveries += 1
	fmt.eprintf("player recovery stage=%s position_s=%.3f\n", stage, position_ms / 1000)
	stop_playback(true)
	resolve_selected(position_ms, paused_now)
	return true
}

player_next_read_skip :: proc(position_ms: f64) -> (from, to: f64) {
	from, to = sb.next_skip(sponsor_segments[:], position_ms, duration_ms)
	if from >= 0 && from <= position_ms {
		// Already inside a sponsor segment: look for the next upcoming skip
		// instead of clamping read_end to position_ms or preparing behind player_clock.
		from, to = sb.next_skip(sponsor_segments[:], to, duration_ms)
	}
	if from >= 0 && !sf_has_load_with_data() {
		// Early Starfish needs packets past the on-screen skip point
		// before it reports reaching it. Keep a short tail for the old decoder.
		from += 3000
		if from >= to {return -1, -1}
	}
	return
}

player_read_end :: proc(position_ms: f64) -> f64 {
	from, _ := player_next_read_skip(position_ms)
	return from >= 0 ? max(from, position_ms) / 1000 : 0
}

load_video :: proc(
	stream: yt.Stream,
	_: ^sdl.Renderer,
	position_ms: f64 = 0,
	start_paused: bool = false,
) {
	assert(player_reader == nil && player_api == nil)
	duration_ms =
		stream.duration_ms > 0 ? stream.duration_ms : catalog.videos[selected].duration_ms
	start := max(position_ms, sb.skip_target(sponsor_segments[:], position_ms, duration_ms))
	if start > position_ms {sb.mark_skipped(sponsor_segments[:], position_ms, start)}
	if duration_ms > 0 && start >= duration_ms {return_to_grid = true; return}
	ua := yt.stream_user_agent(stream.client)
	player_reader = reader.open(
		stream.url,
		stream.audio_url,
		{
			mode = "curl-auto",
			user_agent = ua,
			decoder_preroll = true,
			start = start / 1000,
			end = player_read_end(start),
		},
	)
	if player_reader == nil {player_failed(); return}
	player_transition = {
		started_ms = sdl.GetTicks(),
	}
	player_clock = start / 1000
	if signed_in {
		player_history = {
			id                = strings.clone(catalog.videos[selected].id),
			account           = account_revision,
			playback          = playback,
			start             = player_clock,
			position          = -1,
			reported_position = -1,
		}
	}
	player_pending_seek = -1
	player_applied_rate = 1
	player_bound, player_buffering, player_eos = false, false, false
	player_last_play = 0
	player_progress_at = sdl.GetTicks()
	loaded, paused, browsing = false, start_paused, false
	timeline = {
		position_ms    = start,
		seek_target_ms = -1,
	}
	rate = 1
	notice = ""
	dirty = true
}

start_video :: proc() {
	if selected < 0 || selected >= len(catalog.videos) {return}
	player_recoveries, player_recovery_at = 0, 0
	resolve_selected(model.video_resume_position(catalog.videos[selected]))
}

switch_player_quality :: proc(stream: yt.Stream, renderer: ^sdl.Renderer) {
	pos_ms := shown_position()
	was_paused := paused
	was_rate := rate
	stop_playback(from_recovery = true, keep_session = true)
	load_video(stream, renderer, pos_ms, was_paused)
	if player_rate_supported() && was_rate != 1 {
		rate = was_rate
	}
}

stop_playback :: proc(from_recovery := false, keep_session := false) {
	report_player_history()
	delete(player_history.id)
	player_history = {}
	// Stop network input before unloading the decoder. Callback storage stays
	// live until native unload completion, including on load failure.
	if player_reader != nil {reader.stop(player_reader)}
	if player_api != nil {_ = decoder_close(player_api, player_status)}
	player_api, player_status = nil, nil
	reader.close(player_reader); player_reader = nil
	player_pending_seek = -1
	seek_pending = {}
	loaded, paused, resolving = false, false, false
	if !keep_session {
		delete(sponsor_segments); sponsor_segments = nil
		if !from_recovery {clear_player_qualities()}
	}
	timeline = {
		seek_target_ms = -1,
	}
	browsing, return_to_grid, dirty, library_focus_pending = true, false, true, true
	if !from_recovery {player_recoveries, player_recovery_at = 0, 0}
}

player_pause :: proc(value: bool) -> bool {
	if player_reader == nil {return false}
	if player_api != nil && value && !sf_pause(player_api) {return false}
	now := sdl.GetTicks()
	if value {
		report_player_history()
	} else if paused && player_api != nil && legacy_plane && !player_buffering {
		// Do not rely on the old pipeline sending Paused before the next Play.
		sync.atomic_store(&player_status.playing, 0)
		if sf_play(player_api) {player_last_play = now}
	}
	paused = value
	player_progress_at = now
	return true
}

// Old BUFFERSTREAM rate changes flush the input and stall playback.
player_rate_supported :: proc() -> bool {return !legacy_plane}
player_frame_step :: proc(_: int) -> bool {return false}
player_fullscreen_supported :: proc() -> bool {return false}
player_is_fullscreen :: proc() -> bool {return false}
player_toggle_fullscreen :: proc(_: ^sdl.Window) -> bool {return false}
player_volume_supported :: proc() -> bool {return false}
player_toggle_mute :: proc() -> (bool, bool) {return false, false}
player_adjust_volume :: proc(_: int) -> (int, bool) {return 0, false}

player_rate :: proc(value: f64) -> bool {
	if !player_rate_supported() ||
	   player_api == nil ||
	   math.is_nan(value) ||
	   math.is_inf(value) ||
	   value < 0.5 ||
	   value > 2 {return false}
	body := fmt.caprintf(`{{"playRate":%.6f,"audioOutput":true}}`, value)
	defer delete(body)
	if !sf_rate(player_api, body) {return false}
	player_applied_rate = value
	fmt.printf("player requested_rate=%.2f position_s=%.3f\n", value, player_clock)
	return true
}

// Plain milliseconds work from webOS 3.x through 4.x; 3.x strtoll rejects JSON.
seek_message :: proc(target_ms: f64) -> cstring {
	return fmt.caprintf("%d", i64(target_ms))
}

player_seek :: proc(target: f64) -> bool {
	if math.is_nan(target) || math.is_inf(target) || target < 0 {return false}
	if player_reader == nil || return_to_grid {return false}
	report_player_history()
	if duration_ms > 0 &&
	   (target >= duration_ms ||
			   sb.skip_target(sponsor_segments[:], target, duration_ms) >= duration_ms) {
		return_to_grid = true; return true
	}
	// Keep only the latest target until the current native seek completes.
	if player_api != nil &&
	   (sync.atomic_load(&player_status.loaded) == 0 ||
			   sync.atomic_load(&player_status.resetting) != 0) {
		player_pending_seek = target
		return true
	}
	player_pending_seek = -1
	player_transition = {
		started_ms = sdl.GetTicks(),
	}
	if player_api != nil && legacy_plane {
		if !decoder_close(player_api, player_status) {return false}
		player_api, player_status = nil, nil
		player_bound = false
	} else if player_api != nil {
		// Keep the decoder, display window, last picture, and playback rate.
		status := player_status
		sync.atomic_store(&status.resetting, 1)
		sync.atomic_store(&status.frame_ns, -1)
		sync.atomic_store(&status.ended, 0)
		sync.atomic_store(&status.playing, 0)
		body := seek_message(target)
		retargeted := sf_pause(player_api) && sf_seek(player_api, body)
		delete(body)
		if !retargeted {
			sync.atomic_store(&status.resetting, 0)
			player_failed("seek")
			return false
		}
	}
	player_clock = target / 1000
	player_history.start, player_history.position = player_clock, -1
	generation := sync.atomic_load(&player_reader.state.generation)
	reader.seek(player_reader, player_clock, player_read_end(target))
	player_transition.queue_kept = generation == sync.atomic_load(&player_reader.state.generation)
	v, a := &player_reader.tracks[0], &player_reader.tracks[1]
	sync.mutex_lock(&v.mutex); sync.mutex_lock(&a.mutex)
	fmt.printf(
		"player seek target_s=%.3f queue_kept=%v video_s=%.3f audio_s=%.3f\n",
		player_clock,
		generation == sync.atomic_load(&player_reader.state.generation),
		reader.ahead(v, player_clock),
		reader.ahead(a, player_clock),
	)
	sync.mutex_unlock(&a.mutex); sync.mutex_unlock(&v.mutex)
	player_buffering, player_eos = player_api != nil, false
	loaded = false
	player_last_play = 0
	player_progress_at = sdl.GetTicks()
	return true
}

finish_sponsor_span :: proc() -> bool {
	if player_reader == nil {return false}
	// Only skip when the native decoder can execute a seek immediately.
	// Deferring into player_pending_seek leaves skip_end set on the reader.
	if player_api != nil &&
	   (sync.atomic_load(&player_status.loaded) == 0 ||
			   sync.atomic_load(&player_status.resetting) != 0) {
		return false
	}
	skip_start_ms := player_reader.state.skip_start * 1000
	skip_end_ms := player_reader.state.skip_end * 1000
	// Read the original millisecond boundary, without a seconds round trip,
	// and never chain-skip a later unrelated segment.
	from, _ := sb.next_skip(sponsor_segments[:], skip_start_ms, duration_ms)
	if from < 0 || from > skip_end_ms {return false}
	skip_sponsor_at(from, player_clock * 1000)
	return true
}

poll_player :: proc() {
	if player_reader == nil || return_to_grid {return}
	s := player_reader
	if sync.atomic_load(&s.state.failure) != 0 {
		if !recover_playback("reader") {player_failed("reader")}
		return
	}
	if player_pending_seek >= 0 &&
	   player_api != nil &&
	   sync.atomic_load(&player_status.loaded) != 0 &&
	   sync.atomic_load(&player_status.resetting) == 0 {
		if !seek_to(player_pending_seek) {return}
	}
	if s.state.skip_end == 0 {
		from, to := player_next_read_skip(player_clock * 1000)
		if from >= 0 && to < duration_ms {
			_ = reader.prepare_skip(s, from / 1000, to / 1000, player_read_end(to))
		}
	}
	v, a := &s.tracks[0], &s.tracks[1]
	sync.mutex_lock(&v.mutex); sync.mutex_lock(&a.mutex)
	vb, ab := reader.ahead(v, player_clock), reader.ahead(a, player_clock)
	headers_ready := reader.current_packet(v) && reader.current_packet(a)
	// Initial startup uses a shorter preroll; mid-playback stalls require a full 3s cushion.
	needed :=
		player_api != nil && player_buffering && sync.atomic_load(&player_status.frame_ns) >= 0 ? reader.REBUFFER_SECONDS : reader.STARTUP_SECONDS
	ready := headers_ready && (vb >= needed || v.eof) && (ab >= needed || a.eof)
	starved := (!reader.span_closed(v) && vb < 0.05) || (!reader.span_closed(a) && ab < 0.05)
	no_tail := v.eof && a.eof && (!reader.current_packet(v) || !reader.current_packet(a))
	missing_head := !reader.current_packet(v) || !reader.current_packet(a)
	buffer_end := min(v.end, a.end) * 1000
	sync.mutex_unlock(&a.mutex); sync.mutex_unlock(&v.mutex)
	if model.set_buffered_range(&timeline, player_clock * 1000, buffer_end, duration_ms) &&
	   player_controls_visible() {dirty = true}
	if player_api == nil &&
	   s.state.skip_end > 0 &&
	   (missing_head || player_clock >= s.state.skip_start) {
		if paused || finish_sponsor_span() {return}
	}
	if no_tail &&
	   (player_api == nil || (player_buffering && sync.atomic_load(&player_status.frame_ns) < 0)) {
		if player_clock > 0 {return_to_grid = true} else {player_failed()}
		return
	}
	if player_api == nil && headers_ready {
		player_api, player_status = decoder_open(v, a, player_clock)
		if player_api == nil {player_failed(); return}
		player_buffering = !ready
		player_last_play = 0
		stream_width, stream_height = int(v.width), int(v.height)
	}
	if player_api == nil {
		if sdl.GetTicks() - player_progress_at > 45000 {player_failed("startup")}
		return
	}
	status := player_status
	if sync.atomic_load(&status.error) != 0 {
		// webOS 3.x has no capability query, and some decoders reject 10-bit VP9.
		if !hdr_unsupported &&
		   sync.atomic_load(&status.frame_ns) < 0 &&
		   (v.color_transfer == 16 || v.color_transfer == 18) {
			hdr_unsupported = true
			fmt.eprintln("player: HDR decode failed, retrying without HDR")
			position_ms :=
				timeline.seek_target_ms >= 0 ? timeline.seek_target_ms : player_clock * 1000
			paused_now := paused
			stop_playback(true)
			resolve_selected(position_ms, paused_now)
			return
		}
		player_failed("decoder")
		return
	}
	if sync.atomic_load(&status.loaded) != 0 && !player_bound {
		if !display_started() {player_failed("display"); return}
		player_bound = true
		player_transition.loaded_ms = sdl.GetTicks() - player_transition.started_ms
	}
	frame := sync.atomic_load(&status.frame_ns)
	if !player_buffering && !paused && frame >= 0 && starved {
		if !sf_pause(player_api) {player_failed(); return}
		player_buffering = true
		loaded = false
		dirty = true
	}
	if player_buffering && ready {player_buffering = false; dirty = true}
	// Feed initial pre-roll while paused too, without an unsolicited Play.
	if !player_buffering {
		feed_limit := legacy_plane ? player_clock + 10 : player_clock + 1
		if !decoder_feed(player_api, a, feed_limit) ||
		   !decoder_feed(player_api, v, feed_limit) {player_failed("feed"); return}
	}
	if player_bound &&
	   rate != player_applied_rate &&
	   !player_rate(rate) {player_failed("rate"); return}
	now := sdl.GetTicks()
	if !paused &&
	   !player_buffering &&
	   now - player_last_play >= 250 &&
	   sync.atomic_load(&status.playing) == 0 {
		_ = sf_play(player_api)
		player_last_play = now
	}
	if paused &&
	   player_bound &&
	   !player_buffering &&
	   !loaded &&
	   sync.atomic_load(&status.resetting) == 0 {
		// Paused native pipelines can display pre-roll without timestamp
		// callbacks. Load completion must also finish the paused seek UI.
		loaded = true
		model.seek_done(&timeline)
		dirty = true
	}
	when PLAYBACK_BENCH {
		if now - player_report_at >= 1000 {
			fmt.printf(
				"player position_s=%.3f native_s=%.3f requested_rate=%.2f paused=%v buffering=%v video_s=%.3f audio_s=%.3f playing=%d\n",
				player_clock,
				f64(frame) / 1e9,
				rate,
				paused,
				player_buffering,
				vb,
				ab,
				sync.atomic_load(&status.playing),
			)
			player_report_at = now
		}
	}
	if frame >= 0 {
		if player_transition.presentation_ms == 0 {
			player_transition.presentation_ms = now - player_transition.started_ms
		}
		next := max(player_clock, f64(frame) / 1e9)
		advanced := next != player_clock
		if advanced || !loaded {
			if player_controls_visible() {dirty = true}
			if advanced {
				player_progress_at = now
				if !paused && !player_buffering {
					player_history.position = next
					if player_history.reported_position < 0 {report_player_history()}
				}
			}
			player_clock = next
			timeline.position_ms = next * 1000
			_ = sync_subtitles_dirty(timeline.position_ms)
			if timeline.seek_target_ms >= 0 {model.seek_done(&timeline)}
			loaded = !player_buffering
		}
		if advanced {
			sync.atomic_store(&s.state.position, player_clock)
			for &t in s.tracks {sync.mutex_lock(&t.mutex); sync.cond_signal(&t.changed); sync.mutex_unlock(&t.mutex)}
		}
	}
	if !paused && s.state.skip_end > 0 && player_clock >= s.state.skip_start {
		if finish_sponsor_span() {return}
	}
	sync.mutex_lock(&v.mutex); sync.mutex_lock(&a.mutex)
	drained := reader.span_drained(v) && reader.span_drained(a)
	sync.mutex_unlock(&a.mutex); sync.mutex_unlock(&v.mutex)
	if drained && !player_eos {
		if !sf_eos(player_api) {player_failed(); return}
		player_eos = true
	}
	if sync.atomic_load(&status.ended) != 0 {
		if s.state.skip_end > 0 {
			if !paused {_ = finish_sponsor_span()}
		} else {report_player_history(true); return_to_grid = true}
		return
	}
	if paused {player_progress_at = now}
	if now - player_progress_at > 45000 {player_failed("progress")}
}
