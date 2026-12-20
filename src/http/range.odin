#+build !wasi
#+build !linux:android
package http

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import curl "vendor:curl"

// Shared range chunk sizes and stall cutoffs across desktop, Odroid, and webOS.
RANGE_INITIAL_BYTES :: 256 * 1024
RANGE_VIDEO_BYTES :: 2 * 1024 * 1024
RANGE_AUDIO_BYTES :: 256 * 1024
RANGE_TIMEOUT_MS :: 15000
RANGE_LOW_SPEED_LIMIT :: 64 * 1024
RANGE_LOW_SPEED_TIME :: 4
// Fall back from HTTP/3 to TCP if QUIC throughput cannot keep up with HD/4K streams.
RANGE_H3_MIN_SAMPLE_BYTES :: 512 * 1024
RANGE_H3_MIN_BYTES_PER_S :: 1536 * 1024
RANGE_H3_SEVERE_BYTES_PER_S :: 512 * 1024
RANGE_H3_SLOW_CHUNKS :: 2

// Maximum lifetime for a cached 302 redirect target even if Cache-Control allows longer.
MAX_REDIRECT_CACHE_S :: 600

Range_Attempt_Callback :: #type proc(user: rawptr, at: i64, valid: bool, result: curl.code)
Range_Cancel_Callback :: #type proc(user: rawptr) -> bool

// Bounded HTTP byte-range reader over libcurl (HTTP/3 with TCP retry fallback).
// Each fetch fills bytes[] completely before returning so partial or stalled transfers
// never reach the caller and no open socket sits idle between reads.
Range_Reader :: struct {
	handle:                                        ^curl.CURL,
	url:                                           string,
	user_agent:                                    string,
	ca_file:                                       string,
	block:                                         int,
	timeout_ms:                                    c.long,
	low_speed_limit:                               c.long,
	low_speed_time:                                c.long,
	max_retries:                                   int,
	http3:                                         bool,
	strict_h3:                                     bool,
	receive_buffer_request, receive_buffer_actual: c.int,
	is_cancelled:                                  Range_Cancel_Callback,
	cancel_user:                                   rawptr,
	on_attempt:                                    Range_Attempt_Callback,
	attempt_user:                                  rawptr,
	bytes:                                         [dynamic]u8,
	position, base, total, first, last, length:    i64,
	protocol, transfers, connections, retries:     c.long,
	redirect_status:                               c.long,
	// Internal curl configuration and RFC-9110 redirect cache state.
	owns_global:                                   bool,
	configured:                                    bool,
	configured_version:                            c.long,
	active_is_resolved:                            bool,
	active_url_dirty:                              bool,
	resolved_url:                                  string,
	resolved_until:                                time.Tick,
	cur_status:                                    int,
	redirect_hop_count:                            int,
	redirect_cache_ok:                             bool,
	redirect_max_age:                              i64,
	hop_max_age:                                   i64,
	slow_h3_chunks:                                int,
}

parse_content_range :: proc(line: string) -> (first, last, total: i64, ok: bool) {
	text := strings.trim_space(line)
	if !strings.has_prefix(text, "bytes ") {return -1, -1, -1, false}
	text = text[6:]
	dash, slash := strings.index_byte(text, '-'), strings.index_byte(text, '/')
	if dash <= 0 || slash <= dash + 1 {return -1, -1, -1, false}
	a, a_ok := strconv.parse_i64(text[:dash], 10)
	b, b_ok := strconv.parse_i64(text[dash + 1:slash], 10)
	t, t_ok := strconv.parse_i64(text[slash + 1:], 10)
	return a, b, t, a_ok && b_ok && t_ok && a >= 0 && b >= a && t > b
}

// Parse Cache-Control max-age on redirect responses per RFC 9110.
// Returns ok=false if no positive max-age is present or no-store/no-cache forbids caching.
parse_cache_max_age :: proc(line: string) -> (seconds: i64, ok: bool) {
	found := false
	max_age := i64(0)
	rest := line
	for len(rest) > 0 {
		comma := strings.index_byte(rest, ',')
		part := comma >= 0 ? rest[:comma] : rest
		rest = comma >= 0 ? rest[comma + 1:] : ""
		token := strings.trim_space(part)
		if len(token) == 0 {continue}
		if strings.equal_fold(token, "no-store") || strings.equal_fold(token, "no-cache") {
			return 0, false
		}
		if len(token) > 8 && strings.equal_fold(token[:8], "max-age=") {
			val := strings.trim_space(token[8:])
			if len(val) >= 2 && val[0] == '"' && val[len(val) - 1] == '"' {
				val = val[1:len(val) - 1]
			}
			parsed, parsed_ok := strconv.parse_i64(val, 10)
			if !parsed_ok || parsed <= 0 {return 0, false}
			max_age = parsed
			found = true
		}
	}
	return max_age, found
}

@(private = "file")
range_cancelled :: proc(r: ^Range_Reader) -> bool {
	return r.is_cancelled != nil && r.is_cancelled(r.cancel_user)
}

@(private = "file")
range_socket_options :: proc "c" (
	arg: rawptr,
	socket: curl.socket_t,
	purpose: curl.socktype,
) -> c.int {
	if purpose != .IPCXN {return curl.SOCKOPT_OK}
	r := cast(^Range_Reader)arg
	if r.receive_buffer_request <= 0 {return curl.SOCKOPT_OK}
	length := posix.socklen_t(size_of(c.int))
	if posix.setsockopt(
		   posix.FD(socket),
		   posix.SOL_SOCKET,
		   .RCVBUF,
		   &r.receive_buffer_request,
		   length,
	   ) !=
	   .OK {return curl.SOCKOPT_ERROR}
	if posix.getsockopt(
		   posix.FD(socket),
		   posix.SOL_SOCKET,
		   .RCVBUF,
		   &r.receive_buffer_actual,
		   &length,
	   ) !=
	   .OK {return curl.SOCKOPT_ERROR}
	return curl.SOCKOPT_OK
}

@(private = "package")
range_write :: proc "c" (data: rawptr, size, count: c.size_t, arg: rawptr) -> c.size_t {
	context = runtime.default_context()
	r := cast(^Range_Reader)arg
	if range_cancelled(r) {return 0}
	if size != 0 && count > c.size_t(r.block) / size {return 0}
	n := int(size * count)
	if n > r.block - len(r.bytes) {return 0}
	written, err := append(&r.bytes, ..(cast([^]u8)data)[:n])
	return err == nil ? c.size_t(written) : 0
}

@(private = "package")
range_header :: proc "c" (data: rawptr, size, count: c.size_t, arg: rawptr) -> c.size_t {
	context = runtime.default_context()
	r := cast(^Range_Reader)arg
	if range_cancelled(r) {return 0}
	n := int(size * count)
	line := string((cast([^]u8)data)[:n])
	if strings.has_prefix(line, "HTTP/") {
		// Finalize freshness of any preceding redirect hop before starting the next response.
		if r.cur_status >= 300 && r.cur_status < 400 {
			if r.hop_max_age <= 0 {
				r.redirect_cache_ok = false
			} else if r.redirect_max_age == 0 || r.hop_max_age < r.redirect_max_age {
				r.redirect_max_age = r.hop_max_age
			}
		}
		clear(&r.bytes)
		r.first, r.last, r.length = -1, -1, -1
		r.cur_status = 0
		r.hop_max_age = 0
		space := strings.index_byte(line, ' ')
		if space >= 0 && space + 4 <= len(line) {
			if status, ok := strconv.parse_int(line[space + 1:space + 4]); ok {
				r.cur_status = status
				if status >= 300 && status < 400 {
					r.redirect_status = c.long(status)
					r.redirect_hop_count += 1
					if r.redirect_hop_count == 1 {
						r.redirect_cache_ok = true
						r.redirect_max_age = 0
					}
				}
			}
		}
		return c.size_t(n)
	}
	if r.cur_status >= 300 &&
	   r.cur_status < 400 &&
	   len(line) > 14 &&
	   strings.equal_fold(line[:14], "Cache-Control:") {
		if max_age, ok := parse_cache_max_age(line[14:]); ok {
			r.hop_max_age = max_age
		} else {
			r.redirect_cache_ok = false
		}
		return c.size_t(n)
	}
	if len(line) > 14 && strings.equal_fold(line[:14], "Content-Range:") {
		if first, last, total, ok := parse_content_range(line[14:]); ok {
			r.first, r.last, r.length = first, last, total
		}
	}
	return c.size_t(n)
}

@(private = "file")
range_progress :: proc "c" (
	arg: rawptr,
	_: curl.off_t,
	_: curl.off_t,
	_: curl.off_t,
	_: curl.off_t,
) -> c.int {
	context = runtime.default_context()
	return c.int(range_cancelled(cast(^Range_Reader)arg))
}

@(private = "file")
range_want_version :: proc(r: ^Range_Reader) -> c.long {
	if r.strict_h3 {return c.long(curl.HTTP_VERSION_3ONLY)}
	if r.http3 {return c.long(curl.HTTP_VERSION_3)}
	return c.long(curl.HTTP_VERSION_1_1)
}

@(private = "file")
range_configure :: proc(r: ^Range_Reader, target_url: string) -> curl.code {
	if r.handle == nil {return .E_FAILED_INIT}
	target := strings.clone_to_cstring(target_url)
	defer delete(target)
	ua := strings.clone_to_cstring(r.user_agent != "" ? r.user_agent : "leantube")
	defer delete(ua)
	version := range_want_version(r)
	protocols := cstring(strings.has_prefix(r.url, "http://") ? "http,https" : "https")
	timeout := r.timeout_ms > 0 ? r.timeout_ms : RANGE_TIMEOUT_MS

	curl.easy_reset(r.handle)
	curl.easy_setopt(r.handle, .URL, target) or_return
	if err := curl.easy_setopt(r.handle, .HTTP_VERSION, version); err != .E_OK {
		if r.http3 && !r.strict_h3 {
			r.http3 = false
			version = c.long(curl.HTTP_VERSION_1_1)
			curl.easy_setopt(r.handle, .HTTP_VERSION, version) or_return
		} else {
			return err
		}
	}
	curl.easy_setopt(r.handle, .PROTOCOLS_STR, protocols) or_return
	curl.easy_setopt(r.handle, .FOLLOWLOCATION, c.long(1)) or_return
	curl.easy_setopt(r.handle, .MAXREDIRS, c.long(5)) or_return
	curl.easy_setopt(r.handle, .REDIR_PROTOCOLS_STR, protocols) or_return
	curl.easy_setopt(r.handle, .SSL_VERIFYPEER, c.long(1)) or_return
	curl.easy_setopt(r.handle, .SSL_VERIFYHOST, c.long(2)) or_return
	if r.owns_global && curl_share != nil {_ = curl.easy_setopt(r.handle, .SHARE, curl_share)}
	_ = curl.easy_setopt(r.handle, .CA_CACHE_TIMEOUT, CA_CACHE_TIMEOUT_S)
	if r.ca_file != "" {
		ca := strings.clone_to_cstring(r.ca_file)
		defer delete(ca)
		curl.easy_setopt(r.handle, .CAINFO, ca) or_return
	}
	curl.easy_setopt(r.handle, .USERAGENT, ua) or_return
	curl.easy_setopt(r.handle, .NOSIGNAL, c.long(1)) or_return
	if r.receive_buffer_request > 0 {
		curl.easy_setopt(r.handle, .SOCKOPTFUNCTION, range_socket_options) or_return
		curl.easy_setopt(r.handle, .SOCKOPTDATA, rawptr(r)) or_return
	}
	curl.easy_setopt(r.handle, .CONNECTTIMEOUT_MS, c.long(5000)) or_return
	curl.easy_setopt(r.handle, .TIMEOUT_MS, timeout) or_return
	if r.low_speed_limit > 0 && r.low_speed_time > 0 {
		curl.easy_setopt(r.handle, .LOW_SPEED_LIMIT, r.low_speed_limit) or_return
		curl.easy_setopt(r.handle, .LOW_SPEED_TIME, r.low_speed_time) or_return
	}
	curl.easy_setopt(r.handle, .ACCEPT_ENCODING, cstring("identity")) or_return
	curl.easy_setopt(r.handle, .WRITEFUNCTION, range_write) or_return
	curl.easy_setopt(r.handle, .WRITEDATA, rawptr(r)) or_return
	curl.easy_setopt(r.handle, .HEADERFUNCTION, range_header) or_return
	curl.easy_setopt(r.handle, .HEADERDATA, rawptr(r)) or_return
	curl.easy_setopt(r.handle, .NOPROGRESS, c.long(0)) or_return
	curl.easy_setopt(r.handle, .XFERINFOFUNCTION, range_progress) or_return
	curl.easy_setopt(r.handle, .XFERINFODATA, rawptr(r)) or_return

	r.configured = true
	r.configured_version = version
	r.active_url_dirty = false
	return .E_OK
}

@(private = "file")
range_clear_redirect :: proc(r: ^Range_Reader) {
	delete(r.resolved_url)
	r.resolved_url = ""
	r.resolved_until = {}
	r.active_url_dirty = true
}

@(private = "file")
range_prepare :: proc(
	r: ^Range_Reader,
	target_url: string,
	using_resolved: bool,
	at, end: i64,
	fresh: bool,
) -> curl.code {
	if r.handle == nil {return .E_FAILED_INIT}
	want_version := range_want_version(r)
	if !r.configured || r.configured_version != want_version {
		range_configure(r, target_url) or_return
		r.active_is_resolved = using_resolved
	} else if r.active_url_dirty || r.active_is_resolved != using_resolved {
		target := strings.clone_to_cstring(target_url)
		defer delete(target)
		curl.easy_setopt(r.handle, .URL, target) or_return
		r.active_is_resolved = using_resolved
		r.active_url_dirty = false
	}
	buf: [48]u8
	range_hdr := cstring(raw_data(fmt.bprintf(buf[:len(buf) - 1], "%d-%d", at, end)))
	clear(&r.bytes)
	r.first, r.last, r.length = -1, -1, -1
	r.redirect_status = 0
	r.cur_status = 0
	r.redirect_hop_count = 0
	r.redirect_cache_ok = false
	r.redirect_max_age = 0
	r.hop_max_age = 0
	curl.easy_setopt(r.handle, .RANGE, range_hdr) or_return
	curl.easy_setopt(r.handle, .FRESH_CONNECT, c.long(fresh ? 1 : 0)) or_return
	return .E_OK
}

@(private = "package")
range_valid_response :: proc(r: ^Range_Reader, at, end: i64, status: c.long) -> bool {
	return(
		status == 206 &&
		r.first == at &&
		r.length > at &&
		r.last == min(end, r.length - 1) &&
		i64(len(r.bytes)) == r.last - at + 1 &&
		(r.total < 0 || r.total == r.length) \
	)
}

@(private = "package")
range_should_fallback_tcp :: proc(r: ^Range_Reader, code: curl.code, retries_left: int) -> bool {
	if r.strict_h3 || !r.http3 {return false}
	return code != .E_OK || retries_left == 1
}

@(private = "package")
range_check_h3_throughput :: proc(r: ^Range_Reader, bytes: int, elapsed: time.Duration) {
	if r.strict_h3 || !r.http3 || r.protocol != curl.HTTP_VERSION_3 {return}
	if bytes < RANGE_H3_MIN_SAMPLE_BYTES {return}
	elapsed_ms := max(i64(elapsed / time.Millisecond), 1)
	bytes_per_s := i64(bytes) * 1000 / elapsed_ms
	if bytes_per_s >= RANGE_H3_MIN_BYTES_PER_S {
		r.slow_h3_chunks = 0
		return
	}
	r.slow_h3_chunks += 1
	if bytes_per_s < RANGE_H3_SEVERE_BYTES_PER_S || r.slow_h3_chunks >= RANGE_H3_SLOW_CHUNKS {
		r.http3 = false
		r.slow_h3_chunks = 0
		range_clear_redirect(r)
		log.warnf("reader: slow HTTP/3 (%d KiB/s), falling back to TCP", bytes_per_s / 1024)
	}
}

@(private = "file")
range_retryable :: proc(code: curl.code, status: c.long) -> bool {
	return(
		code == .E_RECV_ERROR ||
		code == .E_PARTIAL_FILE ||
		code == .E_OPERATION_TIMEDOUT ||
		code == .E_HTTP3 ||
		code == .E_QUIC_CONNECT_ERROR ||
		code == .E_GOT_NOTHING ||
		(code == .E_OK &&
				(status == 429 ||
						status == 500 ||
						status == 502 ||
						status == 503 ||
						status == 504)) \
	)
}

@(private = "file")
range_cache_effective_url :: proc(r: ^Range_Reader) {
	if r.redirect_hop_count == 0 || !r.redirect_cache_ok || r.redirect_max_age <= 0 {return}
	eff: cstring
	if curl.easy_getinfo(r.handle, .EFFECTIVE_URL, &eff) != .E_OK || eff == nil {return}
	eff_str := string(eff)
	if eff_str == "" || eff_str == r.url {return}
	if strings.has_prefix(r.url, "https://") && !strings.has_prefix(eff_str, "https://") {return}
	ttl := min(r.redirect_max_age, MAX_REDIRECT_CACHE_S)
	delete(r.resolved_url)
	r.resolved_url = strings.clone(eff_str)
	r.resolved_until = time.tick_add(time.tick_now(), time.Duration(ttl) * time.Second)
	r.active_url_dirty = true
}

range_fetch :: proc(r: ^Range_Reader, at: i64, chunk_override: int = 0) -> bool {
	chunk := chunk_override > 0 ? chunk_override : r.block
	if chunk <= 0 {return false}
	end := at + i64(chunk) - 1
	if r.total >= 0 {end = min(end, r.total - 1)}
	if end < at {clear(&r.bytes); r.base = at; return true}

	retries_left := max(r.max_retries, 0)
	fresh := false
	for {
		if range_cancelled(r) {return false}
		if r.resolved_url != "" && time.tick_now()._nsec >= r.resolved_until._nsec {
			range_clear_redirect(r)
		}
		using_resolved := r.resolved_url != ""
		target_url := using_resolved ? r.resolved_url : r.url
		if range_prepare(r, target_url, using_resolved, at, end, fresh) != .E_OK {return false}

		fetch_start := time.tick_now()
		result := curl.easy_perform(r.handle)
		fetch_elapsed := time.tick_since(fetch_start)
		status, protocol, connections: c.long
		_ = curl.easy_getinfo(r.handle, .RESPONSE_CODE, &status)
		_ = curl.easy_getinfo(r.handle, .HTTP_VERSION, &protocol)
		_ = curl.easy_getinfo(r.handle, .NUM_CONNECTS, &connections)
		r.transfers += 1
		r.connections += connections
		if protocol != 0 {r.protocol = protocol}

		valid :=
			result == .E_OK &&
			(!r.strict_h3 || protocol == curl.HTTP_VERSION_3) &&
			range_valid_response(r, at, end, status)
		if r.on_attempt != nil {r.on_attempt(r.attempt_user, at, valid, result)}

		if valid {
			r.total = r.length
			r.base = at
			range_cache_effective_url(r)
			if fetch_elapsed >= 1500 * time.Millisecond {
				log.warnf(
					"reader: slow range offset=%d bytes=%d ms=%d proto=%d retries=%d",
					at,
					len(r.bytes),
					i64(fetch_elapsed / time.Millisecond),
					r.protocol,
					r.retries,
				)
			}
			range_check_h3_throughput(r, len(r.bytes), fetch_elapsed)
			return true
		}

		clear(&r.bytes)
		if range_cancelled(r) {return false}
		if using_resolved {
			// A cached redirect target may have expired or rotated; retry once against origin.
			range_clear_redirect(r)
			continue
		}
		if retries_left <= 0 || !range_retryable(result, status) {
			log.errorf(
				"reader curl=%d status=%d offset=%d first=%d last=%d total=%d bytes=%d",
				result,
				status,
				at,
				r.first,
				r.last,
				r.length,
				len(r.bytes),
			)
			return false
		}
		fallback_tcp := range_should_fallback_tcp(r, result, retries_left)
		log.warnf(
			"reader retry curl=%d status=%d offset=%d proto=%d fallback_tcp=%v",
			result,
			status,
			at,
			protocol,
			fallback_tcp,
		)
		retries_left -= 1
		r.retries += 1
		fresh = true
		if fallback_tcp {r.http3 = false}
	}
}

// Open a libcurl handle backed by the shared DNS and TLS session cache.
range_open_handle :: proc(r: ^Range_Reader) -> bool {
	if retain_curl_global() != .E_OK {return false}
	handle := curl.easy_init()
	if handle == nil {release_curl_global(); return false}
	r.handle = handle
	r.owns_global = true
	return true
}

range_close :: proc(r: ^Range_Reader) {
	if r.handle != nil {curl.easy_cleanup(r.handle); r.handle = nil}
	if r.owns_global {release_curl_global()}
	delete(r.url)
	delete(r.resolved_url)
	delete(r.bytes)
	r^ = {}
}
