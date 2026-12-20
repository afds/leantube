package youtube

import "../http"
import "../model"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"

Error :: enum {
	None,
	Transport,
	HTTP,
	Invalid_Response,
	Unavailable,
	No_Direct_Stream,
}
Video_Quality :: struct {
	url:     string,
	width:   int,
	height:  int,
	fps:     int,
	bitrate: int,
	is_pq:   bool,
	hdr:     bool,
}

Audio_Track :: struct {
	url:            string,
	label:          string,
	bitrate:        int,
	is_opus:        bool,
	is_original:    bool,
	is_default:     bool,
	is_descriptive: bool,
}

Stream :: struct {
	url:          string,
	width:        int,
	height:       int,
	fps:          int,
	is_pq:        bool,
	audio_url:    string,
	channel_id:   string,
	title:        string,
	duration_ms:  f64,
	// Playback client that produced the URLs, for diagnostics only.
	client:       string,
	qualities:    [dynamic]Video_Quality,
	audio_tracks: [dynamic]Audio_Track,
	subtitles:    [dynamic]Subtitle_Track,
	chapters:     [dynamic]Chapter,
}

qualities_destroy :: proc(qualities: ^[dynamic]Video_Quality) {
	for &q in qualities^ {delete(q.url)}
	delete(qualities^)
	qualities^ = nil
}

audio_tracks_destroy :: proc(tracks: ^[dynamic]Audio_Track) {
	for &tr in tracks^ {
		delete(tr.url)
		delete(tr.label)
	}
	delete(tracks^)
	tracks^ = nil
}

stream_destroy :: proc(stream: ^Stream) {
	delete(stream.url); delete(stream.audio_url)
	delete(stream.channel_id); delete(stream.title)
	qualities_destroy(&stream.qualities)
	audio_tracks_destroy(&stream.audio_tracks)
	subtitles_destroy(&stream.subtitles)
	chapters_destroy(&stream.chapters)
	stream^ = {}
}

// Client profiles follow yt-dlp's YouTube extractor. No account cookies or
// attestation tokens are used. Unsupported playback must fail visibly.
WEB_VERSION :: "2.20260708.00.00"
ANDROID_VERSION :: "21.26.364"
ANDROID_AGENT :: "com.google.android.youtube/" + ANDROID_VERSION + " (Linux; U; Android 11) gzip"
ANDROID_VR_VERSION :: "1.65.10"
ANDROID_VR_AGENT ::
	"com.google.android.apps.youtube.vr.oculus/" +
	ANDROID_VR_VERSION +
	" (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
VISIONOS_VERSION :: "1.02"
VISIONOS_AGENT :: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
TV_SAMSUNG_VERSION :: "5.20260707"
TV_SAMSUNG_AGENT :: "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1"

stream_user_agent :: proc(client: string) -> string {
	switch client {
	case "android":
		return ANDROID_AGENT
	case "android_vr":
		return ANDROID_VR_AGENT
	case "visionos":
		return VISIONOS_AGENT
	case "tv_samsung":
		return TV_SAMSUNG_AGENT
	}
	return ""
}
TV_VERSION :: "7.20260707.07.00"
TV_AGENT :: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/25.lts.30.1034943-gold (unlike Gecko), Unknown_TV_Unknown_0/Unknown (Unknown, Unknown)"
Profile :: enum {
	Web,
	TV,
	TV_Samsung,
	History,
	Android,
	Android_VR,
	VisionOS,
}

access_token: string

set_access_token :: proc(token: string) {
	if token == access_token {return}
	delete(access_token)
	access_token = strings.clone(token)
}

parse_json :: proc(data: string, arena: ^mem.Dynamic_Arena) -> (json.Value, json.Error) {
	mem.dynamic_arena_init(arena)
	return json.parse(data, allocator = mem.dynamic_arena_allocator(arena))
}

field :: proc(value: json.Value, name: string) -> json.Value {
	object, ok := value.(json.Object)
	if !ok {return nil}
	return object[name]
}
// Borrow a renderer or command from the response. The JSON value owns it.
find_node :: proc(value: json.Value, key: string) -> json.Value {
	#partial switch item in value {
	case json.Object:
		if node := item[key]; node != nil {return node}
		for _, child in item {if node := find_node(child, key); node != nil {return node}}
	case json.Array:
		for child in item {if node := find_node(child, key); node != nil {return node}}
	}
	return nil
}

https_image_url :: proc(raw: string) -> (url: string, ok: bool) {
	if strings.has_prefix(raw, "https://") {return strings.clone(raw), true}
	if strings.has_prefix(raw, "//") {return strings.concatenate({"https:", raw}), true}
	return "", false
}

largest_image :: proc(images: json.Value) -> (url: string) {
	items, _ := images.(json.Array)
	best: f64 = -1
	raw: string
	for item in items {
		link, _ := field(item, "url").(json.String)
		width, _ := numeric(field(item, "width"))
		if !(strings.has_prefix(string(link), "https://") ||
			   strings.has_prefix(string(link), "//")) ||
		   width <= best {continue}
		raw = string(link)
		best = width
	}
	if normalized, ok := https_image_url(raw); ok {url = normalized}
	return
}

text :: proc(value: json.Value) -> string {
	if simple, ok := field(value, "simpleText").(json.String);
	   ok {return strings.clone(string(simple))}
	runs, _ := field(value, "runs").(json.Array)
	parts := make([dynamic]string)
	defer delete(parts)
	for run in runs {
		if part, ok := field(run, "text").(json.String); ok {append(&parts, string(part))}
	}
	return strings.concatenate(parts[:])
}
// fill_card_labels reads the channel, view count and relative date from the
// flat labels YouTube serves on a card, in any order. The labels stay owned by
// the caller.
fill_card_labels :: proc(card: ^model.Video, labels: []string) {
	card.published_age_s = -1
	views: u64
	relative: string
	for label in labels {
		switch {
		case strings.contains(label, "views"):
			views = model.views_count(label)
		case relative == "" && strings.has_suffix(label, "ago"):
			relative = label
			if age, ok := model.relative_age(label); ok {card.published_age_s = age}
		case card.channel == "" && label != "•":
			card.channel = strings.clone(label)
		}
	}
	delete(card.meta)
	card.meta = model.video_meta(views, relative)
}

// Read both thumbnail overlay formats. Missing progress means unwatched.
watched_percent :: proc(overlays: json.Value) -> f32 {
	resume := find_node(overlays, "thumbnailOverlayResumePlaybackRenderer")
	percent, ok := numeric(field(resume, "percentDurationWatched"))
	if !ok {
		bar := find_node(overlays, "thumbnailOverlayProgressBarViewModel")
		percent, _ = numeric(field(bar, "startPercent"))
	}
	return f32(clamp(percent, 0, 100))
}

// Briefly opened videos report a small percentage, so treat those as unwatched.
MIN_RESUME_PERCENT :: 10

// Prefer the exact playback timestamp; other cards only carry a rounded percent.
resume_start :: proc(exact_ms: f64, exact_known: bool, duration_ms: f64, percent: f32) -> f64 {
	if percent >= 100 {return 0}
	if exact_known {return exact_ms}
	if duration_ms <= 0 || percent <= MIN_RESUME_PERCENT {return 0}
	return duration_ms * f64(percent) / 100
}

// Read only the card's playback action, not timestamps in menus or other videos.
// YouTube.js WatchEndpoint exposes startTimeSeconds; overlays only expose percent.
read_resume_position :: proc(card: ^model.Video, command: json.Value) {
	exact_ms: f64
	known: bool
	endpoint := find_node(command, "watchEndpoint")
	id, _ := field(endpoint, "videoId").(json.String)
	if string(id) == card.id {
		seconds, ok := numeric(field(endpoint, "startTimeSeconds"))
		valid :=
			ok &&
			!math.is_nan(seconds) &&
			!math.is_inf(seconds) &&
			seconds >= 0 &&
			(card.duration_ms <= 0 || seconds <= card.duration_ms / 1000)
		if valid {
			exact_ms, known = seconds * 1000, true
		}
	}
	card.resume_ms = resume_start(exact_ms, known, card.duration_ms, card.watched_percent)
}

video_id_valid :: proc(id: string) -> bool {
	if len(id) != 11 {return false}
	for ch in id {
		if !(ch >= 'a' && ch <= 'z' ||
			   ch >= 'A' && ch <= 'Z' ||
			   ch >= '0' && ch <= '9' ||
			   ch == '-' ||
			   ch == '_') {return false}
	}
	return true
}

duration :: proc(label: string) -> f64 {
	parts := strings.split(label, ":")
	defer delete(parts)
	if len(parts) < 2 || len(parts) > 3 {return 0}
	seconds: i64
	for part in parts {
		n, ok := strconv.parse_i64(part)
		if !ok || n < 0 {return 0}
		seconds = seconds * 60 + n
	}
	return f64(seconds) * 1000
}

collect_videos :: proc(value: json.Value, catalog: ^model.Catalog) {
	#partial switch item in value {
	case json.Array:
		for child in item {collect_videos(child, catalog)}
	case json.Object:
		if video, ok := item["videoRenderer"].(json.Object); ok {
			id, valid := video["videoId"].(json.String)
			if !valid || !video_id_valid(string(id)) {return}
			for existing in catalog.videos {if existing.id == string(id) {return}}
			stamp := text(video["lengthText"])
			ms := duration(stamp)
			if ms <= 0 {delete(stamp); return} 	// Live and upcoming entries are not playable here.
			title := text(video["title"])
			if title == "" {delete(title); delete(stamp); return}
			card := model.Video {
				id              = strings.clone(string(id)),
				watched_percent = watched_percent(video["thumbnailOverlays"]),
				watch_later     = watch_later_state(video["thumbnailOverlays"]),
				title           = title,
				duration_label  = stamp,
				duration_ms     = ms,
			}
			read_resume_position(&card, video["navigationEndpoint"])
			view_text := text(video["viewCountText"])
			published := text(video["publishedTimeText"])
			defer delete(view_text)
			defer delete(published)
			fill_card_labels(&card, []string{view_text, published})
			card.actions = parse_card_actions(video["menu"])
			card.thumbnail_url = largest_image(field(video["thumbnail"], "thumbnails"))
			card.avatar_url = card_avatar(video["channelThumbnailSupportedRenderers"])
			if card.channel == "" {
				card.channel = text(video["ownerText"])
				if card.channel == "" {card.channel = text(video["longBylineText"])}
			}
			byline := video["ownerText"]
			if byline == nil {byline = video["longBylineText"]}
			add_channel_action(&card, byline)
			append(&catalog.videos, card)
			return
		}
		for _, child in item {collect_videos(child, catalog)}
	}
}

// Continuations can include an empty initial contents object beside the new page.
feed_contents :: proc(value: json.Value) -> json.Value {
	if field(value, "error") != nil {return nil}
	for key in ([5]string{"continuationContents", "contents", "onResponseReceivedActions", "onResponseReceivedEndpoints", "onResponseReceivedCommands"}) {
		if contents := field(value, key); contents != nil {return contents}
	}
	return nil
}

// The caller owns visitor_data. Keep it on the network worker, not in UI metadata.
parse_search :: proc(
	data, query: string,
) -> (
	catalog: model.Catalog,
	error: Error,
	visitor_data: string,
) {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return {}, .Invalid_Response, ""}
	primary := feed_contents(value)
	if field(value, "continuationContents") == nil && field(value, "contents") != nil {
		primary = field(field(primary, "twoColumnSearchResultsRenderer"), "primaryContents")
	}
	if primary == nil {return {}, .Invalid_Response, ""}
	if visitor, ok := field(field(value, "responseContext"), "visitorData").(json.String); ok {
		visitor_data = strings.clone(string(visitor))
	}
	catalog.query = strings.clone(query)
	collect_videos(primary, &catalog)
	catalog.continuation = browse_continuation(primary)
	return
}

collect_lockups :: proc(value: json.Value, catalog: ^model.Catalog) {
	#partial switch item in value {
	case json.Array:
		for child in item {collect_lockups(child, catalog)}
	case json.Object:
		if lockup, ok := item["lockupViewModel"].(json.Object); ok {
			kind, _ := lockup["contentType"].(json.String)
			playlist: bool
			switch kind {
			case "LOCKUP_CONTENT_TYPE_VIDEO", "LOCKUP_CONTENT_TYPE_MUSIC":
			case "LOCKUP_CONTENT_TYPE_PLAYLIST",
			     "LOCKUP_CONTENT_TYPE_PODCAST",
			     "LOCKUP_CONTENT_TYPE_COURSE",
			     "LOCKUP_CONTENT_TYPE_SHOW":
				playlist = true
			case:
				return
			}
			id, valid := lockup["contentId"].(json.String)
			if !valid || id == "" || (!playlist && !video_id_valid(string(id))) {return}
			for existing in catalog.videos {
				if (!playlist && existing.id == string(id)) ||
				   (playlist &&
						   strings.trim_prefix(existing.browse_id, "VL") == string(id)) {return}
			}
			metadata, _ := lockup["metadata"].(json.Object)
			lockup_metadata, _ := metadata["lockupMetadataViewModel"].(json.Object)
			title, _ := field(lockup_metadata, "title").(json.Object)
			title_text, _ := field(title, "content").(json.String)
			if title_text == "" {return}
			labels: [dynamic]string
			defer delete(labels)
			rows, _ := field(
				field(lockup_metadata, "metadata"),
				"contentMetadataViewModel",
			).(json.Object)
			metadata_rows, _ := field(rows, "metadataRows").(json.Array)
			for row in metadata_rows {
				row_parts, _ := field(row, "metadataParts").(json.Array)
				for part in row_parts {
					label, _ := field(field(part, "text"), "content").(json.String)
					if label != "" {append(&labels, string(label))}
				}
			}
			stamp: string
			image, _ := lockup["contentImage"].(json.Object)
			thumbnail := find_node(image, "thumbnailViewModel")
			overlays, _ := field(thumbnail, "overlays").(json.Array)
			for overlay in overlays {
				bottom := field(overlay, "thumbnailBottomOverlayViewModel")
				if bottom == nil {bottom = field(overlay, "thumbnailOverlayBadgeViewModel")}
				badges, _ := field(bottom, "badges").(json.Array)
				for badge in badges {
					badge_text, _ := field(
						field(badge, "thumbnailBadgeViewModel"),
						"text",
					).(json.String)
					if badge_text != "" && (playlist || duration(string(badge_text)) > 0) {
						stamp = strings.clone(string(badge_text))
						break
					}
				}
				if stamp != "" {break}
			}
			ms := duration(stamp)
			if !playlist && ms <= 0 {delete(stamp); return}
			card := model.Video {
				watched_percent = playlist ? 0 : watched_percent(field(thumbnail, "overlays")),
				watch_later     = watch_later_state(field(thumbnail, "overlays")),
				id              = playlist ? "" : strings.clone(string(id)),
				browse_id       = playlist ? fmt.aprintf("VL%s", string(id)) : "",
				title           = strings.clone(string(title_text)),
				duration_label  = stamp,
				duration_ms     = ms,
			}
			if !playlist {
				read_resume_position(
					&card,
					field(field(lockup["rendererContext"], "commandContext"), "onTap"),
				)
			}
			fill_card_labels(&card, labels[:])
			card.actions = parse_card_actions(lockup)
			card.thumbnail_url = largest_image(field(field(thumbnail, "image"), "sources"))
			card.avatar_url = card_avatar(field(lockup_metadata, "image"))
			add_channel_action(&card, field(lockup_metadata, "metadata"))
			append(&catalog.videos, card)
			return
		}
		for _, child in item {collect_lockups(child, catalog)}
	}
}

parse_search_tv :: proc(
	data, query: string,
) -> (
	catalog: model.Catalog,
	error: Error,
	visitor_data: string,
) {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return {}, .Invalid_Response, ""}
	contents := feed_contents(value)
	if contents == nil ||
	   (field(value, "continuationContents") == nil &&
			   field(value, "contents") != nil &&
			   field(contents, "sectionListRenderer") == nil) {
		return {}, .Invalid_Response, ""
	}
	if visitor, ok := field(field(value, "responseContext"), "visitorData").(json.String); ok {
		visitor_data = strings.clone(string(visitor))
	}
	catalog.query = strings.clone(query)
	collect_lockups(contents, &catalog)
	catalog.continuation = browse_continuation(contents)
	return
}

numeric :: proc(value: json.Value) -> (f64, bool) {
	if number, ok := model.number(value); ok {return number, true}
	if text, ok := value.(json.String); ok {
		if number, parsed := strconv.parse_f64(string(text)); parsed {return number, true}
	}
	return 0, false
}

Client_Context :: struct {
	clientName, clientVersion, hl, gl:              string,
	androidSdkVersion:                              int `json:",omitempty"`,
	userAgent, osName, osVersion:                   string `json:",omitempty"`,
	deviceMake, deviceModel, visitorData, timeZone: string `json:",omitempty"`,
	utcOffsetMinutes:                               int,
}
api_post :: proc(
	client: ^http.Client,
	endpoint: string,
	payload: []u8,
	profile: Profile = .Web,
	request: type_of(http.request) = http.request,
) -> (
	http.Response,
	Error,
) {
	url := fmt.aprintf("https://www.youtube.com/youtubei/v1/%s?prettyPrint=false", endpoint)
	defer delete(url)
	headers: []string = {"Content-Type: application/json", "Origin: https://www.youtube.com"}
	#partial switch profile {
	case .TV, .History:
		headers = {
			"Content-Type: application/json",
			"Origin: https://www.youtube.com",
			"X-YouTube-Client-Name: 7",
			profile == .History ? "X-YouTube-Client-Version: " + HISTORY_TV_VERSION : "X-YouTube-Client-Version: " + TV_VERSION,
			profile == .History ? "User-Agent: " + HISTORY_TV_AGENT : "User-Agent: " + TV_AGENT,
		}
	case .TV_Samsung:
		headers = {
			"Content-Type: application/json",
			"Origin: https://www.youtube.com",
			"X-YouTube-Client-Name: 7",
			"X-YouTube-Client-Version: " + TV_SAMSUNG_VERSION,
			"User-Agent: " + TV_SAMSUNG_AGENT,
		}
	case .Android:
		headers = {
			"Content-Type: application/json",
			"Origin: https://www.youtube.com",
			"X-YouTube-Client-Name: 3",
			"X-YouTube-Client-Version: " + ANDROID_VERSION,
			"User-Agent: " + ANDROID_AGENT,
		}
	case .Android_VR:
		headers = {
			"Content-Type: application/json",
			"Origin: https://www.youtube.com",
			"X-YouTube-Client-Name: 28",
			"X-YouTube-Client-Version: " + ANDROID_VR_VERSION,
			"User-Agent: " + ANDROID_VR_AGENT,
		}
	case .VisionOS:
		headers = {
			"Content-Type: application/json",
			"Origin: https://www.youtube.com",
			"X-YouTube-Client-Name: 101",
			"X-YouTube-Client-Version: " + VISIONOS_VERSION,
			"User-Agent: " + VISIONOS_AGENT,
		}
	}
	request_headers: [dynamic]string
	defer delete(request_headers)
	for header in headers {append(&request_headers, header)}
	// Odin defers run at block exit. Keep this string until the request returns.
	authorization: string
	defer delete(authorization)
	// Image workers use the Web profile. Check it first, so they never read the token.
	if (profile == .TV || profile == .TV_Samsung || profile == .History) && access_token != "" {
		authorization = fmt.aprintf("Authorization: Bearer %s", access_token)
		append(&request_headers, authorization)
	}
	response, err := request(client, url, string(payload), request_headers[:], timeout_ms = 10000)
	if err != nil {return {}, .Transport}
	if response.status != 200 {delete(response.body); return {}, .HTTP}
	return response, .None
}
account_info :: proc(client: ^http.Client) -> (name, avatar_url: string) {
	body :=
		`{"context":{"client":{"clientName":"TVHTML5","clientVersion":"` +
		TV_VERSION +
		`","hl":"en","gl":"US"}}}`
	response, error := api_post(client, "account/accounts_list", transmute([]u8)body, .TV)
	if error != .None {return}
	defer delete(response.body)
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, parse_error := parse_json(string(response.body[:]), &arena)
	if parse_error != .None {return}
	find_account(value, &name, &avatar_url)
	return
}

find_account :: proc(value: json.Value, name, avatar_url: ^string) {
	#partial switch item in value {
	case json.Array:
		for child in item {
			find_account(child, name, avatar_url)
			if name^ != "" {return}
		}
	case json.Object:
		if account, is_account := item["accountName"].(json.Object); is_account {
			if text, has_text := account["simpleText"].(json.String); has_text {
				name^ = strings.clone(string(text))
			}
			delete(avatar_url^)
			avatar_url^ = largest_image(field(item["accountPhoto"], "thumbnails"))
			return
		}
		for _, child in item {if name^ != "" {return}; find_account(child, name, avatar_url)}
	}
}

search :: proc(
	client: ^http.Client,
	query: string,
	continuation: string = "",
	visitor_data: string = "",
) -> (
	model.Catalog,
	Error,
	string,
) {
	if strings.trim_space(query) == "" || len(query) > 512 {return {}, .Invalid_Response, ""}
	tv := access_token != ""
	web_client := Client_Context {
		clientName    = "WEB",
		clientVersion = WEB_VERSION,
		hl            = "en",
		gl            = "US",
		visitorData   = visitor_data,
	}
	request := struct {
		ctx:                         struct {
			client: Client_Context,
		} `json:"context"`,
		query, params, continuation: string `json:",omitempty"`,
	} {
		ctx = {client = web_client},
		query = query,
		params = "EgIQAfABAQ==",
		continuation = continuation,
	}
	if continuation != "" {request.query, request.params = "", ""}
	if tv {
		request.ctx.client = {
			clientName    = "TVHTML5",
			clientVersion = TV_VERSION,
			hl            = "en",
			gl            = "US",
			userAgent     = TV_AGENT,
			visitorData   = visitor_data,
		}
	}
	body, err := json.marshal(request)
	if err != nil {return {}, .Invalid_Response, ""}
	if tv {
		response, request_error := api_post(client, "search", body, .TV)
		if request_error == .None {
			catalog, parse_error, visitor := parse_search_tv(string(response.body[:]), query)
			delete(response.body)
			if parse_error == .None {delete(body); return catalog, .None, visitor}
			model.catalog_destroy(&catalog)
			delete(visitor)
		}
		request.ctx.client = web_client
		delete(body)
		body, err = json.marshal(request)
		if err != nil {return {}, .Invalid_Response, ""}
	}
	defer delete(body)
	response, error := api_post(client, "search", body)
	if error != .None {return {}, error, ""}
	defer delete(response.body)
	return parse_search(string(response.body[:]), query)
}
Player_Request :: #type proc(
	client: ^http.Client,
	id: string,
	profile: Profile,
	visitor_data: string,
	limits: []Video_Limit,
	max_height: int = 0,
	allow_opus: bool = false,
	allow_hdr: bool = true,
) -> (
	Stream,
	Error,
)

resolve :: proc(
	client: ^http.Client,
	id: string,
	visitor_data: string = "",
	stop_when: proc() -> bool = nil,
	request: Player_Request = player_request,
	limits: []Video_Limit = nil,
	max_height: int = 0,
	allow_opus: bool = false,
	allow_hdr: bool = true,
) -> (
	Stream,
	Error,
) {
	if !video_id_valid(id) {return {}, .Invalid_Response}
	if stop_when != nil && stop_when() {return {}, .Unavailable}
	if access_token != "" {
		stream, error := request(
			client,
			id,
			.TV_Samsung,
			visitor_data,
			limits,
			max_height,
			allow_opus,
			allow_hdr,
		)
		if error == .None {
			_, _, _, has_spc := query_param(stream.url, "spc")
			if client == nil || !has_spc || wait_for_stream_ready(client, stream.url, stop_when) {
				return stream, .None
			}
			stream_destroy(&stream)
			error = .Unavailable
		}
		log.warnf("youtube resolve id=%s profile=TV_Samsung err=%v", id, error)
		if stop_when != nil && stop_when() {return {}, .Unavailable}
	}
	if visitor_data != "" {
		for profile in ([2]Profile{.VisionOS, .Android_VR}) {
			stream, error := request(
				client,
				id,
				profile,
				visitor_data,
				limits,
				max_height,
				allow_opus,
				allow_hdr,
			)
			if error == .None {return stream, error}
			if stop_when != nil && stop_when() {return {}, .Unavailable}
		}
	}
	return request(client, id, .Android, "", limits, max_height, allow_opus, allow_hdr)
}

@(private = "package")
query_param :: proc(url, key: string) -> (value: string, start, end: int, found: bool) {
	q := strings.index_byte(url, '?')
	if q < 0 {return "", 0, 0, false}
	pos := q + 1
	for pos < len(url) {
		amp := strings.index_byte(url[pos:], '&')
		seg_end := amp >= 0 ? pos + amp : len(url)
		if seg_end - pos > len(key) + 1 &&
		   url[pos:pos + len(key)] == key &&
		   url[pos + len(key)] == '=' {
			val_start := pos + len(key) + 1
			return url[val_start:seg_end], val_start, seg_end, true
		}
		if amp < 0 {break}
		pos = seg_end + 1
	}
	return "", 0, 0, false
}

// Signed-in TVHTML5 streams carrying an spc= token return HTTP 403 for ~4-5s
// after /player before the CDN activates them. Wait cleanly before handing the
// URL to the platform player so playback starts on the first byte.
@(private = "file")
wait_for_stream_ready :: proc(
	client: ^http.Client,
	url: string,
	stop_when: proc() -> bool,
) -> bool {
	t0 := time.now()
	for attempt in 0 ..< 24 {
		if stop_when != nil && stop_when() {return false}
		resp, err := http.request(
			client,
			url,
			headers = {"Range: bytes=0-0", "User-Agent: " + TV_SAMSUNG_AGENT},
			timeout_ms = 5000,
			follow_redirects = true,
		)
		status := resp.status
		delete(resp.body)
		if err == nil && (status == 206 || status == 200) {
			if attempt > 0 {
				log.infof(
					"youtube spc stream ready after %d attempts (%dms)",
					attempt + 1,
					int(time.duration_milliseconds(time.diff(t0, time.now()))),
				)
			}
			return true
		}
		if err != nil || status != 403 {return false}
		for _ in 0 ..< 5 {
			if stop_when != nil && stop_when() {return false}
			time.sleep(50 * time.Millisecond)
		}
	}
	return false
}

player_request :: proc(
	client: ^http.Client,
	id: string,
	profile: Profile,
	visitor_data: string = "",
	limits: []Video_Limit = nil,
	max_height: int = 0,
	allow_opus: bool = false,
	allow_hdr: bool = true,
) -> (
	Stream,
	Error,
) {
	profile_context := Client_Context {
		clientName        = "ANDROID",
		clientVersion     = ANDROID_VERSION,
		hl                = "en",
		gl                = "US",
		androidSdkVersion = 30,
		userAgent         = ANDROID_AGENT,
		osName            = "Android",
		osVersion         = "11",
	}
	signature_timestamp: i64
	#partial switch profile {
	case .TV_Samsung:
		sts, ready := prepare_player_solver(client)
		if !ready {return {}, .Unavailable}
		signature_timestamp = sts
		profile_context = {
			clientName    = "TVHTML5",
			clientVersion = TV_SAMSUNG_VERSION,
			hl            = "en",
			gl            = "US",
			deviceMake    = "Samsung",
			deviceModel   = "UKS9800",
			userAgent     = TV_SAMSUNG_AGENT,
			osName        = "Tizen",
			osVersion     = "2.4.0",
			visitorData   = visitor_data,
		}
	case .Android_VR:
		profile_context = {
			clientName        = "ANDROID_VR",
			clientVersion     = ANDROID_VR_VERSION,
			hl                = "en",
			gl                = "US",
			deviceMake        = "Oculus",
			deviceModel       = "Quest 3",
			androidSdkVersion = 32,
			userAgent         = ANDROID_VR_AGENT,
			osName            = "Android",
			osVersion         = "12L",
			visitorData       = visitor_data,
		}
	case .VisionOS:
		profile_context = {
			clientName    = "VISIONOS",
			clientVersion = VISIONOS_VERSION,
			hl            = "en",
			gl            = "US",
			deviceMake    = "Apple",
			deviceModel   = "RealityDevice17,1",
			userAgent     = VISIONOS_AGENT,
			osName        = "visionOS",
			osVersion     = "26.5.23O471",
			timeZone      = "UTC",
			visitorData   = visitor_data,
		}
	}
	Playback_Context :: struct {
		contentPlaybackContext: struct {
			signatureTimestamp: i64,
		},
	}
	playback_ctx: Maybe(Playback_Context)
	if signature_timestamp > 0 {
		playback_ctx = Playback_Context {
			contentPlaybackContext = {signatureTimestamp = signature_timestamp},
		}
	}
	request := struct {
		ctx:                         struct {
			client: Client_Context,
		} `json:"context"`,
		videoId:                     string,
		contentCheckOk, racyCheckOk: bool,
		playbackContext:             Maybe(Playback_Context) `json:",omitempty"`,
	} {
		ctx = {client = profile_context},
		videoId = id,
		contentCheckOk = true,
		racyCheckOk = true,
		playbackContext = playback_ctx,
	}
	body, err := json.marshal(request)
	if err != nil {return {}, .Invalid_Response}
	defer delete(body)
	response, error := api_post(client, "player", body, profile)
	if error != .None {return {}, error}
	defer delete(response.body)
	stream, parse_error := parse_player(
		string(response.body[:]),
		limits,
		max_height,
		allow_opus,
		allow_cipher = profile == .TV_Samsung,
		allow_hdr = allow_hdr,
	)
	if parse_error == .None {
		if profile == .TV_Samsung && !decipher_stream_urls(&stream) {
			stream_destroy(&stream)
			return {}, .Unavailable
		}
		#partial switch profile {
		case .TV_Samsung:
			stream.client = "tv_samsung"
		case .VisionOS:
			stream.client = "visionos"
		case .Android_VR:
			stream.client = "android_vr"
		case:
			stream.client = "android"
		}
	}
	return stream, parse_error
}

fetch_thumbnail :: proc(client: ^http.Client, url: string) -> (http.Response, http.Error) {
	return http.request(client, url, timeout_ms = 2000)
}

thumbnail :: proc(
	client: ^http.Client,
	id: string,
	stop_when: proc() -> bool = nil,
	fetch: proc(
		client: ^http.Client,
		url: string,
	) -> (
		http.Response,
		http.Error,
	) = fetch_thumbnail,
) -> (
	bytes: [dynamic]u8,
) {
	if !video_id_valid(id) {return nil}
	for size in ([]string{"maxresdefault", "hq720", "sddefault", "hqdefault"}) {
		for extension in ([]string{"webp", "jpg"}) {
			if stop_when != nil && stop_when() {return nil}
			path := extension == "webp" ? "vi_webp" : "vi"
			url := fmt.aprintf("https://i.ytimg.com/%s/%s/%s.%s", path, id, size, extension)
			response, err := fetch(client, url)
			delete(url)
			if err != nil {return nil}
			if response.status == 200 {return response.body}
			delete(response.body)
			if response.status != 404 {return nil}
		}
	}
	return nil
}
