package youtube

import "../http"
import "../model"
import "core:encoding/json"
import "core:mem"
import "core:strings"

tv_client_context :: proc(visitor_data: string = "") -> Client_Context {
	return {
		clientName = "TVHTML5",
		clientVersion = TV_VERSION,
		hl = "en",
		gl = "US",
		userAgent = TV_AGENT,
		visitorData = visitor_data,
	}
}

browse :: proc(
	client: ^http.Client,
	id: string,
	continuation: string = "",
	params: string = "",
	filter: string = "",
	visitor_data: string = "",
) -> (
	model.Catalog,
	Error,
	string,
) {
	if strings.has_prefix(id, "UC") {
		return channel_browse(client, id, params, continuation, filter, visitor_data)
	}
	request := struct {
		ctx:          struct {
			client: Client_Context,
		} `json:"context"`,
		browseId:     string `json:",omitempty"`,
		continuation: string `json:",omitempty"`,
	} {
		ctx = {client = tv_client_context(visitor_data)},
		browseId = continuation == "" ? id : "",
		continuation = continuation,
	}
	body, err := json.marshal(request)
	if err != nil {return {}, .Invalid_Response, ""}
	defer delete(body)
	channels_only := id == "FEchannels"
	response, error := api_post(client, "browse", body, .TV)
	if error == .None {
		defer delete(response.body)
		catalog, parse_error, visitor := parse_browse(
			string(response.body[:]),
			videos_only = id == "FEwhat_to_watch",
			channels_only = channels_only,
			subscriptions = id == "FEsubscriptions",
		)
		if !channels_only ||
		   continuation != "" ||
		   (parse_error == .None && len(catalog.videos) > 0) {
			return catalog, parse_error, visitor
		}
		model.catalog_destroy(&catalog)
		delete(visitor)
		// Some TVHTML5 accounts serve subscribed channels through /guide instead of FEchannels.
		if guide_catalog, guide_error, guide_visitor := subscribed_channels_guide(
			client,
			visitor_data,
		); guide_error == .None {
			return guide_catalog, .None, guide_visitor
		}
		return {}, parse_error, ""
	}
	if channels_only && continuation == "" {
		return subscribed_channels_guide(client, visitor_data)
	}
	return {}, error, ""
}

subscribed_channels_guide :: proc(
	client: ^http.Client,
	visitor_data: string = "",
) -> (
	model.Catalog,
	Error,
	string,
) {
	request := struct {
		ctx: struct {
			client: Client_Context,
		} `json:"context"`,
	} {
		ctx = {client = tv_client_context(visitor_data)},
	}
	body, err := json.marshal(request)
	if err != nil {return {}, .Invalid_Response, ""}
	defer delete(body)
	response, error := api_post(client, "guide", body, .TV)
	if error != .None {return {}, error, ""}
	defer delete(response.body)
	return parse_guide_channels(string(response.body[:]))
}

parse_guide_channels :: proc(
	data: string,
) -> (
	catalog: model.Catalog,
	error: Error,
	visitor: string,
) {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return {}, .Invalid_Response, ""}
	if field(value, "error") != nil {return {}, .Invalid_Response, ""}
	items := field(value, "items")
	if items == nil {return {}, .Invalid_Response, ""}
	if token, ok := field(field(value, "responseContext"), "visitorData").(json.String); ok {
		visitor = strings.clone(string(token))
	}
	if section := find_node(items, "guideSubscriptionsSectionRenderer"); section != nil {
		collect_channels(section, &catalog)
	}
	return
}

parse_browse :: proc(
	data: string,
	videos_only: bool = false,
	channels_only: bool = false,
	subscriptions: bool = false,
) -> (
	catalog: model.Catalog,
	error: Error,
	visitor: string,
) {
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	value, err := parse_json(data, &arena)
	if err != .None {return {}, .Invalid_Response, ""}
	contents := feed_contents(value)
	if contents == nil {return {}, .Invalid_Response, ""}
	if text, ok := field(field(value, "responseContext"), "visitorData").(json.String); ok {
		visitor = strings.clone(string(text))
	}
	if channels_only {
		collect_channels(contents, &catalog)
	} else {
		collect_tiles(contents, &catalog, videos_only, subscriptions)
	}
	catalog.continuation = browse_continuation(contents)
	return
}

@(private = "file")
append_channel_card :: proc(catalog: ^model.Catalog, id, title, avatar_url, meta: string) {
	if !strings.has_prefix(id, "UC") || title == "" {return}
	for existing in catalog.videos {
		if existing.browse_id == id {return}
	}
	append(
		&catalog.videos,
		model.Video {
			browse_id = strings.clone(id),
			title = strings.clone(title),
			avatar_url = strings.clone(avatar_url),
			meta = strings.clone(meta),
		},
	)
}

@(private = "file")
join_meta_parts :: proc(parts: []string) -> string {
	clean: [dynamic]string
	defer delete(clean)
	for part in parts {
		trimmed := strings.trim_space(part)
		if trimmed != "" && trimmed != "•" {append(&clean, trimmed)}
	}
	return strings.join(clean[:], " · ")
}

collect_channels :: proc(value: json.Value, catalog: ^model.Catalog) {
	#partial switch item in value {
	case json.Array:
		for child in item {collect_channels(child, catalog)}
	case json.Object:
		if item["adSlotRenderer"] != nil || item["inFeedAdLayoutRenderer"] != nil {return}
		if tab := item["tabRenderer"]; tab != nil {
			selected, _ := field(tab, "selected").(json.Boolean)
			if bool(selected) && field(tab, "content") != nil {
				collect_channels(field(tab, "content"), catalog)
				return
			}
			id, _ := field(
				field(field(tab, "endpoint"), "browseEndpoint"),
				"browseId",
			).(json.String)
			if strings.has_prefix(string(id), "UC") {
				title, _ := field(tab, "title").(json.String)
				avatar := largest_image(field(field(tab, "thumbnail"), "thumbnails"))
				defer delete(avatar)
				append_channel_card(catalog, string(id), string(title), avatar, "")
			}
			return
		}
		if tile := item["tileRenderer"]; tile != nil {
			command := field(tile, "onSelectCommand")
			if command == nil {command = field(tile, "navigationEndpoint")}
			id, _ := field(field(command, "browseEndpoint"), "browseId").(json.String)
			if !strings.has_prefix(string(id), "UC") {return}
			metadata := field(field(tile, "metadata"), "tileMetadataRenderer")
			title := text(field(metadata, "title"))
			defer delete(title)
			header := field(field(tile, "header"), "tileHeaderRenderer")
			avatar := largest_image(field(field(header, "thumbnail"), "thumbnails"))
			if avatar == "" {
				delete(avatar)
				avatar = largest_image(field(field(header, "channelThumbnail"), "thumbnails"))
			}
			if avatar == "" {
				delete(avatar)
				avatar = card_avatar(tile)
			}
			defer delete(avatar)
			parts: [dynamic]string
			defer {
				for part in parts {delete(part)}
				delete(parts)
			}
			lines, _ := field(metadata, "lines").(json.Array)
			for line in lines {
				items, _ := field(field(line, "lineRenderer"), "items").(json.Array)
				for entry in items {
					label := text(field(field(entry, "lineItemRenderer"), "text"))
					if label != "" {append(&parts, label)}
				}
			}
			meta := join_meta_parts(parts[:])
			defer delete(meta)
			append_channel_card(catalog, string(id), title, avatar, meta)
			return
		}
		for key in ([3]string{"gridChannelRenderer", "channelRenderer", "compactChannelRenderer"}) {
			if node := item[key]; node != nil {
				id, _ := field(node, "channelId").(json.String)
				if id == "" {
					id, _ = field(
						field(field(node, "navigationEndpoint"), "browseEndpoint"),
						"browseId",
					).(json.String)
				}
				if !strings.has_prefix(string(id), "UC") {return}
				title := text(field(node, "title"))
				if title == "" {delete(title); title = text(field(node, "displayName"))}
				defer delete(title)
				avatar := largest_image(field(field(node, "thumbnail"), "thumbnails"))
				defer delete(avatar)
				subs := text(field(node, "subscriberCountText"))
				videos := text(field(node, "videoCountText"))
				defer {delete(subs); delete(videos)}
				meta := join_meta_parts([]string{subs, videos})
				defer delete(meta)
				append_channel_card(catalog, string(id), title, avatar, meta)
				return
			}
		}
		if lockup, ok := item["lockupViewModel"].(json.Object); ok {
			kind, _ := lockup["contentType"].(json.String)
			if kind != "LOCKUP_CONTENT_TYPE_CHANNEL" {return}
			id, _ := lockup["contentId"].(json.String)
			if !strings.has_prefix(string(id), "UC") {return}
			lockup_meta := field(lockup["metadata"], "lockupMetadataViewModel")
			title, _ := field(field(lockup_meta, "title"), "content").(json.String)
			avatar := card_avatar(lockup["contentImage"])
			if avatar == "" {
				delete(avatar)
				thumb := find_node(lockup["contentImage"], "thumbnailViewModel")
				avatar = largest_image(field(field(thumb, "image"), "sources"))
			}
			defer delete(avatar)
			parts: [dynamic]string
			defer delete(parts)
			rows, _ := field(
				field(field(lockup_meta, "metadata"), "contentMetadataViewModel"),
				"metadataRows",
			).(json.Array)
			for row in rows {
				row_parts, _ := field(row, "metadataParts").(json.Array)
				for part in row_parts {
					label, _ := field(field(part, "text"), "content").(json.String)
					if label != "" {append(&parts, string(label))}
				}
			}
			meta := join_meta_parts(parts[:])
			defer delete(meta)
			append_channel_card(catalog, string(id), string(title), avatar, meta)
			return
		}
		if entry := item["guideEntryRenderer"]; entry != nil {
			endpoint := field(entry, "navigationEndpoint")
			id, _ := field(field(endpoint, "browseEndpoint"), "browseId").(json.String)
			if !strings.has_prefix(string(id), "UC") {return}
			title := text(field(entry, "formattedTitle"))
			defer delete(title)
			avatar := largest_image(field(field(entry, "thumbnail"), "thumbnails"))
			defer delete(avatar)
			append_channel_card(catalog, string(id), title, avatar, "")
			return
		}
		for _, child in item {collect_channels(child, catalog)}
	}
}

@(private = "file")
is_chronological_shelf :: proc(row: json.Value) -> bool {
	retain, _ := field(
		field(field(row, "shelfRenderer"), "tvhtml5Metadata"),
		"retainShelfIndex",
	).(json.Boolean)
	return bool(retain)
}

collect_tiles :: proc(
	value: json.Value,
	catalog: ^model.Catalog,
	videos_only: bool = false,
	subscriptions: bool = false,
) {
	#partial switch item in value {
	case json.Array:
		for child in item {collect_tiles(child, catalog, videos_only, subscriptions)}
	case json.Object:
		// Ads and navigation tabs are not feed cards. Only the selected tab's
		// content is a feed; its sibling tabs can contain unrelated channel data.
		if item["adSlotRenderer"] != nil || item["inFeedAdLayoutRenderer"] != nil {return}
		if shelf := item["shelfRenderer"]; shelf != nil {
			kind, _ := field(shelf, "tvhtml5ShelfRendererType").(json.String)
			if kind == "TVHTML5_SHELF_RENDERER_TYPE_SHORTS" {return}
		}
		if section := item["sectionListRenderer"]; section != nil && subscriptions {
			if rows, ok := field(section, "contents").(json.Array); ok {
				has_chronological := false
				for row in rows {if is_chronological_shelf(row) {has_chronological = true; break}}
				if has_chronological {
					for row in rows {
						if is_chronological_shelf(row) {
							collect_tiles(row, catalog, videos_only, subscriptions)
						}
					}
					return
				}
			}
		}
		if tab := item["tabRenderer"]; tab != nil {
			selected, _ := field(tab, "selected").(json.Boolean)
			if bool(
				selected,
			) {collect_tiles(field(tab, "content"), catalog, videos_only, subscriptions)}
			return
		}
		if tile := item["tileRenderer"]; tile != nil {
			card := parse_tile(tile, videos_only)
			if card.id == "" && card.browse_id == "" {return}
			for existing in catalog.videos {
				if existing.id == card.id && existing.browse_id == card.browse_id {
					model.video_destroy(&card)
					return
				}
			}
			append(&catalog.videos, card)
			return
		}
		for _, child in item {collect_tiles(child, catalog, videos_only, subscriptions)}
	}
}

parse_tile :: proc(tile: json.Value, videos_only: bool) -> (card: model.Video) {
	command := field(tile, "onSelectCommand")
	id, _ := field(field(command, "watchEndpoint"), "videoId").(json.String)
	browse_id, _ := field(field(command, "browseEndpoint"), "browseId").(json.String)
	playlist := strings.has_prefix(string(browse_id), "VL")
	if playlist && videos_only {return}
	if !playlist && !video_id_valid(string(id)) {return}
	header := field(field(tile, "header"), "tileHeaderRenderer")
	stamp: string
	overlays, _ := field(header, "thumbnailOverlays").(json.Array)
	for overlay in overlays {
		if status := field(overlay, "thumbnailOverlayTimeStatusRenderer"); status != nil {
			stamp = text(field(status, "text"))
			break
		}
	}
	ms := playlist ? 0 : duration(stamp)
	if !playlist && ms <= 0 {delete(stamp); return}
	metadata := field(field(tile, "metadata"), "tileMetadataRenderer")
	title := text(field(metadata, "title"))
	if title == "" {delete(stamp); return}
	card = {
		id              = strings.clone(string(id)),
		watched_percent = playlist ? 0 : watched_percent(field(header, "thumbnailOverlays")),
		watch_later     = watch_later_state(field(header, "thumbnailOverlays")),
		browse_id       = playlist ? strings.clone(string(browse_id)) : "",
		title           = title,
		duration_label  = stamp,
		duration_ms     = ms,
	}
	if !playlist {read_resume_position(&card, command)}
	labels: [dynamic]string
	defer {
		for label in labels {delete(label)}
		delete(labels)
	}
	lines, _ := field(metadata, "lines").(json.Array)
	for line in lines {
		items, _ := field(field(line, "lineRenderer"), "items").(json.Array)
		for item in items {
			label := text(field(field(item, "lineItemRenderer"), "text"))
			if label != "" {append(&labels, label)}
		}
	}
	fill_card_labels(&card, labels[:])
	card.actions = parse_card_actions(field(tile, "onLongPressCommand"))
	card.avatar_url = card_avatar(metadata)
	thumbnails, _ := field(field(header, "thumbnail"), "thumbnails").(json.Array)
	for thumbnail in thumbnails {
		if url, ok := field(thumbnail, "url").(json.String);
		   ok && strings.has_prefix(string(url), "https://") {
			card.thumbnail_url = string(url)
		}
	}
	card.thumbnail_url = strings.clone(card.thumbnail_url)
	return
}

browse_continuation :: proc(value: json.Value) -> string {
	#partial switch item in value {
	case json.Array:
		for child in item {
			if token := browse_continuation(child); token != "" {return token}
		}
	case json.Object:
		if item["adSlotRenderer"] != nil ||
		   item["tileRenderer"] != nil ||
		   item["gridChannelRenderer"] != nil ||
		   item["channelRenderer"] != nil ||
		   item["compactChannelRenderer"] != nil ||
		   item["lockupViewModel"] != nil ||
		   item["chipViewModel"] != nil ||
		   item["listItemViewModel"] != nil ||
		   item["menuRenderer"] != nil {return ""}
		if node := item["continuationItemRenderer"]; node != nil {
			token, _ := field(
				field(field(node, "continuationEndpoint"), "continuationCommand"),
				"token",
			).(json.String)
			return strings.clone(string(token))
		}
		if tab := item["tabRenderer"]; tab != nil {
			selected, _ := field(tab, "selected").(json.Boolean)
			if bool(selected) {return browse_continuation(field(tab, "content"))}
			return ""
		}
		continuations, _ := item["continuations"].(json.Array)
		for entry in continuations {
			if token, ok := field(
				   field(entry, "nextContinuationData"),
				   "continuation",
			   ).(json.String); ok {
				return strings.clone(string(token))
			}
		}
		for _, child in item {
			if token := browse_continuation(child); token != "" {return token}
		}
	}
	return ""
}
