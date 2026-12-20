package youtube

import "../model"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:net"
import "core:slice"
import "core:strings"

Video_Limit :: struct {
	codec:              string,
	width, height, fps: int,
}

video_codec :: proc(mime: string) -> string {
	if !strings.has_prefix(mime, "video/") {return ""}
	for pair in ([][2]string{{"av01", "av1"}, {"vp09", "vp9"}, {"vp9", "vp9"}, {"avc1", "h264"}, {"hvc1", "hevc"}, {"hev1", "hevc"}}) {
		if strings.contains(mime, pair[0]) {return pair[1]}
	}
	return ""
}

supported_video :: proc(codec: string, width, height, fps: int, limits: []Video_Limit) -> bool {
	if codec == "" || width <= 0 || height <= 0 || fps <= 0 {return false}
	if limits == nil {return true} 	// Host tools do not have LG capabilities.
	for limit in limits {
		if limit.codec == codec {
			return width <= limit.width && height <= limit.height && fps <= limit.fps
		}
	}
	return false
}

@(private = "file")
better_video :: proc(a, b: Video_Quality) -> bool {
	area_a, area_b := i64(a.width) * i64(a.height), i64(b.width) * i64(b.height)
	if area_a != area_b {return area_a > area_b}
	if a.fps != b.fps {return a.fps > b.fps}
	if a.hdr != b.hdr {return a.hdr}
	return a.bitrate > b.bitrate
}

// Pick the highest quality within max_height, or the highest overall when max_height <= 0.
// Falls back to the lowest available stream if every stream exceeds max_height.
select_quality_index :: proc(qualities: []Video_Quality, max_height: int) -> int {
	if len(qualities) == 0 {return -1}
	if max_height <= 0 {return 0}
	for q, i in qualities {
		if model.quality_bucket(q.width, q.height) <= max_height {return i}
	}
	return len(qualities) - 1
}

@(private = "file")
xtag_value :: proc(data, key: string) -> (string, bool) {
	if len(key) == 0 || len(key) > 127 {return "", false}
	i := 0
	for i + 2 + len(key) + 2 <= len(data) {
		if data[i] == 0x0a && int(data[i + 1]) == len(key) && data[i + 2:i + 2 + len(key)] == key {
			val_tag := i + 2 + len(key)
			if data[val_tag] == 0x12 {
				val_len := int(data[val_tag + 1])
				val_start := val_tag + 2
				if val_start + val_len <= len(data) {
					return data[val_start:val_start + val_len], true
				}
			}
		}
		i += 1
	}
	return "", false
}

@(private = "file")
clean_audio_label :: proc(raw: string, is_original, is_descriptive: bool) -> string {
	s := strings.trim_space(raw)
	if is_original {
		for suffix in ([?]string{" original", " (original)", " Original", " (Original)"}) {
			if strings.has_suffix(s, suffix) {
				s = strings.trim_space(s[:len(s) - len(suffix)])
				break
			}
		}
	}
	if is_descriptive {
		for suffix in ([?]string{" descriptive", " (descriptive)", " Descriptive", " (Descriptive)"}) {
			if strings.has_suffix(s, suffix) {
				s = strings.trim_space(s[:len(s) - len(suffix)])
				break
			}
		}
	}
	return s
}

@(private = "file")
better_audio :: proc(a, b: Audio_Track) -> bool {
	if a.is_opus != b.is_opus {return a.is_opus}
	return a.bitrate > b.bitrate
}

@(private = "file")
format_url :: proc(format: json.Value, allow_cipher: bool, allocator: mem.Allocator) -> string {
	if direct, ok := field(format, "url").(json.String);
	   ok && strings.has_prefix(string(direct), "https://") {
		return string(direct)
	}
	if !allow_cipher {return ""}
	cipher, has_cipher := field(format, "signatureCipher").(json.String)
	if !has_cipher || cipher == "" {
		cipher, has_cipher = field(format, "cipher").(json.String)
	}
	if !has_cipher || cipher == "" {return ""}

	raw_url, sig, sp: string
	sp = "signature"
	rest := string(cipher)
	for len(rest) > 0 {
		amp := strings.index_byte(rest, '&')
		seg := amp >= 0 ? rest[:amp] : rest
		if eq := strings.index_byte(seg, '='); eq > 0 {
			k := seg[:eq]
			v := seg[eq + 1:]
			switch k {
			case "url":
				raw_url = v
			case "s":
				sig = v
			case "sp":
				if v != "" {sp = v}
			}
		}
		if amp < 0 {break}
		rest = rest[amp + 1:]
	}
	if raw_url == "" || sig == "" {return ""}
	decoded_url, ok := net.percent_decode(raw_url, allocator)
	if !ok || !strings.has_prefix(decoded_url, "https://") {return ""}
	return strings.concatenate(
		{decoded_url, "&__lt_sp=", sp, "&__lt_s=", sig},
		allocator = allocator,
	)
}

@(private = "file")
collect_audio_tracks :: proc(
	adaptive, combined: json.Array,
	allow_opus: bool,
	allow_cipher: bool,
	allocator: mem.Allocator,
) -> [dynamic]Audio_Track {
	// Keep best rendition per track key. Signed source URLs are never logged.
	by_key := make(map[string]Audio_Track)
	defer {
		for key, tr in by_key {
			delete(key)
			delete(tr.url)
			delete(tr.label)
		}
		delete(by_key)
	}
	has_tagged := false

	for format in adaptive {
		mime, mime_ok := field(format, "mimeType").(json.String)
		if !mime_ok {continue}
		is_opus :=
			strings.has_prefix(string(mime), "audio/webm;") &&
			strings.contains(string(mime), "opus")
		is_aac :=
			strings.has_prefix(string(mime), "audio/mp4;") &&
			strings.contains(string(mime), "mp4a.40.2")
		if is_opus {
			if !allow_opus {continue}
		} else if !is_aac {
			continue
		}

		url := format_url(format, allow_cipher, allocator)
		bitrate, has_bitrate := numeric(field(format, "bitrate"))
		is_drc_flag, _ := field(format, "isDrc").(json.Boolean)
		if url == "" || !has_bitrate || bool(is_drc_flag) {continue}

		acont: string
		xlang: string
		xtags_buf: []u8
		defer delete(xtags_buf)
		if tags, tagged := field(format, "xtags").(json.String); tagged && tags != "" {
			encoded, valid := net.percent_decode(string(tags))
			if !valid {continue}
			decoded, err := base64.decode(encoded, base64.DEC_URL_TABLE)
			delete(encoded)
			if err != nil {continue}
			xtags_buf = decoded
			data := string(decoded)
			if drc_val, has_drc := xtag_value(data, "drc"); has_drc && drc_val == "1" {continue}
			acont, _ = xtag_value(data, "acont")
			xlang, _ = xtag_value(data, "lang")
		}

		track_obj := field(format, "audioTrack")
		track_id_raw, _ := field(track_obj, "id").(json.String)
		display_raw, _ := field(track_obj, "displayName").(json.String)
		is_default_val, has_default := field(track_obj, "audioIsDefault").(json.Boolean)

		is_original := acont == "original"
		is_descriptive := acont == "descriptive"
		if !is_original && display_raw != "" {
			low := strings.to_lower(string(display_raw))
			if strings.contains(low, "original") {is_original = true}
			if strings.contains(low, "descriptive") {is_descriptive = true}
			delete(low)
		}
		is_default := has_default && bool(is_default_val)
		tagged :=
			track_id_raw != "" || display_raw != "" || acont != "" || xlang != "" || has_default
		if tagged {has_tagged = true}

		key: string
		if track_id_raw != "" {
			key = strings.clone(string(track_id_raw))
		} else if xlang != "" || acont != "" {
			key = strings.concatenate({xlang, ":", acont})
		} else {
			key = strings.clone("")
		}

		raw_label := string(display_raw)
		if raw_label == "" {raw_label = xlang}
		if raw_label == "" {raw_label = "Original"}
		cleaned := clean_audio_label(raw_label, is_original, is_descriptive)
		if cleaned == "" {cleaned = raw_label}

		candidate := Audio_Track {
			url            = url,
			label          = cleaned,
			bitrate        = int(bitrate),
			is_opus        = is_opus,
			is_original    = is_original,
			is_default     = is_default,
			is_descriptive = is_descriptive,
		}

		if existing, found := &by_key[key]; found {
			if better_audio(candidate, existing^) {
				delete(existing.url)
				delete(existing.label)
				existing^ = {
					url            = strings.clone(candidate.url),
					label          = strings.clone(candidate.label),
					bitrate        = candidate.bitrate,
					is_opus        = candidate.is_opus,
					is_original    = candidate.is_original || existing.is_original,
					is_default     = candidate.is_default || existing.is_default,
					is_descriptive = candidate.is_descriptive || existing.is_descriptive,
				}
			}
			delete(key)
		} else {
			by_key[key] = {
				url            = strings.clone(candidate.url),
				label          = strings.clone(candidate.label),
				bitrate        = candidate.bitrate,
				is_opus        = candidate.is_opus,
				is_original    = candidate.is_original,
				is_default     = candidate.is_default,
				is_descriptive = candidate.is_descriptive,
			}
		}
	}

	tracks := make([dynamic]Audio_Track, 0, len(by_key))
	for key, &tr in by_key {
		// Drop untagged fallback formats when explicit tagged tracks exist.
		if has_tagged && key == "" {continue}
		// Move string ownership directly out of the map.
		append(&tracks, tr)
		tr.url, tr.label = "", ""
	}

	if len(tracks) == 0 {
		// Some responses expose AAC only in a combined stream. Read its audio
		// without reducing the independently selected video quality.
		for format in combined {
			mime, _ := field(format, "mimeType").(json.String)
			url := format_url(format, allow_cipher, allocator)
			if url != "" && strings.contains(string(mime), "mp4a.40.2") {
				append(
					&tracks,
					Audio_Track {
						url = strings.clone(url),
						label = strings.clone("Original"),
						is_original = true,
						is_default = true,
					},
				)
				break
			}
		}
	}

	if len(tracks) > 1 {
		slice.cold_sort_by(tracks[:], proc(a, b: Audio_Track) -> bool {
			if a.is_original != b.is_original {return a.is_original}
			if a.is_descriptive != b.is_descriptive {return !a.is_descriptive}
			if a.is_default != b.is_default {return a.is_default}
			return strings.compare(a.label, b.label) < 0
		})
	}
	return tracks
}

// Return separate direct sources and all supported quality tiers, audio tracks,
// subtitle tracks, and chapters. Returned strings remain owned by the caller.
parse_player :: proc(
	data: string,
	limits: []Video_Limit = nil,
	max_height: int = 0,
	allow_opus: bool = false,
	allow_cipher: bool = false,
	allow_hdr: bool = true,
) -> (
	stream: Stream,
	error: Error,
) {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	arena_alloc := mem.dynamic_arena_allocator(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return {}, .Invalid_Response}
	status, _ := field(field(value, "playabilityStatus"), "status").(json.String)
	if status != "OK" {return {}, .Unavailable}
	adaptive, _ := field(field(value, "streamingData"), "adaptiveFormats").(json.Array)
	combined, _ := field(field(value, "streamingData"), "formats").(json.Array)
	audio_tracks := collect_audio_tracks(adaptive, combined, allow_opus, allow_cipher, arena_alloc)
	if len(audio_tracks) == 0 {
		audio_tracks_destroy(&audio_tracks)
		return {}, .No_Direct_Stream
	}

	// Keep the best supported stream per resolution bucket.
	buckets := make(map[int]Video_Quality)
	defer delete(buckets)
	for formats in ([]json.Array{adaptive, combined}) {
		for format in formats {
			url := format_url(format, allow_cipher, arena_alloc)
			mime, _ := field(format, "mimeType").(json.String)
			width, _ := numeric(field(format, "width"))
			height, _ := numeric(field(format, "height"))
			fps, _ := numeric(field(format, "fps"))
			bitrate, _ := numeric(field(format, "bitrate"))
			codec := video_codec(string(mime))
			drm, _ := field(format, "drmFamilies").(json.Array)
			if len(drm) > 0 ||
			   url == "" ||
			   !supported_video(codec, int(width), int(height), int(fps), limits) {continue}
			transfer, _ := field(
				field(format, "colorInfo"),
				"transferCharacteristics",
			).(json.String)
			transfer_name := strings.trim_prefix(
				string(transfer),
				"COLOR_TRANSFER_CHARACTERISTICS_",
			)
			hdr := transfer_name == "SMPTEST2084" || transfer_name == "ARIB_STD_B67"
			if hdr && !allow_hdr {continue}
			candidate := Video_Quality {
				url     = url,
				width   = int(width),
				height  = int(height),
				fps     = int(fps),
				bitrate = int(bitrate),
				is_pq   = transfer_name == "SMPTEST2084",
				hdr     = hdr,
			}
			bucket := model.quality_bucket(candidate.width, candidate.height)
			if existing, found := buckets[bucket]; !found || better_video(candidate, existing) {
				buckets[bucket] = candidate
			}
		}
	}
	if len(buckets) == 0 {
		audio_tracks_destroy(&audio_tracks)
		return {}, .No_Direct_Stream
	}

	stream.qualities = make([dynamic]Video_Quality, 0, len(buckets))
	for _, q in buckets {
		owned := q
		owned.url = strings.clone(q.url)
		append(&stream.qualities, owned)
	}
	slice.cold_sort_by(stream.qualities[:], proc(a, b: Video_Quality) -> bool {
		ba := model.quality_bucket(a.width, a.height)
		bb := model.quality_bucket(b.width, b.height)
		if ba != bb {return ba > bb}
		return better_video(a, b)
	})
	chosen := stream.qualities[select_quality_index(stream.qualities[:], max_height)]
	stream.url = strings.clone(chosen.url)
	stream.width, stream.height, stream.fps = chosen.width, chosen.height, chosen.fps
	stream.is_pq = chosen.is_pq
	stream.audio_tracks = audio_tracks
	stream.audio_url = strings.clone(audio_tracks[0].url)
	details := field(value, "videoDetails")
	channel_id, _ := field(details, "channelId").(json.String)
	stream.channel_id = strings.clone(string(channel_id))
	title, _ := field(details, "title").(json.String)
	stream.title = strings.clone(string(title))
	seconds, _ := numeric(field(details, "lengthSeconds"))
	if seconds > 0 {stream.duration_ms = seconds * 1000}
	desc, _ := field(details, "shortDescription").(json.String)
	stream.chapters = parse_chapters(string(desc), stream.duration_ms)
	stream.subtitles = parse_caption_tracks(value)
	return
}
