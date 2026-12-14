#+build !wasi
package main

import "./http"
import yt "./youtube"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:thread"
import sdl "vendor:sdl3"

// Image downloads run beside the main network worker, so a slow API request
// or one slow image does not hold back the covers on screen. On the B9, four
// workers filled fast-scrolled rows about 6 times sooner than one, for about
// 30 MB more memory. Six were faster again, with slower frames during uploads.
IMAGE_WORKERS :: 4
// Resolve uncached channel avatar URLs only near the viewport to avoid API bursts.
AVATAR_LOOKUP_MARGIN :: 6

Image_Loader :: struct {
	mutex:                sync.Mutex,
	changed:              sync.Cond,
	pending:              [dynamic]Image_Request,
	// Card indexes on screen, written by the UI thread after each layout.
	visible:              [2]int,
	cache:                Image_Cache,
	// Channel ID to avatar URL (empty string marks a checked channel with no avatar).
	avatars:              map[string]string,
	avatar_lookup_active: bool,
	avatar_lookup:        type_of(yt.channel_avatar),
	image_fetch:          type_of(yt.fetch_thumbnail),
	visitor:              string,
	stopping:             bool,
	threads:              [IMAGE_WORKERS]^thread.Thread,
	directory:            string,
}
image_loader: Image_Loader
image_abort: bool
cache_directory: string

start_image_loader :: proc() -> bool {
	sync.atomic_store(&image_abort, false)
	if cache_directory != "" {
		image_loader.directory = strings.clone(cache_directory)
	} else {
		directory := auth_directory != "" ? auth_directory : app_directory
		image_loader.directory = fmt.aprintf("%s/.cache/images", directory)
	}
	image_loader.cache = {
		directory     = image_loader.directory,
		maximum_bytes = IMAGE_CACHE_BYTES,
	}
	path := strings.clone_to_cstring(image_loader.directory)
	defer delete(path)
	if !sdl.CreateDirectory(path) || !trim_image_cache(image_loader.cache) {
		log.warn("image cache is unavailable")
	}
	for &worker in image_loader.threads {
		worker = thread.create(image_worker)
		if worker == nil {return false}
		thread.start(worker)
	}
	return true
}

stop_image_loader :: proc() {
	sync.atomic_store(&image_abort, true)
	{
		sync.guard(&image_loader.mutex)
		image_loader.stopping = true
		sync.cond_broadcast(&image_loader.changed)
	}
	for &worker in image_loader.threads {
		if worker != nil {thread.destroy(worker); worker = nil}
	}
	clear_image_requests()
	delete(image_loader.pending)
	for id, url in image_loader.avatars {
		delete(id, runtime.heap_allocator())
		delete(url, runtime.heap_allocator())
	}
	delete(image_loader.avatars)
	delete(image_loader.visitor)
	delete(image_loader.directory)
	close_image_cache_index()
	image_loader = {}
}

clear_image_requests :: proc() {
	for request in image_loader.pending {delete(request.source)}
	clear(&image_loader.pending)
}

// A new feed replaces waiting work. Requests already downloading finish and
// are dropped by their page number.
queue_images :: proc(requests: []Image_Request, replace: bool) {
	// Serve disk hits before downloads and URL lookups.
	for &request in requests {request.cached = cached_image_exists(image_loader.cache, request.source)}
	sync.guard(&image_loader.mutex)
	if replace {clear_image_requests()}
	append(&image_loader.pending, ..requests)
	sync.cond_broadcast(&image_loader.changed)
}

set_visible_images :: proc(first, last: int) {
	sync.guard(&image_loader.mutex)
	if image_loader.visible == {first, last} {return}
	image_loader.visible = {first, last}
	sync.cond_broadcast(&image_loader.changed)
}

set_image_visitor :: proc(visitor: string) {
	sync.guard(&image_loader.mutex)
	if visitor == image_loader.visitor {return}
	delete(image_loader.visitor)
	image_loader.visitor = strings.clone(visitor)
}

// Channel and player avatars have no card and go first. Then choose disk
// hits, then the card nearest the screen, then covers before avatars.
@(private = "file")
image_priority :: proc(request: Image_Request, visible: [2]int) -> int {
	if request.index < 0 {return -1}
	distance := 0
	if request.index < visible[0] {distance = visible[0] - request.index}
	if request.index >= visible[1] {distance = request.index - visible[1] + 1}
	return (int(!request.cached) * 1_000_000 + distance) * 2 + int(request.target > 0)
}

@(private = "file")
needs_avatar_lookup :: proc(request: Image_Request) -> bool {
	return(
		!request.cached &&
		request.target > 0 &&
		strings.has_prefix(request.source, "UC") &&
		request.source not_in image_loader.avatars \
	)
}

@(private = "file")
avatar_lookup_in_window :: proc(index: int, visible: [2]int) -> bool {
	if index < 0 {return true}
	if visible[1] <= visible[0] {return index < 2 * AVATAR_LOOKUP_MARGIN}
	return index >= visible[0] - AVATAR_LOOKUP_MARGIN && index < visible[1] + AVATAR_LOOKUP_MARGIN
}

@(private = "file")
take_image_request :: proc() -> (request: Image_Request, visitor: string, lookup: bool, ok: bool) {
	sync.guard(&image_loader.mutex)
	for !image_loader.stopping {
		best := -1
		best_priority := max(int)
		best_lookup := false
		for candidate, i in image_loader.pending {
			candidate_lookup := needs_avatar_lookup(candidate)
			if candidate_lookup &&
			   (image_loader.avatar_lookup_active ||
					   !avatar_lookup_in_window(candidate.index, image_loader.visible)) {
				continue
			}
			priority := image_priority(candidate, image_loader.visible)
			if best < 0 || priority < best_priority {
				best = i
				best_priority = priority
				best_lookup = candidate_lookup
			}
		}
		if best >= 0 {
			request = image_loader.pending[best]
			unordered_remove(&image_loader.pending, best)
			if best_lookup {image_loader.avatar_lookup_active = true}
			return request, strings.clone(image_loader.visitor), best_lookup, true
		}
		sync.cond_wait(&image_loader.changed, &image_loader.mutex)
	}
	return
}

@(private = "file")
image_stopping :: proc() -> bool {
	sync.guard(&image_loader.mutex)
	return image_loader.stopping
}

@(private = "file")
image_worker :: proc(_: ^thread.Thread) {
	context.logger = app_logger
	client, error := http.open()
	if error != nil {log.errorf("image worker: HTTP client failed: %v", error); return}
	client.cancel = &image_abort
	defer http.close(&client)
	for {
		request, visitor, lookup, ok := take_image_request()
		if !ok {return}
		defer {delete(request.source); delete(visitor)}
		surface := load_image_request(&client, request, visitor, lookup)
		if surface == nil {continue}
		if !post_network_result(
			   {
				   kind = request.target > 0 ? .Channel_Avatar : .Cover,
				   page = request.page,
				   index = request.index,
				   playback = request.playback,
				   surface = surface,
			   },
		   ) &&
		   image_stopping() {return}
	}
}

// Channel avatars may need one API lookup before the image download. Serialize
// lookups so concurrent workers do not burst browse requests or duplicate a channel.
@(private = "file")
load_image_request :: proc(
	client: ^http.Client,
	request: Image_Request,
	visitor: string,
	lookup: bool,
) -> ^sdl.Surface {
	cache := image_loader.cache
	source := request.source
	fetch := image_loader.image_fetch != nil ? image_loader.image_fetch : yt.fetch_thumbnail
	if request.target > 0 && strings.has_prefix(source, "UC") {
		url: string
		remember := false
		defer {
			if lookup {finish_avatar_lookup(source, url, remember)}
			delete(url)
		}
		if surface := read_cached_image(cache, source, request.target); surface != nil {
			return surface
		}
		known: bool
		url, known = avatar_url(source)
		if !known {
			if !lookup {return nil}
			resolver :=
				image_loader.avatar_lookup != nil ? image_loader.avatar_lookup : yt.channel_avatar
			url = resolver(client, source, visitor)
			remember = !image_stopping() && !sync.atomic_load(&image_abort)
		}
		if url == "" {return nil}
		return load_cached_image(cache, client, url, request.target, fetch, cache_source = source)
	}
	return load_cached_image(cache, client, source, request.target, fetch)
}

@(private = "file")
avatar_url :: proc(channel: string) -> (url: string, known: bool) {
	sync.guard(&image_loader.mutex)
	stored, found := image_loader.avatars[channel]
	if !found {return "", false}
	return strings.clone(stored), true
}

@(private = "file")
finish_avatar_lookup :: proc(channel, url: string, remember: bool) {
	sync.guard(&image_loader.mutex)
	if remember && channel not_in image_loader.avatars {
		heap := runtime.heap_allocator()
		if image_loader.avatars == nil {
			image_loader.avatars = make(map[string]string, allocator = heap)
		}
		image_loader.avatars[strings.clone(channel, heap)] = strings.clone(url, heap)
	}
	image_loader.avatar_lookup_active = false
	sync.cond_broadcast(&image_loader.changed)
}
