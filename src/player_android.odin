#+build linux:android
package main

import "./model"
import sb "./sponsorblock"
import yt "./youtube"
import "core:log"
import "core:strings"
import "core:sync"
import "core:sys/android"
import sdl "vendor:sdl3"

POINTER_CARD_HOLD :: true

// Flags packed into poll_state[0] by LeanTubeActivity.playerPoll().
@(private = "file")
ANDROID_FLAG_READY :: 1 << 0
@(private = "file")
ANDROID_FLAG_BUFFERING :: 1 << 1
@(private = "file")
ANDROID_FLAG_ENDED :: 1 << 2
@(private = "file")
ANDROID_FLAG_PLAYING :: 1 << 3
@(private = "file")
ANDROID_FLAG_ERROR :: 1 << 4
@(private = "file")
ANDROID_FLAG_ACTIVE :: 1 << 5

@(private = "file")
android_player_event: u32

@(export, link_name = "Java_org_hyperpuncher_leantube_LeanTubeActivity_nativeWakeUI")
jni_android_wake_ui :: proc "c" (_: ^android.JNIEnv, _: android.jclass) {
	id := sync.atomic_load(&android_player_event)
	if id == 0 {return}
	event: sdl.Event
	event.type = sdl.EventType(id)
	_ = sdl.PushEvent(&event)
}

@(private = "file")
android_activity: android.jobject
@(private = "file")
android_poll_buf: android.jlongArray
@(private = "file")
mid_query_codecs: android.jmethodID
@(private = "file")
mid_player_load: android.jmethodID
@(private = "file")
mid_player_stop: android.jmethodID
@(private = "file")
mid_player_pause: android.jmethodID
@(private = "file")
mid_player_rate: android.jmethodID
@(private = "file")
mid_player_seek: android.jmethodID
@(private = "file")
mid_player_poll: android.jmethodID

@(private = "file")
android_playback_serial: i64
@(private = "file")
android_active: bool
@(private = "file")
android_position_s: f64
@(private = "file")
android_progress_at: u64
@(private = "file")
android_recoveries: int
@(private = "file")
android_recovery_at: u64
@(private = "file")
ANDROID_PLAYER_RECOVERIES :: 2

@(private = "file")
android_history: Watch_Progress

@(private = "file")
sdl_jni_env :: proc() -> ^android.JNIEnv {
	return cast(^android.JNIEnv)sdl.GetAndroidJNIEnv()
}

init_android_player_bridge :: proc(env: ^android.JNIEnv) -> bool {
	if env == nil {return false}
	act := android.jobject(sdl.GetAndroidActivity())
	if act == nil {return false}
	defer env->DeleteLocalRef(act)

	cls := env->GetObjectClass(act)
	if cls == nil || env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return false
	}
	defer env->DeleteLocalRef(cls)

	mid_query_codecs = env->GetMethodID(cls, "playerQueryCodecLimits", "()[I")
	mid_player_load = env->GetMethodID(
		cls,
		"playerLoad",
		"(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;JZFJ)V",
	)
	mid_player_stop = env->GetMethodID(cls, "playerStop", "()V")
	mid_player_pause = env->GetMethodID(cls, "playerSetPaused", "(Z)V")
	mid_player_rate = env->GetMethodID(cls, "playerSetRate", "(F)V")
	mid_player_seek = env->GetMethodID(cls, "playerSeek", "(J)V")
	mid_player_poll = env->GetMethodID(cls, "playerPoll", "([J)V")
	if env->ExceptionCheck() != 0 ||
	   mid_query_codecs == nil ||
	   mid_player_load == nil ||
	   mid_player_stop == nil ||
	   mid_player_pause == nil ||
	   mid_player_rate == nil ||
	   mid_player_seek == nil ||
	   mid_player_poll == nil {
		env->ExceptionClear()
		return false
	}

	buf := env->NewLongArray(8)
	if buf == nil || env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return false
	}
	defer env->DeleteLocalRef(buf)

	android_activity = env->NewGlobalRef(act)
	android_poll_buf = android.jlongArray(env->NewGlobalRef(buf))
	return android_activity != nil && android_poll_buf != nil
}

close_android_player_bridge :: proc(env: ^android.JNIEnv) {
	if env != nil {
		if android_poll_buf != nil {env->DeleteGlobalRef(android_poll_buf)}
		if android_activity != nil {env->DeleteGlobalRef(android_activity)}
	}
	android_poll_buf = nil
	android_activity = nil
}

@(rodata)
ANDROID_FALLBACK_LIMITS := [4]yt.Video_Limit {
	{"h264", 1920, 1080, 60},
	{"hevc", 3840, 2160, 60},
	{"vp9", 3840, 2160, 60},
	{"av1", 0, 0, 0},
}

init_player :: proc() {
	sync.atomic_store(&android_player_event, sdl.RegisterEvents(1))
	allow_opus_audio = true
	codecs := [4]string{"h264", "hevc", "vp9", "av1"}
	for codec, i in codecs {
		playback_limits[i] = ANDROID_FALLBACK_LIMITS[i]
		playback_limits[i].codec = codec
	}
	env := sdl_jni_env()
	if env != nil && android_activity != nil && mid_query_codecs != nil {
		raw := env->CallObjectMethodA(android_activity, mid_query_codecs, nil)
		if env->ExceptionCheck() == 0 && raw != nil {
			arr := android.jintArray(raw)
			if env->GetArrayLength(arr) >= 12 {
				values: [12]android.jint
				env->GetIntArrayRegion(arr, 0, 12, &values[0])
				if env->ExceptionCheck() == 0 {
					for codec, i in codecs {
						playback_limits[i] = {
							codec,
							int(values[i * 3]),
							int(values[i * 3 + 1]),
							int(values[i * 3 + 2]),
						}
					}
				} else {
					env->ExceptionClear()
				}
			}
			env->DeleteLocalRef(raw)
		} else {
			env->ExceptionClear()
		}
	}
	for limit in playback_limits {
		log.infof(
			"android codec=%s width=%d height=%d fps=%d",
			limit.codec,
			limit.width,
			limit.height,
			limit.fps,
		)
	}
}

@(private = "file")
report_android_history :: proc(finished: bool = false) {
	report_watch_progress(&android_history, finished)
}

@(private = "file")
recover_android_playback :: proc() -> bool {
	now := sdl.GetTicks()
	position_ms :=
		timeline.seek_target_ms >= 0 ? timeline.seek_target_ms : android_position_s * 1000
	if (position_ms < 5000 && android_recoveries >= 1) ||
	   android_recoveries >= ANDROID_PLAYER_RECOVERIES ||
	   (android_recovery_at > 0 && now - android_recovery_at < 30_000) {return false}
	paused_now := paused
	android_recovery_at = now
	android_recoveries += 1
	log.warnf("android player recovery position_s=%.3f", position_ms / 1000)
	stop_playback(true)
	resolve_selected(position_ms, paused_now)
	return true
}

load_video :: proc(
	stream: yt.Stream,
	_: ^sdl.Renderer,
	position_ms: f64 = 0,
	start_paused: bool = false,
) {
	env := sdl_jni_env()
	if env == nil || android_activity == nil || mid_player_load == nil {
		show_notice("Video playback unavailable")
		return_to_grid = true
		dirty = true
		return
	}

	stop_playback(true)
	android_playback_serial += 1

	start_ms := max(position_ms, 0)
	if start_ms == 0 {
		if skipped := sb.skip_target(sponsor_segments[:], 0, stream.duration_ms); skipped > 0 {
			sb.mark_skipped(sponsor_segments[:], 0, skipped)
			start_ms = skipped
		}
	}
	rate = 1
	notice = ""

	video_cstr := strings.clone_to_cstring(stream.url)
	defer delete(video_cstr)
	j_video := env->NewStringUTF(video_cstr)
	if j_video == nil {
		env->ExceptionClear()
		show_notice("Video playback failed")
		return_to_grid = true
		dirty = true
		return
	}
	defer env->DeleteLocalRef(j_video)

	j_audio: android.jstring
	if stream.audio_url != "" && stream.audio_url != stream.url {
		audio_cstr := strings.clone_to_cstring(stream.audio_url)
		defer delete(audio_cstr)
		j_audio = env->NewStringUTF(audio_cstr)
		if j_audio == nil {
			env->ExceptionClear()
			show_notice("Video playback failed")
			return_to_grid = true
			dirty = true
			return
		}
	}
	defer if j_audio != nil {env->DeleteLocalRef(j_audio)}

	j_ua: android.jstring
	if ua := yt.stream_user_agent(stream.client); ua != "" {
		ua_cstr := strings.clone_to_cstring(ua)
		defer delete(ua_cstr)
		j_ua = env->NewStringUTF(ua_cstr)
		if env->ExceptionCheck() != 0 {env->ExceptionClear(); j_ua = nil}
	}
	defer if j_ua != nil {env->DeleteLocalRef(j_ua)}

	args := [7]android.jvalue {
		{l = j_video},
		{l = j_audio},
		{l = j_ua},
		{j = android.jlong(start_ms)},
		{z = start_paused ? 1 : 0},
		{f = android.jfloat(rate)},
		{j = android.jlong(android_playback_serial)},
	}
	env->CallVoidMethodA(android_activity, mid_player_load, &args[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		show_notice("Video playback failed")
		return_to_grid = true
		dirty = true
		return
	}

	android_active = true
	browsing = false
	loaded = false
	paused = start_paused
	duration_ms = stream.duration_ms
	stream_width, stream_height = stream.width, stream.height
	timeline = model.Timeline {
		position_ms    = start_ms,
		seek_target_ms = -1,
	}
	android_position_s = start_ms / 1000
	android_progress_at = sdl.GetTicks()
	delete(android_history.id)
	video_id := selected >= 0 && selected < len(catalog.videos) ? catalog.videos[selected].id : ""
	android_history = {
		id                = strings.clone(video_id),
		account           = account_revision,
		playback          = playback,
		start             = start_ms / 1000,
		position          = start_ms / 1000,
		reported_position = -1,
	}
	show_player_controls()
	dirty = true
}

start_video :: proc() {
	if selected < 0 || selected >= len(catalog.videos) {return}
	android_recoveries, android_recovery_at = 0, 0
	resolve_selected(model.video_resume_position(catalog.videos[selected]))
}

switch_player_quality :: proc(stream: yt.Stream, renderer: ^sdl.Renderer) {
	pos_ms := shown_position()
	was_paused := paused
	was_rate := rate
	load_video(stream, renderer, pos_ms, was_paused)
	if was_rate != 1 && player_rate(was_rate) {
		rate = was_rate
	}
}

stop_playback :: proc(from_recovery := false) {
	stop_touch()
	if android_active {
		report_android_history(false)
		env := sdl_jni_env()
		if env != nil && android_activity != nil && mid_player_stop != nil {
			env->CallVoidMethodA(android_activity, mid_player_stop, nil)
			if env->ExceptionCheck() != 0 {env->ExceptionClear()}
		}
	}
	android_active = false
	loaded = false
	paused = false
	duration_ms = 0
	stream_width, stream_height = 0, 0
	timeline = {
		seek_target_ms = -1,
	}
	seek_pending = {}
	android_position_s = 0
	delete(android_history.id)
	android_history = {}
	if !from_recovery {
		android_recoveries = 0
		android_recovery_at = 0
		playback += 1
		resolving = false
		browsing = true
		return_to_grid = false
		library_focus_pending = true
		clear_player_channel()
		clear_player_qualities()
		clear(&sponsor_segments)
	}
	dirty = true
}

player_pause :: proc(value: bool) -> bool {
	if !android_active {return false}
	env := sdl_jni_env()
	if env == nil || android_activity == nil || mid_player_pause == nil {return false}
	args := [1]android.jvalue{{z = value ? 1 : 0}}
	env->CallVoidMethodA(android_activity, mid_player_pause, &args[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return false
	}
	paused = value
	if value {report_android_history(false)}
	show_player_controls()
	dirty = true
	return true
}

player_rate_supported :: proc() -> bool {return true}
player_frame_step :: proc(_: int) -> bool {return false}
player_fullscreen_supported :: proc() -> bool {return false}
player_is_fullscreen :: proc() -> bool {return false}
player_toggle_fullscreen :: proc(_: ^sdl.Window) -> bool {return false}
player_volume_supported :: proc() -> bool {return false}
player_toggle_mute :: proc() -> (bool, bool) {return false, false}
player_adjust_volume :: proc(_: int) -> (int, bool) {return 0, false}

player_rate :: proc(value: f64) -> bool {
	if !android_active {return false}
	env := sdl_jni_env()
	if env == nil || android_activity == nil || mid_player_rate == nil {return false}
	args := [1]android.jvalue{{f = android.jfloat(value)}}
	env->CallVoidMethodA(android_activity, mid_player_rate, &args[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return false
	}
	return true
}

player_seek :: proc(target: f64) -> bool {
	if !android_active {return false}
	env := sdl_jni_env()
	if env == nil || android_activity == nil || mid_player_seek == nil {return false}
	clamped := max(target, 0)
	if duration_ms > 0 {clamped = min(clamped, duration_ms)}
	args := [1]android.jvalue{{j = android.jlong(clamped)}}
	env->CallVoidMethodA(android_activity, mid_player_seek, &args[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return false
	}
	android_position_s = clamped / 1000
	dirty = true
	return true
}

poll_player :: proc() {
	if !android_active {return}
	env := sdl_jni_env()
	if env == nil || android_activity == nil || mid_player_poll == nil || android_poll_buf == nil {
		return
	}
	args := [1]android.jvalue{{l = android_poll_buf}}
	env->CallVoidMethodA(android_activity, mid_player_poll, &args[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return
	}
	snap: [8]android.jlong
	env->GetLongArrayRegion(android_poll_buf, 0, 8, &snap[0])
	if env->ExceptionCheck() != 0 {
		env->ExceptionClear()
		return
	}
	if i64(snap[6]) != android_playback_serial {return}

	flags := u64(snap[0])
	pos_ms := f64(max(snap[1], 0))
	dur_ms := f64(max(snap[2], 0))
	buf_ms := f64(max(snap[3], 0))
	vw := int(snap[4])
	vh := int(snap[5])

	if (flags & ANDROID_FLAG_ERROR) != 0 {
		if !recover_android_playback() {
			show_notice("Video playback failed")
			return_to_grid = true
			dirty = true
		}
		return
	}

	if dur_ms > 0 && dur_ms != duration_ms {
		duration_ms = dur_ms
		dirty = true
	}
	if vw > 0 && vh > 0 && (vw != stream_width || vh != stream_height) {
		stream_width, stream_height = vw, vh
		dirty = true
	}

	was_loaded := loaded
	if (flags & ANDROID_FLAG_READY) != 0 {
		loaded = true
	}
	if loaded && !was_loaded {
		dirty = true
	}

	if (flags & ANDROID_FLAG_ENDED) != 0 {
		android_history.position = duration_ms > 0 ? duration_ms / 1000 : android_position_s
		report_android_history(true)
		return_to_grid = true
		dirty = true
		return
	}

	prev_sec := i64(timeline.position_ms / 1000)
	if timeline.seek_target_ms >= 0 {
		if abs(pos_ms - timeline.seek_target_ms) < 1500 || (flags & ANDROID_FLAG_READY) != 0 {
			timeline.seek_target_ms = -1
		}
	}
	timeline.position_ms = pos_ms
	timeline.buffer_start_ms = pos_ms
	timeline.buffer_end_ms = max(buf_ms, pos_ms)
	android_position_s = pos_ms / 1000
	android_history.position = android_position_s

	_ = sync_subtitles_dirty(timeline.position_ms)
	if player_controls_visible() && i64(pos_ms / 1000) != prev_sec {
		dirty = true
	}

	now := sdl.GetTicks()
	if loaded && !paused && now - android_progress_at >= 30_000 {
		android_progress_at = now
		report_android_history(false)
	}
}

start_text_input :: proc(window: ^sdl.Window) -> bool {
	if window == nil {return false}
	return sdl.StartTextInput(window)
}

stop_text_input :: proc(window: ^sdl.Window) {
	if window != nil {_ = sdl.StopTextInput(window)}
}

update_text_input :: proc() {}
has_screen_keyboard :: proc() -> bool {return sdl.HasScreenKeyboardSupport()}
