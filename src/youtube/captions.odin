package youtube

import "../http"
import "core:encoding/json"
import "core:math"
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

// BBC broadcast subtitles target two 37-character lines and 180 words per
// minute. Netflix permits a 42-character outer line bound, cue durations from
// 5/6 second through 7 seconds, and ~0.5s hold after dialogue ends.
@(private = "file")
SUBTITLE_TARGET_LINE_CHARS :: 37
@(private = "file")
SUBTITLE_MAX_CUE_CHARS :: 2 * SUBTITLE_TARGET_LINE_CHARS
@(private = "file")
SUBTITLE_MAX_CUE_DURATION_MS :: 7000.0
@(private = "file")
SUBTITLE_MIN_CUE_DURATION_MS :: 834.0
@(private = "file")
SUBTITLE_PAUSE_BOUNDARY_MS :: 800.0
@(private = "file")
SUBTITLE_WORDS_PER_MINUTE :: 180.0
@(private = "file")
SUBTITLE_END_HOLD_MS :: 500.0
@(private = "file")
SUBTITLE_WORD_SPEECH_MS :: 400.0

@(private = "file")
Subtitle_Word :: struct {
	text:     string,
	runes:    int,
	attaches: bool,
	start_ms: f64,
	end_ms:   f64,
}

@(private = "file")
attaches_to_previous :: proc(word: string) -> bool {
	r, _ := utf8.decode_rune_in_string(word)
	switch r {
	case '.',
	     ',',
	     '!',
	     '?',
	     ';',
	     ':',
	     '%',
	     ')',
	     ']',
	     '}',
	     '”',
	     '’',
	     '。',
	     '，',
	     '！',
	     '？',
	     '；',
	     '：',
	     '）',
	     '】',
	     '》':
		return true
	}
	return false
}

@(private = "file")
is_title_abbreviation :: proc(word: string) -> bool {
	if len(word) < 3 || len(word) > 5 || word[len(word) - 1] != '.' {return false}
	buf: [5]u8
	for i in 0 ..< len(word) {
		ch := word[i]
		buf[i] = ch >= 'A' && ch <= 'Z' ? ch + ('a' - 'A') : ch
	}
	switch string(buf[:len(word)]) {
	case "capt.",
	     "cmdr.",
	     "col.",
	     "dr.",
	     "gen.",
	     "gov.",
	     "lt.",
	     "mr.",
	     "mrs.",
	     "ms.",
	     "prof.",
	     "rep.",
	     "rev.",
	     "sen.",
	     "sgt.":
		return true
	}
	return false
}

@(private = "file")
sentence_end :: proc(word: string) -> bool {
	r, _ := utf8.decode_last_rune_in_string(word)
	switch r {
	case '.', '!', '?', '…', '。', '！', '？':
		return !is_title_abbreviation(word)
	}
	return false
}

@(private = "file")
clause_end :: proc(word: string) -> bool {
	r, _ := utf8.decode_last_rune_in_string(word)
	switch r {
	case ',', ';', ':', '—', '–', '，', '；', '：':
		return true
	}
	return false
}

@(private = "file")
write_joined_words :: proc(b: ^strings.Builder, words: []Subtitle_Word, begin, end: int) {
	for i in begin ..< end {
		if i > begin && !words[i].attaches {strings.write_byte(b, ' ')}
		strings.write_string(b, words[i].text)
	}
}

@(private = "file")
format_subtitle_lines :: proc(words: []Subtitle_Word, begin, end: int) -> string {
	total_chars, total_bytes := 0, 0
	for i in begin ..< end {
		if i > begin && !words[i].attaches {
			total_chars += 1
			total_bytes += 1
		}
		total_chars += words[i].runes
		total_bytes += len(words[i].text)
	}
	b := strings.builder_make(0, total_bytes + 1)
	if end - begin <= 1 || total_chars <= SUBTITLE_TARGET_LINE_CHARS {
		write_joined_words(&b, words, begin, end)
		return strings.to_string(b)
	}

	best_break := begin + 1
	best_punctuation := false
	best_overflow := max(int)
	best_imbalance := max(int)
	left_len := 0
	for split in begin + 1 ..< end {
		prev := words[split - 1]
		if split - 1 > begin && !prev.attaches {left_len += 1}
		left_len += prev.runes
		sep := words[split].attaches ? 0 : 1
		right_len := total_chars - left_len - sep
		overflow :=
			max(0, left_len - SUBTITLE_TARGET_LINE_CHARS) +
			max(0, right_len - SUBTITLE_TARGET_LINE_CHARS)
		punctuation := sentence_end(prev.text) || clause_end(prev.text)
		imbalance := abs(left_len - right_len)
		if overflow < best_overflow ||
		   (overflow == best_overflow && punctuation && !best_punctuation) ||
		   (overflow == best_overflow &&
				   punctuation == best_punctuation &&
				   imbalance < best_imbalance) {
			best_break = split
			best_punctuation = punctuation
			best_overflow = overflow
			best_imbalance = imbalance
		}
	}
	write_joined_words(&b, words, begin, best_break)
	strings.write_byte(&b, '\n')
	write_joined_words(&b, words, best_break, end)
	return strings.to_string(b)
}

@(private = "file")
has_minimum_display_time :: proc(words: []Subtitle_Word, begin, end: int) -> bool {
	cue_start := max(f64(0), words[begin].start_ms)
	available_end :=
		end < len(words) ? words[end].start_ms : words[end - 1].end_ms + SUBTITLE_END_HOLD_MS
	return available_end - cue_start >= SUBTITLE_MIN_CUE_DURATION_MS
}

@(private = "file")
make_word_cues :: proc(words: []Subtitle_Word) -> [dynamic]Subtitle_Cue {
	if len(words) == 0 {return nil}
	cues: [dynamic]Subtitle_Cue

	for begin := 0; begin < len(words); {
		end := begin + 1
		last_clause := begin
		has_clause := false
		cue_chars := 0
		for ; end <= len(words); end += 1 {
			current := end - 1
			added := words[current].runes + (end > begin + 1 && !words[current].attaches ? 1 : 0)
			if end > begin + 1 {
				pause :=
					words[current].start_ms - words[current - 1].end_ms >
					SUBTITLE_PAUSE_BOUNDARY_MS
				too_long :=
					words[current].end_ms - words[begin].start_ms > SUBTITLE_MAX_CUE_DURATION_MS
				too_many_chars := cue_chars + added > SUBTITLE_MAX_CUE_CHARS
				if pause || too_long || too_many_chars {
					end -= 1
					if !pause && has_clause {end = last_clause}
					break
				}
			}
			cue_chars += added
			if clause_end(words[current].text) {
				last_clause = end
				has_clause = true
			}
			if sentence_end(words[current].text) && has_minimum_display_time(words, begin, end) {
				break
			}
		}
		end = clamp(end, begin + 1, len(words))
		start_ms := max(f64(0), words[begin].start_ms)
		raw_end := min(words[end - 1].end_ms, start_ms + SUBTITLE_MAX_CUE_DURATION_MS)
		readable_ms := max(
			SUBTITLE_MIN_CUE_DURATION_MS,
			math.ceil(f64(end - begin) * 60000.0 / SUBTITLE_WORDS_PER_MINUTE),
		)
		end_ms := min(
			max(raw_end + SUBTITLE_END_HOLD_MS, start_ms + readable_ms),
			start_ms + SUBTITLE_MAX_CUE_DURATION_MS,
		)
		append(
			&cues,
			Subtitle_Cue {
				start_ms = start_ms,
				end_ms = end_ms,
				text = format_subtitle_lines(words, begin, end),
			},
		)
		begin = end
	}

	for &cue, i in cues {
		if i + 1 < len(cues) {cue.end_ms = min(cue.end_ms, cues[i + 1].start_ms)}
		if cue.end_ms <= cue.start_ms {cue.end_ms = cue.start_ms + 1}
	}
	return cues
}

@(private = "file")
append_subtitle_words :: proc(
	words: ^[dynamic]Subtitle_Word,
	raw: string,
	start_ms, event_end: f64,
) {
	i := 0
	for i < len(raw) {
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\n' || raw[i] == '\r') {
			i += 1
		}
		if i >= len(raw) {break}
		start := i
		for i < len(raw) && raw[i] != ' ' && raw[i] != '\t' && raw[i] != '\n' && raw[i] != '\r' {
			i += 1
		}
		tok := raw[start:i]
		append(
			words,
			Subtitle_Word {
				text = tok,
				runes = utf8.rune_count_in_string(tok),
				attaches = attaches_to_previous(tok),
				start_ms = start_ms,
				end_ms = event_end,
			},
		)
	}
}

// Balance single-line manual captions longer than the broadcast line target while
// preserving author-placed line breaks and cue timings.
@(private = "file")
balance_single_line_cue :: proc(text: string) -> string {
	if strings.index_byte(text, '\n') >= 0 ||
	   utf8.rune_count_in_string(text) <= SUBTITLE_TARGET_LINE_CHARS {
		return text
	}
	words: [dynamic]Subtitle_Word
	defer delete(words)
	append_subtitle_words(&words, text, 0, 0)
	if len(words) <= 1 {return text}
	formatted := format_subtitle_lines(words[:], 0, len(words))
	delete(text)
	return formatted
}

@(private = "file")
finalize_cues :: proc(cues: ^[dynamic]Subtitle_Cue) {
	if len(cues^) == 0 {return}
	slice.stable_sort_by(cues^[:], proc(a, b: Subtitle_Cue) -> bool {
		return a.start_ms < b.start_ms
	})
	for i in 0 ..< len(cues^) {
		cues^[i].text = balance_single_line_cue(cues^[i].text)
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

	has_word_offsets := false
	scan: for ev in events {
		segs, has_segs := field(ev, "segs").(json.Array)
		if !has_segs {continue}
		for seg in segs {
			if offset, has_off := numeric(field(seg, "tOffsetMs")); has_off && offset > 0 {
				has_word_offsets = true
				break scan
			}
		}
	}

	if has_word_offsets {
		words: [dynamic]Subtitle_Word
		defer delete(words)
		for ev in events {
			start_ms, has_start := numeric(field(ev, "tStartMs"))
			if !has_start || start_ms < 0 {continue}
			dur_ms, _ := numeric(field(ev, "dDurationMs"))
			event_end := dur_ms > 0 ? start_ms + dur_ms : start_ms
			segs, has_segs := field(ev, "segs").(json.Array)
			if !has_segs || len(segs) == 0 {continue}
			for seg in segs {
				utf, uok := field(seg, "utf8").(json.String)
				if !uok || len(utf) == 0 {continue}
				offset_ms, _ := numeric(field(seg, "tOffsetMs"))
				append_subtitle_words(
					&words,
					string(utf),
					start_ms + max(f64(0), offset_ms),
					event_end,
				)
			}
		}
		if len(words) == 0 {return nil}
		slice.stable_sort_by(words[:], proc(a, b: Subtitle_Word) -> bool {
			return a.start_ms < b.start_ms
		})
		for &word, i in words {
			bound :=
				i + 1 < len(words) && words[i + 1].start_ms > word.start_ms ? words[i + 1].start_ms : word.end_ms
			speech_end := word.start_ms + SUBTITLE_WORD_SPEECH_MS
			word.end_ms = bound > word.start_ms ? min(bound, speech_end) : speech_end
		}
		return make_word_cues(words[:])
	}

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
