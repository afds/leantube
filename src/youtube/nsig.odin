#+build !wasi
package youtube

import qjs "../../vendor/quickjs"
import "../http"
import "base:runtime"
import "core:c"
import "core:log"
import "core:strings"
import "core:sync"
import "core:time"

@(private = "file")
BROWSER_STUB_JS :: `
if (typeof globalThis.XMLHttpRequest === "undefined") {
	globalThis.XMLHttpRequest = { prototype: {} };
}
globalThis.location = {
	hash: "",
	host: "www.youtube.com",
	hostname: "www.youtube.com",
	href: "https://www.youtube.com/watch?v=1",
	origin: "https://www.youtube.com",
	password: "",
	pathname: "/watch",
	port: "",
	protocol: "https:",
	search: "?v=1",
	username: "",
};
if (typeof globalThis.document === "undefined") {
	globalThis.document = Object.create(null);
}
if (typeof globalThis.navigator === "undefined") {
	globalThis.navigator = Object.create(null);
}
if (typeof globalThis.self === "undefined") {
	globalThis.self = globalThis;
}
if (typeof globalThis.window === "undefined") {
	globalThis.window = globalThis;
}
globalThis.window.location = globalThis.location;
`

@(private = "file")
Player_Solver_State :: struct {
	mutex:     sync.Mutex,
	timestamp: i64,
	rt:        ^qjs.Runtime,
	ctx:       ^qjs.Context,
}

@(private = "file")
player_solver: Player_Solver_State

@(private = "file")
QJS_Deadline :: struct {
	limit: time.Time,
}

@(private = "file")
qjs_interrupt :: proc "c" (_: ^qjs.Runtime, opaque: rawptr) -> c.int {
	context = runtime.default_context()
	d := (^QJS_Deadline)(opaque)
	return time.diff(time.now(), d.limit) <= 0 ? 1 : 0
}

@(private = "file")
is_ident_char :: proc(ch: u8) -> bool {
	return(
		(ch >= 'a' && ch <= 'z') ||
		(ch >= 'A' && ch <= 'Z') ||
		(ch >= '0' && ch <= '9') ||
		ch == '_' ||
		ch == '$' \
	)
}

// Locate YouTube's URL-rewriter helper (e.g. JP=function(a,b,c){...a.set("alr","yes");...return a};)
// without parsing the entire 3 MB player script into a JS AST.
find_alr_function_name :: proc(js: string) -> (name: string, ok: bool) {
	needle :: `.set("alr","yes")`
	pos := 0
	for pos < len(js) {
		rel := strings.index(js[pos:], needle)
		if rel < 0 {break}
		hit := pos + rel
		pos = hit + len(needle)

		// Look back up to 200 bytes for "=function(".
		win_start := max(0, hit - 200)
		fn_rel := strings.last_index(js[win_start:hit], "=function(")
		if fn_rel < 0 {continue}
		eq := win_start + fn_rel
		if eq == 0 {continue}

		// Extract identifier immediately before '='.
		id_end := eq
		id_start := id_end
		for id_start > 0 && is_ident_char(js[id_start - 1]) {id_start -= 1}
		if id_start == id_end {continue}
		// Skip member assignments like "g.$M=function(" (must be top-level var/ident).
		if id_start > 0 && js[id_start - 1] == '.' {continue}

		// Must construct a URL wrapper (e.g. a=new g.qL(a,!0)) before .set("alr","yes").
		if !strings.contains(js[eq:hit], "new ") {continue}
		// Verify the function body is compact and returns a value soon after .set("alr","yes").
		tail_end := min(len(js), hit + 260)
		tail := js[hit:tail_end]
		if !strings.contains(tail, "return ") {continue}
		return js[id_start:id_end], true
	}
	return "", false
}

inject_nsig_hook :: proc(js: string, fn_name: string) -> (patched: string, ok: bool) {
	iife_end := strings.last_index(js, "})(_yt_player);")
	if iife_end < 0 {return "", false}
	// Strip trailing top-level boot statements (e.g. "new g.No;new g.No;") after the last "};".
	cut := iife_end
	if last_fn := strings.last_index(js[:iife_end], "};");
	   last_fn >= 0 && iife_end - last_fn < 256 {
		cut = last_fn + 2
	}
	return strings.concatenate(
			{
				BROWSER_STUB_JS,
				js[:cut],
				`;globalThis.__leantube_solve_n=function(n){return `,
				fn_name,
				`('https://rr1.googlevideo.com/videoplayback?n='+n).get('n')||'';};globalThis.__leantube_solve_sig=function(s){return `,
				fn_name,
				`('https://rr1.googlevideo.com/videoplayback','sig',decodeURIComponent(s)).get('sig')||'';};})(_yt_player);`,
				"\x00",
			},
		),
		true
}

@(private = "package")
cached_signature_timestamp :: proc() -> i64 {
	sync.guard(&player_solver.mutex)
	return player_solver.timestamp
}

destroy_player_solver :: proc() {
	sync.guard(&player_solver.mutex)
	if player_solver.ctx != nil {qjs.FreeContext(player_solver.ctx)}
	if player_solver.rt != nil {qjs.FreeRuntime(player_solver.rt)}
	player_solver.ctx = nil
	player_solver.rt = nil
	player_solver.timestamp = 0
}

@(private = "package")
prepare_player_solver :: proc(client: ^http.Client) -> (timestamp: i64, ok: bool) {
	sync.mutex_lock(&player_solver.mutex)
	if player_solver.timestamp > 0 && player_solver.ctx != nil {
		ts := player_solver.timestamp
		sync.mutex_unlock(&player_solver.mutex)
		return ts, true
	}
	sync.mutex_unlock(&player_solver.mutex)

	t0 := time.now()
	base_js, sts, fetched := fetch_player_base_js(client)
	if !fetched {return 0, false}
	defer delete(base_js)

	fn_name, found := find_alr_function_name(base_js)
	if !found {
		log.warn("youtube nsig: could not locate alr rewriter in base.js")
		return 0, false
	}
	patched, hooked := inject_nsig_hook(base_js, fn_name)
	if !hooked {
		log.warn("youtube nsig: could not locate IIFE end in base.js")
		return 0, false
	}
	defer delete(patched)

	rt := qjs.NewRuntime()
	if rt == nil {return 0, false}
	qjs.SetMemoryLimit(rt, 64 * 1024 * 1024)
	qjs.SetMaxStackSize(rt, 2 * 1024 * 1024)
	deadline := QJS_Deadline {
		limit = time.time_add(time.now(), 10 * time.Second),
	}
	qjs.SetInterruptHandler(rt, qjs_interrupt, &deadline)

	ctx := qjs.NewContext(rt)
	if ctx == nil {
		qjs.SetInterruptHandler(rt, nil, nil)
		qjs.FreeRuntime(rt)
		return 0, false
	}

	// patched already ends with a NUL terminator, avoiding a second 3 MB copy.
	val := qjs.Eval(
		ctx,
		raw_data(patched),
		c.size_t(len(patched) - 1),
		"<base.js>",
		qjs.EVAL_TYPE_GLOBAL,
	)
	qjs.SetInterruptHandler(rt, nil, nil)
	if qjs.is_exception(val) {
		msg := qjs.exception_string(ctx)
		log.warnf("youtube nsig base.js init failed: %s", msg)
		delete(msg)
		qjs.FreeValue(ctx, val)
		qjs.FreeContext(ctx)
		qjs.FreeRuntime(rt)
		return 0, false
	}
	qjs.FreeValue(ctx, val)
	qjs.RunGC(rt)

	sync.mutex_lock(&player_solver.mutex)
	if player_solver.ctx != nil {qjs.FreeContext(player_solver.ctx)}
	if player_solver.rt != nil {qjs.FreeRuntime(player_solver.rt)}
	player_solver.rt = rt
	player_solver.ctx = ctx
	player_solver.timestamp = sts
	sync.mutex_unlock(&player_solver.mutex)

	log.infof(
		"youtube nsig ready sts=%d fn=%s in %dms",
		sts,
		fn_name,
		int(time.duration_milliseconds(time.diff(t0, time.now()))),
	)
	return sts, true
}

@(private = "file")
call_js_solver :: proc(fn_name: cstring, challenge: string) -> (solved: string, ok: bool) {
	sync.guard(&player_solver.mutex)
	if player_solver.rt == nil || player_solver.ctx == nil {return "", false}
	rt := player_solver.rt
	ctx := player_solver.ctx
	qjs.UpdateStackTop(rt)

	deadline := QJS_Deadline {
		limit = time.time_add(time.now(), 3 * time.Second),
	}
	qjs.SetInterruptHandler(rt, qjs_interrupt, &deadline)
	defer qjs.SetInterruptHandler(rt, nil, nil)

	global := qjs.GetGlobalObject(ctx)
	defer qjs.FreeValue(ctx, global)
	fn := qjs.GetPropertyStr(ctx, global, fn_name)
	defer qjs.FreeValue(ctx, fn)
	arg := qjs.new_string(ctx, challenge)
	defer qjs.FreeValue(ctx, arg)
	argv := [1]qjs.Value{arg}
	res := qjs.Call(ctx, fn, qjs.undefined(), 1, raw_data(argv[:]))
	defer qjs.FreeValue(ctx, res)
	if qjs.is_exception(res) {
		msg := qjs.exception_string(ctx)
		log.warnf("youtube %s failed: %s", fn_name, msg)
		delete(msg)
		return "", false
	}
	out, str_ok := qjs.to_string(ctx, res)
	if !str_ok || out == "" {
		delete(out)
		return "", false
	}
	return out, true
}

replace_n_param :: proc(url, solved: string) -> (rewritten: string, changed: bool) {
	_, start, end, found := query_param(url, "n")
	if !found {return "", false}
	return strings.concatenate({url[:start], solved, url[end:]}), true
}

@(private = "package")
decipher_stream_urls :: proc(stream: ^Stream) -> bool {
	n_cache := make(map[string]string)
	sig_cache := make(map[string]string)
	defer {
		for k, v in n_cache {delete(k); delete(v)}
		delete(n_cache)
		for k, v in sig_cache {delete(k); delete(v)}
		delete(sig_cache)
	}

	solve_cached :: proc(
		cache: ^map[string]string,
		fn_name: cstring,
		challenge: string,
	) -> (
		string,
		bool,
	) {
		if ans, ok := cache^[challenge]; ok {return ans, true}
		ans, ok := call_js_solver(fn_name, challenge)
		if !ok {return "", false}
		cache^[strings.clone(challenge)] = ans
		return ans, true
	}

	resolve_url :: proc(url: ^string, n_cache, sig_cache: ^map[string]string) -> bool {
		if val, _, _, found := query_param(url^, "n"); found && val != "" {
			ans, ok := solve_cached(n_cache, "__leantube_solve_n", val)
			if !ok {return false}
			if next, changed := replace_n_param(url^, ans); changed {
				delete(url^)
				url^ = next
			}
		}
		if marker := strings.index(url^, "&__lt_sp="); marker >= 0 {
			sp, _, _, _ := query_param(url^, "__lt_sp")
			raw_s, _, _, has_s := query_param(url^, "__lt_s")
			if !has_s || raw_s == "" {return false}
			if sp == "" {sp = "signature"}
			sig, ok := solve_cached(sig_cache, "__leantube_solve_sig", raw_s)
			if !ok {return false}
			next := strings.concatenate({url^[:marker], "&", sp, "=", sig})
			delete(url^)
			url^ = next
		}
		return true
	}

	if !resolve_url(&stream.url, &n_cache, &sig_cache) {return false}
	if !resolve_url(&stream.audio_url, &n_cache, &sig_cache) {return false}
	for &q in stream.qualities {if !resolve_url(&q.url, &n_cache, &sig_cache) {return false}}
	for &tr in stream.audio_tracks {if !resolve_url(&tr.url, &n_cache, &sig_cache) {return false}}
	return true
}
