package playback

import "../http"
import "base:runtime"
import "core:c"
import "core:log"
import "core:sync"
import "core:time"
import curl "vendor:curl"

INITIAL_BLOCK_BYTES :: http.RANGE_INITIAL_BYTES
BLOCK_BYTES :: http.RANGE_VIDEO_BYTES
AUDIO_BLOCK_BYTES :: http.RANGE_AUDIO_BYTES
// Tests shorten the transfer limit so a stalled range fails quickly.
TRANSFER_TIMEOUT_MS :: #config(READER_TRANSFER_TIMEOUT_MS, http.RANGE_TIMEOUT_MS)

Cancel :: struct {
	state:      ^State,
	generation: u32,
	opening:    bool,
}

Http :: struct {
	using reader: http.Range_Reader,
	cancel:       Cancel,
	logger:       log.Logger,
	mode:         string,
	trace:        bool,
	label:        string,
	begun:        time.Tick,
}

cancelled :: proc "contextless" (cancel: ^Cancel) -> bool {
	return(
		sync.atomic_load(&cancel.state.stopped) ||
		(!cancel.opening && cancel.generation != sync.atomic_load(&cancel.state.generation)) \
	)
}

interrupt :: proc "c" (arg: rawptr) -> c.int {
	return c.int(cancelled(cast(^Cancel)arg))
}

@(private = "file")
http_is_cancelled :: proc(arg: rawptr) -> bool {
	return cancelled(cast(^Cancel)arg)
}

@(private = "file")
http_on_attempt :: proc(arg: rawptr, at: i64, valid: bool, result: curl.code) {
	h := cast(^Http)arg
	if h.trace {transport_sample(h, at, valid, result)}
	if !valid && !cancelled(&h.cancel) {
		context.logger = h.logger
		log.warnf(
			"stream %s retry offset=%d curl=%v status=%d proto=%d",
			h.label,
			at,
			result,
			h.cur_status,
			h.protocol,
		)
	}
}

http_fetch :: proc(h: ^Http, at: i64, chunk_override: int = 0) -> bool {
	if !h.configured {
		h.ca_file = "/etc/ssl/certs/ca-certificates.crt"
		h.timeout_ms = TRANSFER_TIMEOUT_MS
		if TRANSFER_TIMEOUT_MS >= 5000 {
			h.low_speed_limit = http.RANGE_LOW_SPEED_LIMIT
			h.low_speed_time = http.RANGE_LOW_SPEED_TIME
		}
		h.max_retries = 1
		h.http3 = h.mode == "curl-auto" || h.mode == "curl-h3"
		h.strict_h3 = h.mode == "curl-h3"
		h.is_cancelled = http_is_cancelled
		h.cancel_user = &h.cancel
		h.on_attempt = http_on_attempt
		h.attempt_user = h
	}
	ok := http.range_fetch(&h.reader, at, chunk_override)
	if h.mode == "curl-auto" && !h.http3 {h.mode = "curl-reuse"}
	return ok
}

http_close :: proc(h: ^Http) {
	http.range_close(&h.reader)
}

http_read :: proc "c" (arg: rawptr, output: [^]u8, size: c.int) -> c.int {
	context = runtime.default_context()
	h := cast(^Http)arg
	if h.logger.procedure != nil {context.logger = h.logger}
	if cancelled(&h.cancel) {return ERROR_EXIT}
	if h.position >= h.total {return ERROR_EOF}
	if h.position < h.base || h.position >= h.base + i64(len(h.bytes)) {
		if !http_fetch(h, h.position) {
			if cancelled(&h.cancel) {return ERROR_EXIT}
			// Some demuxers turn a read error into EOF. Keep the actual failure.
			sync.atomic_store(&h.cancel.state.failure, ERROR_IO)
			return ERROR_IO
		}
	}
	offset := int(h.position - h.base)
	n := min(int(size), len(h.bytes) - offset)
	copy(output[:n], h.bytes[offset:][:n])
	h.position += i64(n)
	return c.int(n)
}

http_seek :: proc "c" (arg: rawptr, offset: i64, whence: c.int) -> i64 {
	h := cast(^Http)arg
	if whence & SEEK_SIZE != 0 {return h.total}
	at := i64(-1)
	switch whence & ~c.int(SEEK_FORCE) {
	case 0:
		at = offset
	case 1:
		at = h.position + offset
	case 2:
		at = h.total + offset
	}
	if at < 0 || at > h.total {return i64(ERROR_ARGUMENT)}
	h.position = at
	return at
}
