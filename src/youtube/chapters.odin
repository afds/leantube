package youtube

import "core:strconv"
import "core:strings"

Chapter :: struct {
	start_ms: f64,
	title:    string,
}

chapters_destroy :: proc(chapters: ^[dynamic]Chapter) {
	for &ch in chapters^ {delete(ch.title)}
	delete(chapters^)
	chapters^ = nil
}

@(private = "file")
parse_timestamp_token :: proc(raw: string) -> (ms: f64, ok: bool) {
	token := strings.trim_space(raw)
	if len(token) >= 4 &&
	   ((token[0] == '(' && token[len(token) - 1] == ')') ||
			   (token[0] == '[' && token[len(token) - 1] == ']')) {
		token = token[1:len(token) - 1]
	}
	if len(token) < 4 || len(token) > 9 {return 0, false}
	rest := token
	count := 0
	total: i64
	for part in strings.split_iterator(&rest, ":") {
		if len(part) == 0 || len(part) > 2 {return 0, false}
		if count > 0 && len(part) != 2 {return 0, false}
		for ch in part {
			if ch < '0' || ch > '9' {return 0, false}
		}
		n, parsed := strconv.parse_i64(part)
		if !parsed || n < 0 {return 0, false}
		if count > 0 && n >= 60 {return 0, false}
		total = total * 60 + n
		count += 1
	}
	if count < 2 || count > 3 {return 0, false}
	return f64(total) * 1000, true
}

@(private = "file")
trim_chapter_title :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	for len(s) > 0 {
		trimmed := s
		for prefix in ([?]string{"-", "–", "—", ":", "|", "•"}) {
			if strings.has_prefix(trimmed, prefix) {
				trimmed = strings.trim_space(trimmed[len(prefix):])
			}
		}
		if len(trimmed) == len(s) {break}
		s = trimmed
	}
	for len(s) > 0 {
		trimmed := s
		for suffix in ([?]string{"-", "–", "—", ":", "|", "•"}) {
			if strings.has_suffix(trimmed, suffix) {
				trimmed = strings.trim_space(trimmed[:len(trimmed) - len(suffix)])
			}
		}
		if len(trimmed) == len(s) {break}
		s = trimmed
	}
	return s
}

// Parse YouTube description timecodes into ordered chapter markers.
// Follows YouTube's chapter rule: starts at 0:00, strictly increasing, at least 2 entries.
parse_chapters :: proc(description: string, duration_ms: f64) -> [dynamic]Chapter {
	if description == "" {return nil}
	out: [dynamic]Chapter
	rest := description
	for line_raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(line_raw)
		if line == "" {continue}
		// Try leading timestamp first: "06:40 - Measuring the ingredients"
		ms: f64
		title: string
		found := false
		if space := strings.index_any(line, " 	"); space > 0 {
			if parsed_ms, ok := parse_timestamp_token(line[:space]); ok {
				ms = parsed_ms
				title = trim_chapter_title(line[space + 1:])
				found = true
			}
		}
		// Fallback: trailing timestamp: "Measuring the ingredients 06:40"
		if !found {
			if space := strings.last_index_any(line, " 	"); space > 0 {
				if parsed_ms, ok := parse_timestamp_token(line[space + 1:]); ok {
					ms = parsed_ms
					title = trim_chapter_title(line[:space])
					found = true
				}
			}
		}
		if !found || title == "" {continue}
		if duration_ms > 0 && ms >= duration_ms {continue}
		if len(out) == 0 {
			if ms != 0 {continue}
		} else if ms <= out[len(out) - 1].start_ms {
			continue
		}
		// Sanitize semicolons once at parse time so timeline rendering never allocates.
		clean_title, replaced := strings.replace_all(title, ";", ",")
		append(&out, Chapter{start_ms = ms, title = replaced ? clean_title : strings.clone(title)})
	}
	if len(out) < 2 {
		chapters_destroy(&out)
		return nil
	}
	return out
}
