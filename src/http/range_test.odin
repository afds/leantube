#+build !wasi
#+build !linux:android
#+test
package http

import "core:c"
import "core:testing"
import "core:time"
import curl "vendor:curl"

@(test)
range_response_must_match_requested_bytes :: proc(t: ^testing.T) {
	first, last, total, ok := parse_content_range(" bytes 10-19/100\r\n")
	testing.expect(t, ok && first == 10 && last == 19 && total == 100)
	for text in ([]string{"bytes */100", "bytes -1-19/100", "bytes 20-19/100", "bytes 10-100/100", "bytes 10-x/100"}) {
		_, _, _, valid := parse_content_range(text)
		testing.expect(t, !valid)
	}
	r := Range_Reader {
		bytes  = make([dynamic]u8, 10),
		first  = 10,
		last   = 19,
		length = 100,
		total  = -1,
	}
	defer delete(r.bytes)
	testing.expect(t, range_valid_response(&r, 10, 19, 206))
	testing.expect(t, !range_valid_response(&r, 10, 19, 200))
	testing.expect(t, !range_valid_response(&r, 9, 19, 206))
	r.total = 101
	testing.expect(t, !range_valid_response(&r, 10, 19, 206))
	r.total = 100
	resize(&r.bytes, 9)
	testing.expect(t, !range_valid_response(&r, 10, 19, 206))
}

@(test)
http_body_is_bounded_and_redirect_headers_reset_response :: proc(t: ^testing.T) {
	r := Range_Reader {
		block  = 4,
		first  = 0,
		last   = 3,
		length = 20,
	}
	defer delete(r.bytes)
	bytes := [5]u8{1, 2, 3, 4, 5}
	testing.expect_value(t, range_write(raw_data(bytes[:]), 1, 4, &r), c.size_t(4))
	testing.expect_value(t, range_write(raw_data(bytes[:]), 1, 1, &r), c.size_t(0))
	testing.expect_value(t, len(r.bytes), 4)
	line := "HTTP/1.1 206 Partial Content\r\n"
	range_header(raw_data(line), 1, c.size_t(len(line)), &r)
	testing.expect(t, len(r.bytes) == 0 && r.first == -1 && r.last == -1 && r.length == -1)
}

@(test)
parse_cache_max_age_respects_rfc9110 :: proc(t: ^testing.T) {
	secs, ok := parse_cache_max_age(" private, max-age=900\r\n")
	testing.expect(t, ok)
	testing.expect_value(t, secs, i64(900))

	secs, ok = parse_cache_max_age("max-age=\"120\", must-revalidate")
	testing.expect(t, ok)
	testing.expect_value(t, secs, i64(120))

	_, ok = parse_cache_max_age("private, no-store, max-age=900")
	testing.expect(t, !ok)
	_, ok = parse_cache_max_age("no-cache, max-age=900")
	testing.expect(t, !ok)
	_, ok = parse_cache_max_age("private, max-age=0")
	testing.expect(t, !ok)
	_, ok = parse_cache_max_age("private")
	testing.expect(t, !ok)
}

@(test)
range_tcp_fallback_policy :: proc(t: ^testing.T) {
	r := Range_Reader {
		http3    = true,
		protocol = curl.HTTP_VERSION_3,
	}
	defer delete(r.resolved_url)
	// Transport errors fall back immediately; HTTP 5xx/429 falls back only on last retry.
	testing.expect(t, range_should_fallback_tcp(&r, .E_OPERATION_TIMEDOUT, 2))
	testing.expect(t, !range_should_fallback_tcp(&r, .E_OK, 2))
	testing.expect(t, range_should_fallback_tcp(&r, .E_OK, 1))
	// One slow chunk resets after a fast chunk; two consecutive slow chunks switch to TCP.
	range_check_h3_throughput(&r, 1024 * 1024, 4 * time.Second)
	range_check_h3_throughput(&r, 1024 * 1024, 500 * time.Millisecond)
	range_check_h3_throughput(&r, 1024 * 1024, 4 * time.Second)
	testing.expect(t, r.http3)
	range_check_h3_throughput(&r, 1024 * 1024, 4 * time.Second)
	testing.expect(t, !r.http3)
	// Severe throttling (< 128 KiB/s) switches on a single chunk.
	r.http3 = true
	range_check_h3_throughput(&r, 1024 * 1024, 10 * time.Second)
	testing.expect(t, !r.http3)
	// Strict H3 never falls back on errors or throttling.
	r.http3, r.strict_h3 = true, true
	testing.expect(t, !range_should_fallback_tcp(&r, .E_HTTP3, 1))
	range_check_h3_throughput(&r, 1024 * 1024, 10 * time.Second)
	testing.expect(t, r.http3)
}
