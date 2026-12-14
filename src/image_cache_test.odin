#+test
package main

import "./http"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:testing"
import "core:time"
import sdl "vendor:sdl3"

image_cache_fetch_calls: int
image_cache_status: int
image_cache_fixture: []u8

@(private = "file")
avatar_test: struct {
	mutex:      sync.Mutex,
	lookups:    int,
	missing:    int,
	fetches:    int,
	active:     int,
	max_active: int,
}

image_cache_fetch :: proc(_: ^http.Client, _: string) -> (http.Response, http.Error) {
	image_cache_fetch_calls += 1
	bytes := make([dynamic]u8)
	append(&bytes, ..image_cache_fixture)
	return {status = auto_cast image_cache_status, body = bytes}, nil
}

@(private = "file")
test_avatar_fetch :: proc(_: ^http.Client, _: string) -> (http.Response, http.Error) {
	{
		sync.guard(&avatar_test.mutex)
		avatar_test.fetches += 1
	}
	bytes := make([dynamic]u8)
	append(&bytes, ..image_cache_fixture)
	return {status = 200, body = bytes}, nil
}

@(private = "file")
test_avatar_lookup :: proc(_: ^http.Client, id, _: string) -> string {
	{
		sync.guard(&avatar_test.mutex)
		avatar_test.active += 1
		avatar_test.max_active = max(avatar_test.max_active, avatar_test.active)
	}
	time.sleep(5 * time.Millisecond)
	{
		sync.guard(&avatar_test.mutex)
		avatar_test.active -= 1
		if id == "UC-missing" {
			avatar_test.missing += 1
			return ""
		}
		avatar_test.lookups += 1
	}
	return fmt.aprintf("https://images.example/%s", id)
}

@(test)
image_cache_reuses_original_bytes_and_recovers_from_bad_files :: proc(t: ^testing.T) {
	directory, error := os.make_directory_temp("/tmp", "leantube-images-", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {os.remove_all(directory); delete(directory)}
	image_cache_fixture, error = os.read_entire_file("tests/ui/cover.webp", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {delete(image_cache_fixture); image_cache_fixture = nil}
	image_cache_fetch_calls, image_cache_status = 0, 200
	cache := Image_Cache {
		directory     = directory,
		maximum_bytes = 256 * 1024 * 1024,
	}
	source := "https://images.example/avatar?v=1"
	path := image_cache_path(cache, source)
	defer delete(path)
	surface := load_cached_image(cache, nil, source, fetch = image_cache_fetch)
	if !testing.expect(t, surface != nil) {return}
	testing.expect_value(t, surface.w, i32(101))
	sdl.DestroySurface(surface)
	stored, read_error := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_error == nil) {return}
	defer delete(stored)
	testing.expect_value(t, string(stored), string(image_cache_fixture))

	// A new cache value must still work offline and at another display size.
	image_cache_status = 503
	surface = load_cached_image(
		{directory = directory, maximum_bytes = 256 * 1024 * 1024},
		nil,
		source,
		32,
		image_cache_fetch,
	)
	if !testing.expect(t, surface != nil) {return}
	testing.expect_value(t, surface.w, i32(32))
	sdl.DestroySurface(surface)
	testing.expect_value(t, image_cache_fetch_calls, 1)

	if !testing.expect(t, os.write_entire_file(path, "broken image") == nil) {return}
	image_cache_status = 200
	surface = load_cached_image(cache, nil, source, fetch = image_cache_fetch)
	if !testing.expect(t, surface != nil) {return}
	sdl.DestroySurface(surface)
	testing.expect_value(t, image_cache_fetch_calls, 2)

	// HTTP errors with image bodies and invalid 200 bodies must not enter the cache.
	for status in ([]int{404, 200}) {
		image_cache_status = status
		if status == 200 {
			delete(image_cache_fixture)
			image_cache_fixture = transmute([]u8)strings.clone("not an image")
		}
		missing := "https://images.example/missing"
		testing.expect(t, load_cached_image(cache, nil, missing, fetch = image_cache_fetch) == nil)
		missing_path := image_cache_path(cache, missing)
		testing.expect(t, !os.exists(missing_path))
		delete(missing_path)
	}
}

@(test)
cached_card_images_keep_card_order_after_worker_restart_without_network :: proc(t: ^testing.T) {
	if !testing.expect(t, sdl.Init({.EVENTS})) {return}
	defer sdl.Quit()
	directory, error := os.make_directory_temp("/tmp", "leantube-avatars-", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {os.remove_all(directory); delete(directory)}
	saved_directory := auth_directory
	auth_directory = directory
	defer {auth_directory = saved_directory}
	cache_directory := fmt.aprintf("%s/.cache/images", directory)
	defer delete(cache_directory)
	cache_path := strings.clone_to_cstring(cache_directory)
	defer delete(cache_path)
	if !testing.expect(t, sdl.CreateDirectory(cache_path)) {return}
	cache := Image_Cache {
		directory     = cache_directory,
		maximum_bytes = IMAGE_CACHE_BYTES,
	}
	channel :: "UC-avatar-cache-test"
	fixture, read_error := os.read_entire_file("tests/ui/cover.webp", context.allocator)
	if !testing.expect(t, read_error == nil) {return}
	defer delete(fixture)
	image_cache_fixture = fixture
	defer {image_cache_fixture = nil}
	image_cache_fetch_calls, image_cache_status = 0, 200
	surface := load_cached_image(
		cache,
		nil,
		"https://images.example/avatar",
		80,
		image_cache_fetch,
		cache_source = channel,
	)
	if !testing.expect(t, surface != nil) {return}
	sdl.DestroySurface(surface)
	covers := [2]string{"https://images.example/cover-1", "https://images.example/cover-2"}
	for source in covers {
		surface = load_cached_image(cache, nil, source, fetch = image_cache_fetch)
		if !testing.expect(t, surface != nil) {return}
		sdl.DestroySurface(surface)
	}
	testing.expect_value(t, image_cache_fetch_calls, 3)
	// Each loader starts with no URL mappings. Disk hits must not need the network.
	for _ in 0 ..< 2 {
		network_results, _ = chan.create(chan.Chan(Network_Result), 4, context.allocator)
		if !testing.expect(t, start_image_loader()) {return}
		// The workers free these values with the default heap allocator.
		jobs: [4]Image_Request
		heap := runtime.heap_allocator()
		for source, index in covers {
			jobs[index * 2] = {
				source = strings.clone(source, heap),
				index  = index,
				cached = true,
			}
			jobs[index * 2 + 1] = {
				source = strings.clone(channel, heap),
				index  = index,
				target = 80,
				cached = true,
			}
		}
		queue_images(jobs[:], true)
		seen: [2][2]bool
		for _ in 0 ..< 4 {
			result: Network_Result
			ready := false
			started := time.tick_now()
			for !ready && time.tick_since(started) < time.Second {
				result, ready = chan.try_recv(network_results)
				if !ready {time.sleep(time.Millisecond)}
			}
			defer free_network_result(&result)
			if !testing.expect(
				t,
				ready && result.surface != nil,
				"cached images must load without network access",
			) {stop_network(); return}
			avatar := result.kind == .Channel_Avatar
			testing.expect_value(t, result.surface.w, i32(avatar ? 80 : 101))
			seen[result.index][int(avatar)] = true
		}
		testing.expect_value(t, seen, [2][2]bool{{true, true}, {true, true}})
		stop_network()
	}
}

@(test)
image_cache_evicts_oldest_downloads_and_ignores_storage_failure :: proc(t: ^testing.T) {
	directory, error := os.make_directory_temp("/tmp", "leantube-images-", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {os.remove_all(directory); delete(directory)}
	image_cache_fixture, error = os.read_entire_file("tests/ui/cover.webp", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {delete(image_cache_fixture); image_cache_fixture = nil}
	image_cache_fetch_calls, image_cache_status = 0, 200
	cache := Image_Cache {
		directory     = directory,
		maximum_bytes = 2 * i64(len(image_cache_fixture)),
	}
	paths: [3]string
	defer {for path in paths {delete(path)}}
	for i in 0 ..< 3 {
		source := fmt.aprintf("https://images.example/%d", i)
		paths[i] = image_cache_path(cache, source)
		surface := load_cached_image(cache, nil, source, fetch = image_cache_fetch)
		delete(source)
		if !testing.expect(t, surface != nil) {return}
		sdl.DestroySurface(surface)
		stamp := time.unix(i64(i + 1), 0)
		if !testing.expect(t, os.chtimes(paths[i], stamp, stamp) == nil) {return}
	}
	testing.expect(t, !os.exists(paths[0]) && os.exists(paths[1]) && os.exists(paths[2]))
	cache.maximum_bytes /= 2
	testing.expect(t, trim_image_cache(cache))
	testing.expect(t, !os.exists(paths[1]) && os.exists(paths[2]))

	// A file where a cache directory should be must not stop image loading.
	cache.directory = paths[2]
	surface := load_cached_image(
		cache,
		nil,
		"https://images.example/uncached",
		fetch = image_cache_fetch,
	)
	if !testing.expect(t, surface != nil) {return}
	sdl.DestroySurface(surface)
}

@(test)
image_cache_zero_budget_preserves_account_data :: proc(t: ^testing.T) {
	directory, error := os.make_directory_temp("/tmp", "leantube-images-", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {os.remove_all(directory); delete(directory)}
	cache := Image_Cache {
		directory     = directory,
		maximum_bytes = 0,
	}
	image := image_cache_path(cache, "https://images.example/old")
	account := fmt.aprintf("%s/account.json", directory)
	defer {delete(image); delete(account)}
	if !testing.expect(t, os.write_entire_file(image, "old") == nil) {return}
	if !testing.expect(t, os.write_entire_file(account, "preserve me") == nil) {return}
	testing.expect(t, !trim_image_cache(cache, -1))
	testing.expect(t, !trim_image_cache({directory = directory, maximum_bytes = -1}))
	testing.expect(t, os.exists(image))
	testing.expect(t, trim_image_cache(cache))
	testing.expect(t, !os.exists(image))
	testing.expect(t, os.exists(account))
	image_cache_fixture, error = os.read_entire_file("tests/ui/cover.webp", context.allocator)
	if !testing.expect(t, error == nil) {return}
	defer {delete(image_cache_fixture); image_cache_fixture = nil}
	image_cache_fetch_calls, image_cache_status = 0, 200
	surface := load_cached_image(
		cache,
		nil,
		"https://images.example/old",
		fetch = image_cache_fetch,
	)
	if !testing.expect(t, surface != nil) {return}
	sdl.DestroySurface(surface)
	testing.expect(t, !os.exists(image))
	stored, read_error := os.read_entire_file(account, context.allocator)
	defer delete(stored)
	testing.expect(t, read_error == nil)
	testing.expect_value(t, string(stored), "preserve me")
}

@(test)
avatar_lookups_deduplicate_serialize_and_defer_offscreen_cards :: proc(t: ^testing.T) {
	if !testing.expect(t, sdl.Init({.EVENTS})) {return}
	defer sdl.Quit()
	directory, error := os.make_directory_temp(
		"/tmp",
		"leantube-avatar-dedupe-",
		context.allocator,
	)
	if !testing.expect(t, error == nil) {return}
	defer {os.remove_all(directory); delete(directory)}
	saved_directory := auth_directory
	auth_directory = directory
	defer {auth_directory = saved_directory}
	fixture, read_error := os.read_entire_file("tests/ui/cover.webp", context.allocator)
	if !testing.expect(t, read_error == nil) {return}
	defer delete(fixture)
	image_cache_fixture = fixture
	defer {image_cache_fixture = nil}
	{
		sync.guard(&avatar_test.mutex)
		avatar_test.lookups, avatar_test.missing, avatar_test.fetches = 0, 0, 0
		avatar_test.active, avatar_test.max_active = 0, 0
	}

	network_results, _ = chan.create(chan.Chan(Network_Result), 16, context.allocator)
	image_loader.avatar_lookup = test_avatar_lookup
	image_loader.image_fetch = test_avatar_fetch
	if !testing.expect(t, start_image_loader()) {stop_network(); return}
	defer stop_network()

	set_visible_images(0, 6)
	heap := runtime.heap_allocator()
	jobs := [7]Image_Request {
		{source = strings.clone("UC-dup", heap), index = 0, target = 80},
		{source = strings.clone("UC-dup", heap), index = 1, target = 80},
		{source = strings.clone("UC-dup", heap), index = 2, target = 80},
		{source = strings.clone("UC-second", heap), index = 3, target = 80},
		{source = strings.clone("UC-missing", heap), index = 4, target = 80},
		{source = strings.clone("UC-missing", heap), index = 5, target = 80},
		{source = strings.clone("UC-far", heap), index = 30, target = 80},
	}
	queue_images(jobs[:], true)

	got: [4]bool
	started := time.tick_now()
	for !(got[0] && got[1] && got[2] && got[3]) && time.tick_since(started) < 2 * time.Second {
		result, ok := chan.try_recv(network_results)
		if !ok {time.sleep(time.Millisecond); continue}
		defer free_network_result(&result)
		if result.index >= 0 && result.index < 4 {got[result.index] = result.surface != nil}
	}
	for time.tick_since(started) < 2 * time.Second {
		drained := false
		{
			sync.guard(&image_loader.mutex)
			drained = len(image_loader.pending) == 1 && !image_loader.avatar_lookup_active
		}
		if drained {break}
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, got, [4]bool{true, true, true, true})
	{
		sync.guard(&avatar_test.mutex)
		testing.expect_value(t, avatar_test.lookups, 2)
		testing.expect_value(t, avatar_test.missing, 1)
		testing.expect_value(t, avatar_test.fetches, 2)
		testing.expect_value(t, avatar_test.max_active, 1)
	}

	// Scrolling the far card into view unlocks its single deferred lookup.
	set_visible_images(28, 34)
	far_got := false
	started = time.tick_now()
	for !far_got && time.tick_since(started) < 2 * time.Second {
		result, ok := chan.try_recv(network_results)
		if !ok {time.sleep(time.Millisecond); continue}
		defer free_network_result(&result)
		if result.index == 30 && result.surface != nil {far_got = true}
	}
	testing.expect(t, far_got)
	{
		sync.guard(&avatar_test.mutex)
		testing.expect_value(t, avatar_test.lookups, 3)
		testing.expect_value(t, avatar_test.fetches, 3)
	}
}

@(test)
sized_avatar_url_clamps_oversized_google_avatars :: proc(t: ^testing.T) {
	big := "https://yt3.ggpht.com/abc123=s900-c-k-c0x00ffffff-no-rj"
	small, owned := sized_avatar_url(big, 72)
	defer if owned {delete(small)}
	testing.expect(t, owned)
	testing.expect_value(t, small, "https://yt3.ggpht.com/abc123=s240-c-k-c0x00ffffff-no-rj")

	unchanged, owned2 := sized_avatar_url("https://yt3.ggpht.com/abc123=s88-c-k", 72)
	testing.expect(t, !owned2)
	testing.expect_value(t, unchanged, "https://yt3.ggpht.com/abc123=s88-c-k")

	other, owned3 := sized_avatar_url("https://images.example/avatar=s900", 72)
	testing.expect(t, !owned3)
	testing.expect_value(t, other, "https://images.example/avatar=s900")
}
