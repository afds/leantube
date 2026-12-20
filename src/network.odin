package main

import "./model"
import sb "./sponsorblock"
import yt "./youtube"
import "core:log"
import "core:strings"
import "core:sync/chan"
import sdl "vendor:sdl3"

Image_Request :: struct {
	source:         string,
	index:          int,
	target:         i32,
	page, playback: u32,
	cached:         bool,
}

Network_Request :: struct {
	kind:           enum {
		Search,
		Browse,
		Resolve,
		Use_Account,
		Account_Avatar,
		Login_Start,
		Login_Poll,
		Card_Action,
		Card_Membership,
		Channel_Subscription,
		Channel_Subscribe,
		Watch_History,
		Subtitles,
	},
	page, playback: u32,
	position_ms:    f64,
	history_start:  f64,
	finished:       bool,
	start_paused:   bool,
	subscribe:      bool,
	text:           string,
	continuation:   string,
	params, filter: string,
	index:          int,
	max_height:     int,
	allow_hdr:      bool,
	account:        u32,
	auth_token:     Auth_Token,
	action:         model.Card_Action,
}
Network_Result :: struct {
	kind:           enum {
		Catalog,
		Cover,
		Channel_Avatar,
		Stream,
		Sponsor_Segments,
		Account,
		Account_Avatar,
		Login_Code,
		Login_Waiting,
		Login_Authorized,
		Login_Error,
		Card_Action,
		Card_Membership,
		Channel_Subscription,
		Channel_Subscribe,
		Subtitles,
	},
	page, playback: u32,
	position_ms:    f64,
	start_paused:   bool,
	index:          int,
	append:         bool,
	error:          yt.Error,
	catalog:        model.Catalog,
	// Cover pixels are decoded by the worker; only texture upload uses the UI.
	surface:        ^sdl.Surface,
	image_source:   string,
	stream:         yt.Stream,
	segments:       [dynamic]sb.Segment,
	cues:           [dynamic]yt.Subtitle_Cue,
	login_code:     string,
	login_url:      string,
	login_message:  string,
	login_interval: int,
	auth_token:     Auth_Token,
	account:        u32,
	actions:        [dynamic]model.Card_Action,
	subscribed:     model.Subscription_State,
}
network_requests: chan.Chan(Network_Request)
network_results: chan.Chan(Network_Result)
network_event: sdl.EventType
page, playback: u32
search_loading: bool
resolving: bool
stream_width, stream_height: int
playback_requested_at: u64
playback_limits: [4]yt.Video_Limit
allow_opus_audio: bool
// Set after the decoder rejects an HDR stream; later videos use SDR this session.
hdr_unsupported: bool
// Bumped whenever the catalog contents change, so fitted card labels rebuild.
catalog_revision: int

sponsor_segments: [dynamic]sb.Segment
account_revision: u32

free_network_request :: proc(request: ^Network_Request) {
	delete(request.text)
	delete(request.continuation)
	delete(request.params); delete(request.filter)
	model.card_action_destroy(&request.action)
	free_auth_token(&request.auth_token)
	request^ = {}
}

free_network_result :: proc(result: ^Network_Result) {
	model.catalog_destroy(&result.catalog)
	model.card_actions_destroy(&result.actions)
	sdl.DestroySurface(result.surface)
	delete(result.image_source)
	yt.stream_destroy(&result.stream)
	delete(result.segments)
	yt.subtitle_cues_destroy(&result.cues)
	delete(result.login_code)
	delete(result.login_url)
	delete(result.login_message)
	free_auth_token(&result.auth_token)
	result^ = {}
}
post_network_result :: proc(result: Network_Result) -> bool {
	if !chan.send(network_results, result) {
		result := result
		free_network_result(&result)
		return false
	}
	event: sdl.Event
	event.type = network_event
	_ = sdl.PushEvent(&event)
	return true
}
network_stopping :: proc() -> bool {return chan.is_closed(network_requests)}

submit_network :: proc(request: Network_Request) -> bool {
	if chan.try_send(network_requests, request) {return true}
	// Reject overload without reordering account-dependent commands.
	request := request
	free_network_request(&request)
	return false
}

// Background reports must not discard foreground navigation or account commands.
queue_watch_history :: proc(
	id: string,
	start, position: f64,
	account, generation: u32,
	finished: bool,
) -> bool {
	return submit_network(
		{
			kind = .Watch_History,
			text = strings.clone(id),
			account = account,
			playback = generation,
			history_start = start,
			position_ms = position * 1000,
			finished = finished,
		},
	)
}

resolve_selected :: proc(position_ms: f64 = 0, start_paused: bool = false) {
	if selected < 0 || selected >= len(catalog.videos) {return}
	clear_player_channel()
	playback += 1
	playback_requested_at = sdl.GetTicks()
	resolving = true
	browsing = false
	loaded = false
	stream_width, stream_height = 0, 0
	notice = ""
	dirty = true
	delete(sponsor_segments); sponsor_segments = nil
	video := catalog.videos[selected]
	clear_player_qualities()
	duration_ms = video.duration_ms
	timeline = {
		position_ms    = position_ms,
		seek_target_ms = -1,
	}
	seek_pending = {}
	paused = start_paused
	card_avatar: ^sdl.Texture
	if video.cover_index >= 0 && video.cover_index < len(card_avatars) {
		card_avatar = card_avatars[video.cover_index]
	}
	show_player_channel(model.video_channel_id(video), card_avatar)
	if !submit_network(
		{
			kind = .Resolve,
			page = page,
			playback = playback,
			position_ms = position_ms,
			start_paused = start_paused,
			max_height = config_default_max_height(),
			allow_hdr = !hdr_unsupported,
			text = strings.clone(catalog.videos[selected].id),
		},
	) {
		resolving = false; browsing = true; show_notice("Network unavailable")
	}
}

apply_stream :: proc(renderer: ^sdl.Renderer, result: ^Network_Result) {
	if browsing || return_to_grid || !resolving || result.playback != playback {return}
	resolving = false
	if result.error != .None {
		browsing = true
		show_notice(
			result.error == .No_Direct_Stream ? "YouTube did not provide a supported direct stream" : "Could not load video",
		)
	} else {
		stream_width, stream_height = result.stream.width, result.stream.height
		delete(sponsor_segments)
		sponsor_segments = result.segments
		result.segments = nil
		if result.stream.title != "" {
			if result.stream.title != catalog.videos[selected].title {labels_release()}
			delete(catalog.videos[selected].title)
			catalog.videos[selected].title = result.stream.title
			result.stream.title = ""
		}
		if result.stream.channel_id != player_channel_id {
			clear_player_channel()
			show_player_channel(result.stream.channel_id)
		}
		set_player_stream_qualities(&result.stream)
		log.infof("stream client=%s", result.stream.client)
		load_video(result.stream, renderer, result.position_ms, result.start_paused)
		show_player_controls()
	}
	dirty = true
}

// Show the card's small avatar at once, if there is one. The larger avatar
// replaces it. Its disk cache uses the channel ID.
show_player_channel :: proc(channel_id: string, placeholder: ^sdl.Texture = nil) {
	if channel_id == "" {return}
	player_channel_id = strings.clone(channel_id)
	if placeholder != nil {placeholder.refcount += 1; player_channel_avatar = placeholder}
	request := [1]Image_Request {
		{
			source = strings.clone(channel_id),
			index = -1,
			target = 2 * PLAYER_AVATAR_SIZE,
			page = page,
			playback = playback,
		},
	}
	queue_images(request[:], false)
}

poll_network :: proc(renderer: ^sdl.Renderer) {
	// Bound image uploads per frame so input is still serviced during loading.
	uploads := 0
	for uploads < 2 {
		result, ok := chan.try_recv(network_results)
		if !ok {break}
		defer free_network_result(&result)
		#partial switch result.kind {
		case .Account_Avatar,
		     .Account,
		     .Login_Code,
		     .Login_Waiting,
		     .Login_Authorized,
		     .Login_Error:
			if result.surface != nil {uploads += 1}
			apply_auth_result(renderer, &result)
		case:
			if result.page != page {continue}
			#partial switch result.kind {
			case .Card_Action, .Card_Membership:
				apply_card_result(&result)
			case .Channel_Subscription, .Channel_Subscribe:
				apply_channel_subscription(&result)
			case .Catalog:
				apply_catalog(&result)
			case .Cover, .Channel_Avatar:
				if result.surface != nil {uploads += 1}
				apply_image(renderer, &result)
			case .Stream:
				apply_stream(renderer, &result)
			case .Sponsor_Segments:
				if !browsing && !return_to_grid && result.playback == playback {
					delete(sponsor_segments)
					sponsor_segments = result.segments
					result.segments = nil
					if player_controls_visible() {dirty = true}
				}
			case .Subtitles:
				apply_subtitles_result(&result)
			}
		}
	}
	if chan.len(network_results) > 0 && u32(network_event) != 0 {
		event: sdl.Event
		event.type = network_event
		_ = sdl.PushEvent(&event)
	}
}
