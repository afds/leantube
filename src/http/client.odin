#+build !wasi
#+build !linux:android
package http

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import curl "vendor:curl"

Failure :: enum {
	Invalid_Request = 1,
}
Error :: union #shared_nil {
	curl.code,
	Failure,
}
Client :: struct {
	handle:  ^curl.CURL,
	ca_file: cstring,
	cancel:  ^bool,
}
Response :: struct {
	status: c.long,
	body:   [dynamic]u8,
}

@(private = "package")
CA_CACHE_TIMEOUT_S :: c.long(86400)

@(private = "file")
curl_global_mutex: sync.Mutex
@(private = "file")
curl_global_refs: int
@(private = "package")
curl_share: ^curl.CURLSH
@(private = "file")
curl_share_locks: [len(curl.lock_data)]sync.Mutex

@(private = "file")
curl_share_lock_slot :: proc "contextless" (data: curl.lock_data) -> int {
	idx := int(data)
	return idx >= 0 && idx < len(curl_share_locks) ? idx : 0
}

@(private = "file")
curl_share_lock :: proc "c" (_: ^curl.CURL, data: curl.lock_data, _: curl.lock_access, _: rawptr) {
	context = runtime.default_context()
	sync.mutex_lock(&curl_share_locks[curl_share_lock_slot(data)])
}

@(private = "file")
curl_share_unlock :: proc "c" (_: ^curl.CURL, data: curl.lock_data, _: rawptr) {
	context = runtime.default_context()
	sync.mutex_unlock(&curl_share_locks[curl_share_lock_slot(data)])
}

@(private = "package")
retain_curl_global :: proc() -> curl.code {
	sync.guard(&curl_global_mutex)
	if curl_global_refs == 0 {
		code := curl.global_init(c.long(curl.GLOBAL_DEFAULT))
		if code != .E_OK {return code}
		if share := curl.share_init(); share != nil {
			_ = curl.share_setopt(share, .CURLSHOPT_LOCKFUNC, curl_share_lock)
			_ = curl.share_setopt(share, .CURLSHOPT_UNLOCKFUNC, curl_share_unlock)
			_ = curl.share_setopt(share, .CURLSHOPT_SHARE, curl.lock_data.DNS)
			_ = curl.share_setopt(share, .CURLSHOPT_SHARE, curl.lock_data.SSL_SESSION)
			curl_share = share
		}
	}
	curl_global_refs += 1
	return .E_OK
}

@(private = "package")
release_curl_global :: proc() {
	sync.guard(&curl_global_mutex)
	if curl_global_refs == 0 {return}
	curl_global_refs -= 1
	if curl_global_refs == 0 {
		if curl_share != nil {
			_ = curl.share_cleanup(curl_share)
			curl_share = nil
		}
		curl.global_cleanup()
	}
}

// Open before starting the network worker; close after joining it.
// Each client belongs to one worker. Requests must stay off the UI thread.
open :: proc(ca_file: string = "") -> (client: Client, error: Error) {
	retain_curl_global() or_return
	client.handle = curl.easy_init()
	if client.handle == nil {release_curl_global(); return {}, curl.code.E_OUT_OF_MEMORY}
	if ca_file != "" {client.ca_file = strings.clone_to_cstring(ca_file)}
	return client, nil
}

close :: proc(client: ^Client) {
	if client.handle == nil {return}
	curl.easy_cleanup(client.handle)
	delete(client.ca_file)
	release_curl_global()
	client^ = {}
}

@(private = "file")
check_cancel :: proc "c" (user: rawptr, _, _, _, _: curl.off_t) -> c.int {
	if user != nil && sync.atomic_load(cast(^bool)user) {return 1}
	return 0
}

@(private)
receive :: proc "c" (data: rawptr, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	body := cast(^[dynamic]u8)user
	if size == 0 || count == 0 {return 0}
	n, error := append(body, ..(cast([^]u8)data)[:int(size * count)])
	return error == nil ? c.size_t(n) : 0
}

// The caller owns response.body, including non-2xx responses. Errors return no
// body. Redirects are returned by default. Unauthenticated media GETs can
// opt into bounded HTTPS-only redirects; API requests keep the default.
request :: proc(
	client: ^Client,
	url: string,
	post_body: Maybe(string) = nil,
	headers: []string = nil,
	timeout_ms: c.long = 15000,
	follow_redirects: bool = false,
) -> (
	response: Response,
	error: Error,
) {
	if client.handle == nil ||
	   !strings.has_prefix(url, "https://") ||
	   timeout_ms <= 0 {return {}, Failure.Invalid_Request}
	if follow_redirects {
		if post_body != nil {return {}, Failure.Invalid_Request}
		for header in headers {
			colon := strings.index_byte(header, ':')
			if colon > 0 &&
			   (strings.equal_fold(header[:colon], "Authorization") ||
					   strings.equal_fold(header[:colon], "Cookie")) {
				return {}, Failure.Invalid_Request
			}
		}
	}
	handle := client.handle
	// Reset request state while retaining libcurl's connection and TLS caches.
	curl.easy_reset(handle)
	target := strings.clone_to_cstring(url)
	defer delete(target)
	response_body := make([dynamic]u8, 0, 4096)
	defer if error != nil {delete(response_body)}
	list: ^curl.slist
	defer curl.slist_free_all(list)
	for header in headers {
		text := strings.clone_to_cstring(header)
		next := curl.slist_append(list, text)
		delete(text)
		if next == nil {return {}, curl.code.E_OUT_OF_MEMORY}
		list = next
	}
	curl.easy_setopt(handle, .SSL_VERIFYPEER, c.long(1)) or_return
	curl.easy_setopt(handle, .SSL_VERIFYHOST, c.long(2)) or_return
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1)) or_return
	curl.easy_setopt(handle, .CONNECTTIMEOUT_MS, c.long(5000)) or_return
	curl.easy_setopt(handle, .TIMEOUT_MS, timeout_ms) or_return
	curl.easy_setopt(handle, .URL, target) or_return
	curl.easy_setopt(handle, .USERAGENT, cstring("leantube")) or_return
	curl.easy_setopt(handle, .ACCEPT_ENCODING, cstring("")) or_return
	curl.easy_setopt(handle, .WRITEFUNCTION, receive) or_return
	curl.easy_setopt(handle, .WRITEDATA, rawptr(&response_body)) or_return
	curl.easy_setopt(handle, .HTTPHEADER, list) or_return
	if follow_redirects {
		curl.easy_setopt(handle, .REDIR_PROTOCOLS_STR, cstring("https")) or_return
		curl.easy_setopt(handle, .MAXREDIRS, c.long(5)) or_return
		curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(1)) or_return
	}
	if curl_share != nil {_ = curl.easy_setopt(handle, .SHARE, curl_share)}
	_ = curl.easy_setopt(handle, .CA_CACHE_TIMEOUT, CA_CACHE_TIMEOUT_S)
	if client.ca_file != nil {curl.easy_setopt(handle, .CAINFO, client.ca_file) or_return}
	if client.cancel != nil {
		if sync.atomic_load(client.cancel) {return {}, curl.code.E_ABORTED_BY_CALLBACK}
		curl.easy_setopt(handle, .NOPROGRESS, c.long(0)) or_return
		curl.easy_setopt(handle, .XFERINFOFUNCTION, check_cancel) or_return
		curl.easy_setopt(handle, .XFERINFODATA, rawptr(client.cancel)) or_return
	}
	if post_body != nil {
		posted := post_body.(string)
		curl.easy_setopt(handle, .POST, c.long(1)) or_return
		curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(posted))) or_return
		curl.easy_setopt(handle, .POSTFIELDS, raw_data(posted)) or_return
	}
	code := curl.easy_perform(handle)
	if code != .E_OK {return {}, code}
	curl.easy_getinfo(handle, .RESPONSE_CODE, &response.status) or_return
	response.body = response_body
	return response, nil
}
