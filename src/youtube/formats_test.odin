#+test
package youtube

import "core:testing"

@(test)
player_selects_highest_supported_resolution_frame_rate_and_hdr :: proc(t: ^testing.T) {
	data := `{"videoDetails":{"lengthSeconds":"123","channelId":"UC-example","title":"Example video"},"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"xtags":"ChEKBWFjb250EghvcmlnaW5hbAoNCgRsYW5nEgVlbi1VUw","audioTrack":{"audioIsDefault":false},"url":"https://media.example/original"},
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"xtags":"ChQKBWFjb250EgtkdWJiZWQtYXV0bwoNCgRsYW5nEgVkZS1ERQ","audioTrack":{"audioIsDefault":true},"url":"https://media.example/dub"},
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"isDrc":true,"url":"https://media.example/drc"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":3840,"height":2160,"fps":30,"bitrate":100,"url":"https://media.example/30"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":3840,"height":2160,"fps":60,"bitrate":200,"url":"https://media.example/sdr"},
	{"mimeType":"video/webm; codecs=\"vp9.2\"","width":3840,"height":2160,"fps":60,"bitrate":100,"colorInfo":{"transferCharacteristics":"COLOR_TRANSFER_CHARACTERISTICS_SMPTEST2084"},"url":"https://media.example/hdr"},
	{"mimeType":"video/mp4; codecs=\"av01\"","width":7680,"height":4320,"fps":60,"url":"https://media.example/av1"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":7680,"height":4320,"fps":60,"url":"http://media.example/insecure"}
	]}}`
	limits := []Video_Limit{{"vp9", 4096, 2304, 60}, {"av1", 0, 0, 0}}
	stream, error := parse_player(data, limits)
	defer stream_destroy(&stream)
	testing.expect_value(t, error, .None)
	testing.expect_value(t, stream.channel_id, "UC-example")
	testing.expect_value(t, stream.title, "Example video")
	testing.expect_value(t, stream.url, "https://media.example/hdr")
	testing.expect_value(t, stream.audio_url, "https://media.example/original")
	testing.expect(t, stream.width == 3840 && stream.height == 2160)
	testing.expect_value(t, stream.fps, 60)
	testing.expect_value(t, stream.is_pq, true)
	testing.expect_value(t, stream.duration_ms, f64(123000))
	// A more capable device is not limited to the tested TV's resolution.
	larger, larger_error := parse_player(data, {{"av1", 7680, 4320, 60}})
	defer stream_destroy(&larger)
	testing.expect_value(t, larger_error, .None)
	testing.expect_value(t, larger.width, 7680)
	// After an HDR decoder failure, the same resolution falls back to SDR.
	sdr, sdr_error := parse_player(data, limits, allow_hdr = false)
	defer stream_destroy(&sdr)
	testing.expect_value(t, sdr_error, .None)
	testing.expect_value(t, sdr.url, "https://media.example/sdr")
	testing.expect_value(t, sdr.is_pq, false)
	for q in sdr.qualities {testing.expect(t, !q.hdr)}
}

@(test)
combined_audio_does_not_reduce_separate_video_quality :: proc(t: ^testing.T) {
	stream, error := parse_player(
		`{"playabilityStatus":{"status":"OK"},"streamingData":{
	"adaptiveFormats":[{"mimeType":"video/webm; codecs=\"vp9\"","width":3840,"height":2160,"fps":60,"url":"https://media.example/video"}],
	"formats":[{"mimeType":"video/mp4; codecs=\"avc1, mp4a.40.2\"","width":640,"height":360,"fps":30,"url":"https://media.example/audio"}]}}`,
	)
	defer stream_destroy(&stream)
	testing.expect_value(t, error, .None)
	testing.expect_value(t, stream.width, 3840)
	testing.expect_value(t, stream.audio_url, "https://media.example/audio")
}

@(test)
no_supported_video_does_not_return_audio_or_manifest_as_video :: proc(t: ^testing.T) {
	stream, error := parse_player(
		`{"playabilityStatus":{"status":"OK"},"streamingData":{
	"hlsManifestUrl":"https://media.example/master.m3u8",
	"adaptiveFormats":[{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://media.example/audio"},
	{"mimeType":"video/mp4; codecs=\"av01\"","width":3840,"height":2160,"fps":60,"url":"https://media.example/video"}]}}`,
		{{"av1", 0, 0, 0}},
	)
	testing.expect_value(t, error, .No_Direct_Stream)
	testing.expect(t, stream.url == "" && stream.audio_url == "")
}

@(test)
legacy_profile_selects_vp9_4k60_and_rejects_av1 :: proc(t: ^testing.T) {
	data := `{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://media.example/audio"},
	{"mimeType":"video/mp4; codecs=\"avc1.640028\"","width":1920,"height":1080,"fps":30,"url":"https://media.example/h264-30"},
	{"mimeType":"video/mp4; codecs=\"avc1.640033\"","width":1920,"height":1080,"fps":60,"url":"https://media.example/h264"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":3840,"height":2160,"fps":60,"url":"https://media.example/vp9"},
	{"mimeType":"video/mp4; codecs=\"av01.0.13M.08\"","width":7680,"height":4320,"fps":60,"url":"https://media.example/av1"}
	]}}`
	limits := []Video_Limit {
		{"h264", 1920, 1080, 60},
		{"hevc", 0, 0, 0},
		{"vp9", 3840, 2160, 60},
		{"av1", 0, 0, 0},
	}
	stream, error := parse_player(data, limits)
	defer stream_destroy(&stream)
	testing.expect_value(t, error, .None)
	testing.expect_value(t, stream.url, "https://media.example/vp9")
	fallback, fallback_error := parse_player(data, {{"h264", 1920, 1080, 30}})
	defer stream_destroy(&fallback)
	testing.expect_value(t, fallback_error, .None)
	testing.expect_value(t, fallback.url, "https://media.example/h264-30")
	h264, h264_error := parse_player(data, limits[:1])
	defer stream_destroy(&h264)
	testing.expect_value(t, h264_error, .None)
	testing.expect_value(t, h264.url, "https://media.example/h264")
}

@(test)
player_collects_sorted_qualities_and_honors_default_max_height :: proc(t: ^testing.T) {
	data := `{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://media.example/audio"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":640,"height":360,"fps":30,"bitrate":500,"url":"https://media.example/360"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":1280,"height":720,"fps":60,"bitrate":2000,"url":"https://media.example/720"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":804,"fps":30,"bitrate":4000,"url":"https://media.example/1080-wide"},
	{"mimeType":"video/webm; codecs=\"vp9.2\"","width":3840,"height":2160,"fps":60,"bitrate":15000,"colorInfo":{"transferCharacteristics":"COLOR_TRANSFER_CHARACTERISTICS_SMPTEST2084"},"url":"https://media.example/2160"}
	]}}`
	auto_stream, err := parse_player(data)
	defer stream_destroy(&auto_stream)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, len(auto_stream.qualities), 4)
	testing.expect_value(t, auto_stream.qualities[0].height, 2160)
	testing.expect_value(t, auto_stream.qualities[1].height, 804)
	testing.expect_value(t, auto_stream.qualities[2].height, 720)
	testing.expect_value(t, auto_stream.qualities[3].height, 360)
	testing.expect_value(t, auto_stream.url, "https://media.example/2160")

	capped_1080, err_1080 := parse_player(data, max_height = 1080)
	defer stream_destroy(&capped_1080)
	testing.expect_value(t, err_1080, .None)
	testing.expect_value(t, capped_1080.url, "https://media.example/1080-wide")

	capped_720, err_720 := parse_player(data, max_height = 720)
	defer stream_destroy(&capped_720)
	testing.expect_value(t, err_720, .None)
	testing.expect_value(t, capped_720.url, "https://media.example/720")

	// Below the lowest available stream falls back to the lowest available stream.
	capped_144, err_144 := parse_player(data, max_height = 144)
	defer stream_destroy(&capped_144)
	testing.expect_value(t, err_144, .None)
	testing.expect_value(t, capped_144.url, "https://media.example/360")
}

@(test)
player_prefers_original_opus_when_allowed_and_falls_back_to_aac :: proc(t: ^testing.T) {
	data := `{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://media.example/aac"},
	{"mimeType":"audio/webm; codecs=\"opus\"","bitrate":140000,"xtags":"ChEKBWFjb250EghvcmlnaW5hbAoNCgRsYW5nEgVlbi1VUw","audioTrack":{"audioIsDefault":false},"url":"https://media.example/opus-orig"},
	{"mimeType":"audio/webm; codecs=\"opus\"","bitrate":160000,"xtags":"ChQKBWFjb250EgtkdWJiZWQtYXV0bwoNCgRsYW5nEgVkZS1ERQ","audioTrack":{"audioIsDefault":true},"url":"https://media.example/opus-dub"},
	{"mimeType":"audio/webm; codecs=\"opus\"","bitrate":160000,"isDrc":true,"url":"https://media.example/opus-drc"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":1080,"fps":60,"url":"https://media.example/video"}
	]}}`
	aac_only, aac_err := parse_player(data, allow_opus = false)
	defer stream_destroy(&aac_only)
	testing.expect_value(t, aac_err, .None)
	testing.expect_value(t, aac_only.audio_url, "https://media.example/aac")

	opus_stream, opus_err := parse_player(data, allow_opus = true)
	defer stream_destroy(&opus_stream)
	testing.expect_value(t, opus_err, .None)
	testing.expect_value(t, opus_stream.audio_url, "https://media.example/opus-orig")

	no_opus := `{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://media.example/aac"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":1080,"fps":60,"url":"https://media.example/video"}
	]}}`
	fallback, fb_err := parse_player(no_opus, allow_opus = true)
	defer stream_destroy(&fallback)
	testing.expect_value(t, fb_err, .None)
	testing.expect_value(t, fallback.audio_url, "https://media.example/aac")
}

@(test)
signature_cipher_formats_parse_only_when_allowed :: proc(t: ^testing.T) {
	data := `{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
	{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"signatureCipher":"s=ABC%3D&sp=sig&url=https%3A%2F%2Fmedia.example%2Faudio%3Fitag%3D140"},
	{"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":1080,"fps":24,"bitrate":4000000,"signatureCipher":"s=XYZ%3D&sp=sig&url=https%3A%2F%2Fmedia.example%2Fvideo%3Fitag%3D248"}]}}`
	_, rejected := parse_player(data)
	testing.expect_value(t, rejected, .No_Direct_Stream)

	stream, err := parse_player(data, allow_cipher = true)
	defer stream_destroy(&stream)
	testing.expect_value(t, err, .None)
	testing.expect_value(
		t,
		stream.url,
		"https://media.example/video?itag=248&__lt_sp=sig&__lt_s=XYZ%3D",
	)
	testing.expect_value(
		t,
		stream.audio_url,
		"https://media.example/audio?itag=140&__lt_sp=sig&__lt_s=ABC%3D",
	)
}
