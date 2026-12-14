package main

import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
rotating_log_buffers_info_flushes_warn_and_rotates :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "leantube-log-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer _ = os.remove_all(dir)

	path, _ := filepath.join({dir, "leantube.log"}, context.temp_allocator)
	backup := strings.concatenate({path, ".1"}, context.temp_allocator)

	sink: Rotating_Log
	logger := rotating_log_init(&sink, path, 160, false, .Info)
	defer rotating_log_close(&sink)

	context.logger = logger
	log.info("buffered info line")
	// Info stays in RAM buffer until interval, warning, or close.
	if data, read_err := os.read_entire_file(path, context.temp_allocator);
	   testing.expect(t, read_err == nil) {
		testing.expect_value(t, len(data), 0)
	}

	// Warning flushes immediately (including the buffered info line).
	log.warn("stall detected")
	if data, read_err := os.read_entire_file(path, context.temp_allocator);
	   testing.expect(t, read_err == nil) {
		txt := string(data)
		testing.expect(t, strings.contains(txt, "[INFO ] buffered info line"))
		testing.expect(t, strings.contains(txt, "[WARN ] stall detected"))
	}

	// Exceeding max_bytes rotates current file to .1 and bounds active file size.
	for i in 0 ..< 6 {
		log.warnf("rotation entry %d with padding payload", i)
	}
	testing.expect(t, os.exists(backup))
	if data, read_err := os.read_entire_file(path, context.temp_allocator);
	   testing.expect(t, read_err == nil) {
		testing.expect(t, len(data) > 0 && i64(len(data)) <= 160)
	}
}
