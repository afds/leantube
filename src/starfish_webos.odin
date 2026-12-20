#+build linux:default arm32
package main

import reader "./playback"
import "base:runtime"
import "core:c"
import queue "core:container/queue"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:time"

// The C++ type stays opaque. Only the upstream C interface crosses this boundary.
Starfish :: struct {}
// Events handled by LeanTube. Other native events are ignored.
Starfish_Event :: enum c.int {
	Frame_Ready       = 0x00, // value is a presentation timestamp in nanoseconds.
	Error             = 0x12,
	Error_Text        = 0x13,
	Preload_Completed = 0x15,
	Loaded            = 0x16,
	Unloaded          = 0x17,
	Seek_Done         = 0x19,
	Playing           = 0x1a,
	Paused            = 0x1b,
	End_Of_Stream     = 0x1c,
	Dropped_Frame     = 0x30,
}
Starfish_Callback :: #type proc "c" (kind: c.int, value: i64, text: cstring, user: rawptr)
foreign import starfish "system:playerAPIs_C"
foreign starfish {
	@(link_name = "StarfishMediaAPIs_hasLoadWithData")
	sf_has_load_with_data :: proc() -> bool ---
	@(link_name = "StarfishMediaAPIs_create")
	sf_create :: proc(_: cstring) -> ^Starfish ---
	@(link_name = "StarfishMediaAPIs_destroy")
	sf_destroy :: proc(_: ^Starfish) ---
	@(link_name = "StarfishMediaAPIs_getMediaID")
	sf_media_id :: proc(_: ^Starfish) -> cstring ---
	@(link_name = "StarfishMediaAPIs_load")
	sf_load :: proc(_: ^Starfish, _: cstring, _: Starfish_Callback, _: rawptr) -> bool ---
	// The bool reports adapter success; reply text reports native acceptance.
	@(link_name = "StarfishMediaAPIs_feed")
	sf_feed :: proc(_: ^Starfish, _: cstring, _: [^]u8, _: c.size_t) -> bool ---
	@(link_name = "StarfishMediaAPIs_notifyForeground")
	sf_foreground :: proc(_: ^Starfish) -> bool ---
	@(link_name = "StarfishMediaAPIs_play")
	sf_play :: proc(_: ^Starfish) -> bool ---
	@(link_name = "StarfishMediaAPIs_pause")
	sf_pause :: proc(_: ^Starfish) -> bool ---
	@(link_name = "StarfishMediaAPIs_pushEOS")
	sf_eos :: proc(_: ^Starfish) -> bool ---
	// JSON: playRate is a multiplier; audioOutput:true keeps audio enabled.
	@(link_name = "StarfishMediaAPIs_setPlayRate")
	sf_rate :: proc(_: ^Starfish, _: cstring) -> bool ---
	// Position is in plain milliseconds. Seek_Done reports completion.
	@(link_name = "StarfishMediaAPIs_seek")
	sf_seek :: proc(_: ^Starfish, _: cstring) -> bool ---
	@(link_name = "StarfishMediaAPIs_videoLimits")
	sf_video_limits :: proc(_: cstring, _: ^c.int, _: ^c.int, _: ^c.int) -> bool ---
	@(link_name = "StarfishMediaAPIs_unload")
	sf_unload :: proc(_: ^Starfish) -> bool ---
}
Decoder_Status :: struct {
	legacy:                                             bool, // Fixed before Load starts native callbacks.
	loaded, unloaded, error, playing, ended, resetting: i32,
	presentation_updates, dropped, frame_ns:            i64,
}
decoder_callback :: proc "c" (kind: c.int, value: i64, text: cstring, user: rawptr) {
	context = runtime.default_context()
	s := cast(^Decoder_Status)user
	event := Starfish_Event(kind)
	// Ignore old pictures and EOS while the native input is being flushed.
	if (event == .Frame_Ready || event == .End_Of_Stream) &&
	   sync.atomic_load(&s.resetting) != 0 {return}
	// Never log event strings, load requests, or packet pointers.
	#partial switch event {
	case .Frame_Ready:
		if s.legacy {sync.atomic_store(&s.loaded, 1)}
		sync.atomic_store(&s.frame_ns, value); sync.atomic_add(&s.presentation_updates, 1)
	case .Error, .Error_Text:
		sync.atomic_store(&s.error, i32(value == 0 ? -1 : value))
	case .Preload_Completed:
		if s.legacy {sync.atomic_store(&s.loaded, 1)}
	case .Loaded:
		sync.atomic_store(&s.loaded, 1)
	case .Unloaded:
		sync.atomic_store(&s.unloaded, 1)
	case .Seek_Done:
		sync.atomic_store(&s.resetting, 0)
	case .Playing:
		sync.atomic_store(&s.playing, 1)
	case .Paused:
		sync.atomic_store(&s.playing, 0)
	case .End_Of_Stream:
		sync.atomic_store(&s.ended, 1)
	case .Dropped_Frame:
		sync.atomic_add(&s.dropped, 1)
	}
}
decoder_close :: proc(api: ^Starfish, status: ^Decoder_Status) -> bool {
	accepted := sf_unload(api)
	start := time.tick_now()
	for sync.atomic_load(&status.unloaded) == 0 && reader.seconds_since(start) < 3 {
		poll_services()
		time.sleep(5 * time.Millisecond)
	}
	complete := sync.atomic_load(&status.unloaded) != 0 || (status.legacy && accepted)
	fmt.printf(
		"{{\"event\":\"decoder_unload\",\"accepted\":%v,\"completed\":%v}}\n",
		accepted,
		complete,
	)
	release_display()
	// A missing completion is fatal. Keep callback storage
	// live until process exit rather than reuse a possibly live native session.
	if !complete {running = false; return false}
	sf_destroy(api)
	free(status)
	return true
}
decoder_open :: proc(
	v, a: ^reader.Track,
	target: f64,
) -> (
	api: ^Starfish,
	status: ^Decoder_Status,
) {
	config, valid := reader.aac_config(a.audio_config)
	if !a.audio_config_valid || !valid {return}
	api = sf_create(nil)
	if api == nil {return}
	status = new(Decoder_Status)
	sync.atomic_store_explicit(&status.frame_ns, -1, .Relaxed)
	id := string(sf_media_id(api))
	hdr := "none"
	if v.color_transfer == 16 {hdr = "HDR10"}
	if v.color_transfer == 18 {hdr = "HLG"}
	// webOS 3.4 rejects a fractional frameRate or missing fields with ERROR_06.
	// Same shape as the built-in YouTube app's MSE metadata.
	metadata := fmt.aprintf(
		`{{"context":"%s","content":"movie","video":{{"width":%d,"height":%d,"frameRate":%d,"scanType":"VIDEO_PROGRESSIVE","bitRate":0,"adaptive":true,"path":"network","pixelAspectRatio":{{"width":1,"height":1}},"data3D":{{"originalPattern":"2d","currentPattern":"2d","typeLR":"LR"}},"hdrType":"%s"}}}}`,
		id,
		v.width,
		v.height,
		int(math.round(v.fps)),
		hdr,
	)
	defer delete(metadata)
	if !attach_display(APP_ID, id, metadata, v.width, v.height) {
		release_display()
		sf_destroy(api)
		free(status)
		return nil, nil
	}
	status.legacy = legacy_plane
	request := starfish_load_request(
		{
			app_id = APP_ID,
			video_codec = string(native_video_codec(v.codec)),
			width = v.width,
			height = v.height,
			fps_value = v.frame_rate.num,
			fps_scale = v.frame_rate.den,
			fps = v.fps,
			target_seconds = target,
			audio_rate = config.rate,
			audio_channels = config.channels,
			window_id = display_window_id(),
		},
	)
	data, err := json.marshal(request)
	if err != nil {
		release_display()
		sf_destroy(api)
		free(status)
		return nil, nil
	}
	defer delete(data)
	body := strings.clone_to_cstring(string(data))
	defer delete(body)
	sf_foreground(api)
	if !sf_load(api, body, decoder_callback, status) {decoder_close(api, status); return nil, nil}
	if status.legacy {
		// Early Starfish assigns the media ID during Load, not construction.
		sync.atomic_store(&status.playing, 0)
		legacy_media_id = strings.clone(string(sf_media_id(api)))
	}
	fmt.printf(
		"{{\"event\":\"decoder_load\",\"codec\":\"%s\",\"width\":%d,\"height\":%d,\"fps\":%.6f,\"transfer\":%d,\"audio_rate\":%d,\"audio_channels\":%d}}\n",
		v.codec,
		v.width,
		v.height,
		v.fps,
		v.color_transfer,
		config.rate,
		config.channels,
	)
	return
}
decoder_feed :: proc(api: ^Starfish, t: ^reader.Track, limit: f64) -> bool {
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	fed := false
	body_buf: [128]u8
	reply: [256]u8
	for reader.current_packet(t) && queue.front(&t.packets).pts <= limit {
		p := queue.front(&t.packets)
		formatted := fmt.bprintf(
			body_buf[:len(body_buf) - 1],
			`{{"bufferAddr":"0x%x","bufferSize":%d,"pts":%d,"esData":%d}}`,
			uintptr(p.packet.data),
			p.packet.size,
			i64(p.pts * 1e9),
			t.media_type == 0 ? 1 : 2,
		)
		body_buf[len(formatted)] = 0
		reply[0] = 0
		if !sf_feed(api, cstring(raw_data(body_buf[:])), raw_data(reply[:]), len(reply)) {
			return false
		}
		text := string(cstring(raw_data(reply[:])))
		if strings.contains(text, "BufferFull") || strings.contains(text, "Pending") {break}
		if !strings.contains(text, "Ok") {
			fmt.eprintf("decoder_feed rejected es=%d reply=%s\n", t.media_type == 0 ? 1 : 2, text)
			return false
		}
		p = queue.pop_front(&t.packets)
		t.queued_bytes -= i64(p.packet.size)
		reader.av_packet_free(&p.packet)
		fed = true
	}
	if fed {sync.cond_signal(&t.changed)}
	return true
}
