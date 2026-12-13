package youtube

import "../http"
import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Subtitle_Track :: struct {
	url:     string,
	label:   string,
	is_auto: bool,
}

Subtitle_Cue :: struct {
	start_ms: f64,
	end_ms:   f64,
	text:     string,
}

subtitles_destroy :: proc(tracks: ^[dynamic]Subtitle_Track) {
	for &tr in tracks^ {
		delete(tr.url)
		delete(tr.label)
	}
	delete(tracks^)
	tracks^ = nil
}

subtitle_cues_destroy :: proc(cues: ^[dynamic]Subtitle_Cue) {
	for &cue in cues^ {delete(cue.text)}
	delete(cues^)
	cues^ = nil
}

@(private = "file")
clean_caption_label :: proc(raw: string, is_auto: bool) -> string {
	s := strings.trim_space(raw)
	if is_auto {
		for suffix in ([?]string{" (auto-generated)", " (auto)", " - auto-generated"}) {
			if strings.has_suffix(s, suffix) {
				s = strings.trim_space(s[:len(s) - len(suffix)])
				break
			}
		}
	}
	return s
}

parse_caption_tracks :: proc(value: json.Value) -> [dynamic]Subtitle_Track {
	list, ok := field(
		field(field(value, "captions"), "playerCaptionsTracklistRenderer"),
		"captionTracks",
	).(json.Array)
	if !ok || len(list) == 0 {return nil}

	manual: [dynamic]Subtitle_Track
	auto_tracks: [dynamic]Subtitle_Track
	defer delete(auto_tracks)

	for item in list {
		raw_url, has_url := field(item, "baseUrl").(json.String)
		if !has_url || !strings.has_prefix(string(raw_url), "https://") {continue}
		lang, _ := field(item, "languageCode").(json.String)
		kind, _ := field(item, "kind").(json.String)
		is_auto := string(kind) == "asr"
		name := text(field(item, "name"))
		cleaned := clean_caption_label(name, is_auto)
		label := cleaned != "" ? strings.clone(cleaned) : strings.clone(string(lang))
		delete(name)
		if label == "" {
			delete(label)
			label = strings.clone("Subtitles")
		}
		track := Subtitle_Track {
			url     = strings.clone(string(raw_url)),
			label   = label,
			is_auto = is_auto,
		}
		if is_auto {
			append(&auto_tracks, track)
		} else {
			append(&manual, track)
		}
	}
	for tr in auto_tracks {append(&manual, tr)}
	if len(manual) == 0 {
		delete(manual)
		return nil
	}
	return manual
}

@(private = "file")
normalize_cue_text :: proc(raw: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	prev_space := false
	line_started := false
	has_lines := false
	for r in raw {
		if r == '\r' {continue}
		if r == '\n' {
			if line_started {
				strings.write_byte(&b, '\n')
				line_started = false
				prev_space = false
				has_lines = true
			}
			continue
		}
		if r == ' ' || r == '\t' {
			if line_started {prev_space = true}
			continue
		}
		if prev_space {
			strings.write_byte(&b, ' ')
			prev_space = false
		}
		strings.write_rune(&b, r)
		line_started = true
	}
	res := strings.trim_right(strings.to_string(b), "\n ")
	if res == "" || (!line_started && !has_lines) {return ""}
	return strings.clone(res)
}

@(private = "file")
decode_xml_text :: proc(raw: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	i := 0
	for i < len(raw) {
		if raw[i] == '<' {
			end := strings.index_byte(raw[i:], '>')
			if end < 0 {break}
			tag := raw[i + 1:i + end]
			if tag == "br" || tag == "br/" || tag == "br /" {
				strings.write_byte(&b, '\n')
			}
			i += end + 1
			continue
		}
		if raw[i] == '&' {
			semi := strings.index_byte(raw[i:], ';')
			if semi > 1 && semi <= 10 {
				ent := raw[i + 1:i + semi]
				written := true
				switch ent {
				case "amp":
					strings.write_byte(&b, '&')
				case "lt":
					strings.write_byte(&b, '<')
				case "gt":
					strings.write_byte(&b, '>')
				case "quot":
					strings.write_byte(&b, '"')
				case "apos", "#39":
					strings.write_byte(&b, '\'')
				case "nbsp":
					strings.write_byte(&b, ' ')
				case:
					if len(ent) >= 2 && ent[0] == '#' {
						code: u64
						ok: bool
						if len(ent) >= 3 && (ent[1] == 'x' || ent[1] == 'X') {
							code, ok = strconv.parse_u64(ent[2:], 16)
						} else {
							code, ok = strconv.parse_u64(ent[1:], 10)
						}
						if ok && code > 0 && code <= 0x10FFFF {
							buf, n := utf8.encode_rune(rune(code))
							strings.write_bytes(&b, buf[:n])
						} else {
							written = false
						}
					} else {
						written = false
					}
				}
				if written {
					i += semi + 1
					continue
				}
			}
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return normalize_cue_text(strings.to_string(b))
}

@(private = "file")
finalize_cues :: proc(cues: ^[dynamic]Subtitle_Cue) {
	if len(cues^) == 0 {return}
	slice.stable_sort_by(cues^[:], proc(a, b: Subtitle_Cue) -> bool {
		return a.start_ms < b.start_ms
	})
	for i in 0 ..< len(cues^) {
		if cues^[i].end_ms <= cues^[i].start_ms {
			if i + 1 < len(cues^) && cues^[i + 1].start_ms > cues^[i].start_ms {
				cues^[i].end_ms = min(cues^[i].start_ms + 5000, cues^[i + 1].start_ms)
			} else {
				cues^[i].end_ms = cues^[i].start_ms + 4000
			}
		} else if i + 1 < len(cues^) && cues^[i].end_ms > cues^[i + 1].start_ms {
			cues^[i].end_ms = cues^[i + 1].start_ms
		}
	}
}

@(private = "file")
parse_json3_subtitles :: proc(data: string) -> [dynamic]Subtitle_Cue {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return nil}
	events, ok := field(value, "events").(json.Array)
	if !ok {return nil}
	cues: [dynamic]Subtitle_Cue
	for ev in events {
		start_ms, has_start := numeric(field(ev, "tStartMs"))
		if !has_start || start_ms < 0 {continue}
		dur_ms, _ := numeric(field(ev, "dDurationMs"))
		segs, has_segs := field(ev, "segs").(json.Array)
		if !has_segs || len(segs) == 0 {continue}
		b: strings.Builder
		strings.builder_init(&b)
		for seg in segs {
			if utf, uok := field(seg, "utf8").(json.String); uok {
				strings.write_string(&b, string(utf))
			}
		}
		clean := normalize_cue_text(strings.to_string(b))
		strings.builder_destroy(&b)
		if clean == "" {continue}
		end_ms := dur_ms > 0 ? start_ms + dur_ms : start_ms
		append(&cues, Subtitle_Cue{start_ms = start_ms, end_ms = end_ms, text = clean})
	}
	finalize_cues(&cues)
	if len(cues) == 0 {
		delete(cues)
		return nil
	}
	return cues
}

@(private = "file")
xml_attr :: proc(tag, needle: string) -> (string, bool) {
	idx := strings.index(tag, needle)
	if idx < 0 {return "", false}
	rest := tag[idx + len(needle):]
	end := strings.index_byte(rest, '"')
	if end < 0 {return "", false}
	return rest[:end], true
}

@(private = "file")
parse_xml_subtitles :: proc(data: string) -> [dynamic]Subtitle_Cue {
	cues: [dynamic]Subtitle_Cue
	pos := 0
	for pos < len(data) {
		open := strings.index_byte(data[pos:], '<')
		if open < 0 {break}
		pos += open
		is_text :=
			strings.has_prefix(data[pos:], "<text ") || strings.has_prefix(data[pos:], "<text>")
		is_p := strings.has_prefix(data[pos:], "<p ") || strings.has_prefix(data[pos:], "<p>")
		if !is_text && !is_p {
			pos += 1
			continue
		}
		close_open := strings.index_byte(data[pos:], '>')
		if close_open < 0 {break}
		tag := data[pos:pos + close_open + 1]
		end_tag := is_text ? "</text>" : "</p>"
		body_start := pos + close_open + 1
		body_rel_end := strings.index(data[body_start:], end_tag)
		if body_rel_end < 0 {break}
		body := data[body_start:body_start + body_rel_end]
		pos = body_start + body_rel_end + len(end_tag)

		start_ms, dur_ms: f64
		valid_start := false
		if is_text {
			if s, ok := xml_attr(tag, `start="`); ok {
				if v, parsed := strconv.parse_f64(s); parsed && v >= 0 {
					start_ms = v * 1000
					valid_start = true
				}
			}
			if d, ok := xml_attr(tag, `dur="`); ok {
				if v, parsed := strconv.parse_f64(d); parsed && v > 0 {dur_ms = v * 1000}
			}
		} else {
			if s, ok := xml_attr(tag, `t="`); ok {
				if v, parsed := strconv.parse_f64(s); parsed && v >= 0 {
					start_ms = v
					valid_start = true
				}
			}
			if d, ok := xml_attr(tag, `d="`); ok {
				if v, parsed := strconv.parse_f64(d); parsed && v > 0 {dur_ms = v}
			}
		}
		if !valid_start {continue}
		clean := decode_xml_text(body)
		if clean == "" {continue}
		end_ms := dur_ms > 0 ? start_ms + dur_ms : start_ms
		append(&cues, Subtitle_Cue{start_ms = start_ms, end_ms = end_ms, text = clean})
	}
	finalize_cues(&cues)
	if len(cues) == 0 {
		delete(cues)
		return nil
	}
	return cues
}

@(private = "file")
parse_vtt_time :: proc(raw: string) -> (ms: f64, ok: bool) {
	s := strings.trim_space(raw)
	if space := strings.index_any(s, " \t"); space > 0 {s = s[:space]}
	dot := strings.index_any(s, ".,")
	frac_ms: f64
	if dot >= 0 {
		frac_str := s[dot + 1:]
		s = s[:dot]
		if len(frac_str) == 3 {
			if n, parsed := strconv.parse_i64(frac_str); parsed && n >= 0 {frac_ms = f64(n)}
		}
	}
	rest := s
	count := 0
	total: i64
	for part in strings.split_iterator(&rest, ":") {
		n, parsed := strconv.parse_i64(part)
		if !parsed || n < 0 {return 0, false}
		total = total * 60 + n
		count += 1
	}
	if count < 2 || count > 3 {return 0, false}
	return f64(total) * 1000 + frac_ms, true
}

@(private = "file")
parse_vtt_subtitles :: proc(data: string) -> [dynamic]Subtitle_Cue {
	cues: [dynamic]Subtitle_Cue
	rest := data
	in_cue := false
	cur_start, cur_end: f64
	buf: strings.Builder
	strings.builder_init(&buf)
	defer strings.builder_destroy(&buf)

	flush := proc(cues: ^[dynamic]Subtitle_Cue, buf: ^strings.Builder, start, end: f64) {
		raw := strings.to_string(buf^)
		if raw != "" {
			clean := decode_xml_text(raw)
			if clean != "" {
				append(cues, Subtitle_Cue{start_ms = start, end_ms = end, text = clean})
			}
		}
		strings.builder_reset(buf)
	}

	for line_raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(line_raw)
		if line == "" {
			if in_cue {
				flush(&cues, &buf, cur_start, cur_end)
				in_cue = false
			}
			continue
		}
		if arrow := strings.index(line, "-->"); arrow > 0 {
			if in_cue {flush(&cues, &buf, cur_start, cur_end)}
			s_ms, s_ok := parse_vtt_time(line[:arrow])
			e_ms, e_ok := parse_vtt_time(line[arrow + 3:])
			if s_ok && e_ok && e_ms > s_ms {
				cur_start, cur_end = s_ms, e_ms
				in_cue = true
			} else {
				in_cue = false
			}
			continue
		}
		if in_cue {
			if strings.builder_len(buf) > 0 {strings.write_byte(&buf, '\n')}
			strings.write_string(&buf, line)
		}
	}
	if in_cue {flush(&cues, &buf, cur_start, cur_end)}
	finalize_cues(&cues)
	if len(cues) == 0 {
		delete(cues)
		return nil
	}
	return cues
}

parse_subtitles :: proc(data: string) -> [dynamic]Subtitle_Cue {
	trimmed := strings.trim_space(data)
	if trimmed == "" {return nil}
	if strings.has_prefix(trimmed, "{") {
		return parse_json3_subtitles(trimmed)
	}
	if strings.has_prefix(trimmed, "WEBVTT") || strings.contains(trimmed, "-->") {
		return parse_vtt_subtitles(trimmed)
	}
	if strings.has_prefix(trimmed, "<") {
		return parse_xml_subtitles(trimmed)
	}
	return nil
}

fetch_subtitles :: proc(
	client: ^http.Client,
	base_url: string,
	stop_when: proc() -> bool = nil,
) -> (
	[dynamic]Subtitle_Cue,
	Error,
) {
	if !strings.has_prefix(base_url, "https://") {return nil, .Invalid_Response}
	if stop_when != nil && stop_when() {return nil, .Unavailable}
	url := base_url
	owned := false
	if !strings.contains(base_url, "fmt=") {
		sep := strings.contains(base_url, "?") ? "&" : "?"
		url = strings.concatenate({base_url, sep, "fmt=json3"})
		owned = true
	}
	defer if owned {delete(url)}
	response, err := http.request(client, url, timeout_ms = 10000)
	if err != nil {return nil, .Transport}
	defer delete(response.body)
	if response.status != 200 {return nil, .HTTP}
	return parse_subtitles(string(response.body[:])), .None
}
