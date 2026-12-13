#+test
package youtube

import "core:testing"

@(test)
player_collects_all_audio_tracks_captions_and_chapters :: proc(t: ^testing.T) {
	data := `{"videoDetails":{
		"lengthSeconds":"600",
		"channelId":"UC-example",
		"title":"Multi track video",
		"shortDescription":"0:00 Intro\n02:15 - Mixing\n(05:30) Taste test\n99:00 Out of range"
	},"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[
		{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"xtags":"ChEKBWFjb250EghvcmlnaW5hbAoNCgRsYW5nEgVlbi1VUw","audioTrack":{"id":"en-US.4","displayName":"English original","audioIsDefault":false},"url":"https://media.example/en-aac"},
		{"mimeType":"audio/webm; codecs=\"opus\"","bitrate":140000,"xtags":"ChEKBWFjb250EghvcmlnaW5hbAoNCgRsYW5nEgVlbi1VUw","audioTrack":{"id":"en-US.4","displayName":"English original","audioIsDefault":false},"url":"https://media.example/en-opus"},
		{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"xtags":"ChQKBWFjb250EgtkdWJiZWQtYXV0bwoNCgRsYW5nEgVlcy1VUw","audioTrack":{"id":"es-US.3","displayName":"Spanish (Latin America)","audioIsDefault":true},"url":"https://media.example/es-aac"},
		{"mimeType":"audio/webm; codecs=\"opus\"","bitrate":140000,"xtags":"ChQKBWFjb250EgtkdWJiZWQtYXV0bwoNCgRsYW5nEgVlcy1VUw","audioTrack":{"id":"es-US.3","displayName":"Spanish (Latin America)","audioIsDefault":true},"url":"https://media.example/es-opus"},
		{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"audioTrack":{"id":"ru.3","displayName":"Russian","audioIsDefault":false},"url":"https://media.example/ru-aac"},
		{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"isDrc":true,"audioTrack":{"id":"en-US.4","displayName":"English original"},"url":"https://media.example/en-drc"},
		{"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":1080,"fps":60,"bitrate":4000,"url":"https://media.example/video"}
	]},"captions":{"playerCaptionsTracklistRenderer":{"captionTracks":[
		{"baseUrl":"https://media.example/sub-auto","name":{"simpleText":"English (auto-generated)"},"languageCode":"en","kind":"asr"},
		{"baseUrl":"https://media.example/sub-en","name":{"simpleText":"English"},"languageCode":"en"},
		{"baseUrl":"https://media.example/sub-ru","name":{"runs":[{"text":"Russian"}]},"languageCode":"ru"}
	]}}}`

	stream, err := parse_player(data, allow_opus = true)
	defer stream_destroy(&stream)
	testing.expect_value(t, err, .None)

	// Original audio first, Opus preferred per track when available, AAC fallback for Russian.
	testing.expect_value(t, len(stream.audio_tracks), 3)
	testing.expect_value(t, stream.audio_url, "https://media.example/en-opus")
	testing.expect_value(t, stream.audio_tracks[0].label, "English")
	testing.expect_value(t, stream.audio_tracks[0].is_original, true)
	testing.expect_value(t, stream.audio_tracks[1].label, "Spanish (Latin America)")
	testing.expect_value(t, stream.audio_tracks[1].url, "https://media.example/es-opus")
	testing.expect_value(t, stream.audio_tracks[2].label, "Russian")
	testing.expect_value(t, stream.audio_tracks[2].url, "https://media.example/ru-aac")

	// Manual captions sorted ahead of auto-generated, suffix stripped.
	testing.expect_value(t, len(stream.subtitles), 3)
	testing.expect_value(t, stream.subtitles[0].label, "English")
	testing.expect_value(t, stream.subtitles[0].is_auto, false)
	testing.expect_value(t, stream.subtitles[1].label, "Russian")
	testing.expect_value(t, stream.subtitles[1].is_auto, false)
	testing.expect_value(t, stream.subtitles[2].label, "English")
	testing.expect_value(t, stream.subtitles[2].is_auto, true)

	// Chapters parsed cleanly within duration.
	testing.expect_value(t, len(stream.chapters), 3)
	testing.expect_value(t, stream.chapters[0].start_ms, f64(0))
	testing.expect_value(t, stream.chapters[0].title, "Intro")
	testing.expect_value(t, stream.chapters[1].start_ms, f64(135000))
	testing.expect_value(t, stream.chapters[1].title, "Mixing")
	testing.expect_value(t, stream.chapters[2].start_ms, f64(330000))
	testing.expect_value(t, stream.chapters[2].title, "Taste test")
}

@(test)
parse_subtitles_handles_json3_xml_and_vtt :: proc(t: ^testing.T) {
	json3 := `{"events":[
		{"tStartMs":1000,"dDurationMs":3000,"segs":[{"utf8":"Hello "},{"utf8":"world"}]},
		{"tStartMs":3500,"dDurationMs":2000,"segs":[{"utf8":"Line 1\nLine 2"}]}
	]}`
	jcues := parse_subtitles(json3)
	defer subtitle_cues_destroy(&jcues)
	testing.expect_value(t, len(jcues), 2)
	testing.expect_value(t, jcues[0].text, "Hello world")
	// Overlapping end time clamped to next cue start.
	testing.expect_value(t, jcues[0].end_ms, f64(3500))
	testing.expect_value(t, jcues[1].text, "Line 1\nLine 2")

	xml := `<transcript><text start="1.5" dur="2.0">Tom &amp; Jerry&#39;s &lt;show&gt;</text></transcript>`
	xcues := parse_subtitles(xml)
	defer subtitle_cues_destroy(&xcues)
	testing.expect_value(t, len(xcues), 1)
	testing.expect_value(t, xcues[0].start_ms, f64(1500))
	testing.expect_value(t, xcues[0].end_ms, f64(3500))
	testing.expect_value(t, xcues[0].text, "Tom & Jerry's <show>")

	vtt := "WEBVTT\n\n00:00:02.000 --> 00:00:04.500\nFirst line\nSecond line\n"
	vcues := parse_subtitles(vtt)
	defer subtitle_cues_destroy(&vcues)
	testing.expect_value(t, len(vcues), 1)
	testing.expect_value(t, vcues[0].start_ms, f64(2000))
	testing.expect_value(t, vcues[0].end_ms, f64(4500))
	testing.expect_value(t, vcues[0].text, "First line\nSecond line")
}

@(test)
parse_chapters_rejects_incomplete_lists :: proc(t: ^testing.T) {
	no_zero := parse_chapters("01:00 Middle\n02:00 End", 300000)
	defer chapters_destroy(&no_zero)
	testing.expect_value(t, len(no_zero), 0)

	single := parse_chapters("0:00 Only one", 300000)
	defer chapters_destroy(&single)
	testing.expect_value(t, len(single), 0)
}

@(test)
parse_subtitles_formats_word_timed_json3_and_long_manual_lines :: proc(t: ^testing.T) {
	// Word-timed json3 (YouTube ASR): splits on pauses, respects title abbreviations,
	// balances 2-line cues around the 37-char target, and extends short cues to readable duration.
	asr := `{"events":[
		{"tStartMs":1000,"dDurationMs":5000,"segs":[
			{"utf8":"Dr."},
			{"utf8":" Smith","tOffsetMs":250},
			{"utf8":" measured","tOffsetMs":500},
			{"utf8":" everything,","tOffsetMs":800},
			{"utf8":" then","tOffsetMs":1100},
			{"utf8":" chilled","tOffsetMs":1350},
			{"utf8":" the","tOffsetMs":1600},
			{"utf8":" flask","tOffsetMs":1800},
			{"utf8":" cleanly.","tOffsetMs":2050}
		]},
		{"tStartMs":3500,"aAppend":1,"segs":[{"utf8":"\n"}]},
		{"tStartMs":4800,"dDurationMs":2000,"segs":[
			{"utf8":"Next"},
			{"utf8":" step!","tOffsetMs":300}
		]}
	]}`
	cues := parse_subtitles(asr)
	defer subtitle_cues_destroy(&cues)
	testing.expect_value(t, len(cues), 2)
	testing.expect_value(t, cues[0].start_ms, f64(1000))
	testing.expect_value(
		t,
		cues[0].text,
		"Dr. Smith measured everything,\nthen chilled the flask cleanly.",
	)
	testing.expect(t, cues[0].end_ms >= 3550 && cues[0].end_ms <= 4800)
	testing.expect_value(t, cues[1].start_ms, f64(4800))
	testing.expect_value(t, cues[1].text, "Next step!")
	testing.expect(t, cues[1].end_ms - cues[1].start_ms >= 834)

	// Long single-line manual caption wraps into 2 balanced lines; explicit breaks stay intact.
	manual := `{"events":[{"tStartMs":1000,"dDurationMs":3000,"segs":[{"utf8":"Once everything dissolves cleanly, we chill it and hit it with CO2."}]}]}`
	mcues := parse_subtitles(manual)
	defer subtitle_cues_destroy(&mcues)
	testing.expect_value(t, len(mcues), 1)
	testing.expect_value(
		t,
		mcues[0].text,
		"Once everything dissolves cleanly,\nwe chill it and hit it with CO2.",
	)
}
