package main

import clay "../vendor/clay"
import "./model"
import "core:strings"
import sdl "vendor:sdl3"

CARD_AVATAR_SIZE :: 32
PLAYER_AVATAR_SIZE :: 48
CHANNEL_AVATAR_SIZE :: 96

channel_avatar: ^sdl.Texture
card_avatars: [dynamic]^sdl.Texture
player_channel_id: string
player_channel_avatar: ^sdl.Texture

clear_player_channel :: proc() {
	delete(player_channel_id); player_channel_id = ""
	if player_channel_avatar != nil {
		sdl.DestroyTexture(player_channel_avatar)
		player_channel_avatar = nil
	}
}

open_player_channel :: proc() {
	if player_channel_id == "" {return}
	stop_playback()
	// start_browse copies the ID before clear_catalog releases it.
	start_browse(player_channel_id)
}

avatar_button :: proc(
	id: clay.ElementId,
	texture: ^sdl.Texture,
	size: f32,
	inset: u16,
	hover_alpha: f32 = 255,
) {
	button_size := scaled(size + 2 * f32(inset))
	hover_color := COLOR_TRACK
	hover_color[3] = hover_alpha
	if clay.UI(id)(
	{
		layout = {
			sizing = {
				width = clay.SizingFixed(button_size),
				height = clay.SizingFixed(button_size),
			},
			padding = clay.PaddingAll(spacing(inset)),
		},
		backgroundColor = pointer_hovered(id) ? hover_color : clay.Color{},
		cornerRadius = clay.CornerRadiusAll(scaled(f32(inset) * 2)),
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {
					width = clay.SizingFixed(scaled(size)),
					height = clay.SizingFixed(scaled(size)),
				},
			},
			image = {imageData = rawptr(texture)},
			backgroundColor = texture == nil ? COLOR_SURFACE : clay.Color{},
			cornerRadius = clay.CornerRadiusAll(scaled(size / 2)),
		},
		) {}
	}
}

channel_focus: bool
channel_cursor: int
channel_sort_open: bool
channel_sort_cursor: int
channel_sub_waiting: bool

browse_params, browse_filter: string
restore_selected: int = -1

MAX_BROWSE_HISTORY :: 50

Browse_Location :: struct {
	id, query, params, filter: string,
	rail:                      Navigation,
	selected:                  int,
}
browse_history: [dynamic]Browse_Location
browse_forward: [dynamic]Browse_Location

free_browse_location :: proc(location: ^Browse_Location) {
	delete(location.id); delete(location.query); delete(location.params); delete(location.filter)
	location^ = {}
}

@(private = "file")
clear_browse_stack :: proc(stack: ^[dynamic]Browse_Location) {
	for &location in stack^ {free_browse_location(&location)}
	delete(stack^)
	stack^ = nil
}

clear_browse_history :: proc() {
	clear_browse_stack(&browse_history)
	clear_browse_stack(&browse_forward)
}

@(private = "file")
current_browse_location :: proc() -> Browse_Location {
	return {
		id = strings.clone(browse_id),
		query = strings.clone(catalog.query),
		params = strings.clone(browse_params),
		filter = strings.clone(browse_filter),
		rail = rail_active,
		selected = selected,
	}
}

@(private = "file")
push_browse_location :: proc(stack: ^[dynamic]Browse_Location, loc: Browse_Location) {
	if len(stack^) >= MAX_BROWSE_HISTORY {
		free_browse_location(&stack[0])
		ordered_remove(stack, 0)
	}
	append(stack, loc)
}

remember_browse :: proc() {
	clear_browse_stack(&browse_forward)
	push_browse_location(&browse_history, current_browse_location())
}

@(private = "file")
step_browse_history :: proc(from, to: ^[dynamic]Browse_Location) -> bool {
	if len(from^) == 0 {return false}
	if browse_id != "" || catalog.query != "" {
		push_browse_location(to, current_browse_location())
	}
	location := pop(from)
	defer free_browse_location(&location)
	rail_active = location.rail
	rail_cursor = location.rail
	if location.id == "" {start_search(location.query, true)} else {
		start_browse(location.id, location.params, location.filter, false)
	}
	restore_selected = location.selected
	return true
}

browse_back :: proc() -> bool {
	return step_browse_history(&browse_history, &browse_forward)
}

browse_go_forward :: proc() -> bool {
	return step_browse_history(&browse_forward, &browse_history)
}

channel_subscribe_visible :: proc() -> bool {
	return signed_in && catalog.channel.id != "" && catalog.channel.subscribed != .Unknown
}

@(private = "file")
channel_subscribe_index :: proc() -> int {
	return len(catalog.channel.tabs) + (len(catalog.channel.sorts) > 0 ? 1 : 0)
}

@(private = "file")
channel_bar_count :: proc() -> int {
	return channel_subscribe_index() + (channel_subscribe_visible() ? 1 : 0)
}

request_channel_subscription :: proc() {
	if !signed_in || catalog.channel.id == "" {return}
	_ = submit_network(
		{kind = .Channel_Subscription, page = page, text = strings.clone(catalog.channel.id)},
	)
}

toggle_channel_subscription :: proc() {
	if !channel_subscribe_visible() || channel_sub_waiting {return}
	subscribe := catalog.channel.subscribed != .Subscribed
	channel_sub_waiting = true
	dirty = true
	if !submit_network(
		{
			kind = .Channel_Subscribe,
			page = page,
			text = strings.clone(catalog.channel.id),
			subscribe = subscribe,
		},
	) {
		channel_sub_waiting = false
		show_notice("Network unavailable")
	}
}

apply_channel_subscription :: proc(result: ^Network_Result) {
	if result.kind == .Channel_Subscribe {channel_sub_waiting = false}
	if result.error != .None {
		if result.kind == .Channel_Subscribe {
			show_notice("Could not update subscription")
		}
		dirty = true
		return
	}
	if result.subscribed != .Unknown {
		catalog.channel.subscribed = result.subscribed
		if result.kind == .Channel_Subscribe {
			show_notice(result.subscribed == .Subscribed ? "Subscribed" : "Unsubscribed")
		}
	}
	dirty = true
}

@(private = "file")
channel_active_sort_index :: proc() -> int {
	for sort, i in catalog.channel.sorts {
		if sort.selected {return i}
	}
	return 0
}

open_channel_sort :: proc() {
	if len(catalog.channel.sorts) == 0 {return}
	channel_sort_open = true
	channel_sort_cursor = channel_active_sort_index()
	dirty = true
}

close_channel_sort :: proc() {
	if !channel_sort_open {return}
	channel_sort_open = false
	dirty = true
}

activate_channel_sort :: proc(sort_index: int) {
	if search_loading {return}
	if sort_index < 0 || sort_index >= len(catalog.channel.sorts) {return}
	channel_sort_open = false
	option := catalog.channel.sorts[sort_index]
	if option.selected && notice == "" {dirty = true; return}
	for &sort, i in catalog.channel.sorts {sort.selected = i == sort_index}
	start_browse(browse_id, browse_params, option.token, false)
	channel_focus = !touch_mode
	channel_cursor = len(catalog.channel.tabs)
}

activate_channel_option :: proc(index: int) {
	if search_loading {return}
	tabs := len(catalog.channel.tabs)
	if index < 0 || index >= tabs + len(catalog.channel.sorts) {return}
	if index < tabs {
		channel_sort_open = false
		option := catalog.channel.tabs[index]
		if option.selected && notice == "" {return}
		start_browse(browse_id, option.params, "", false)
		channel_focus = !touch_mode
		channel_cursor = index
	} else {
		activate_channel_sort(index - tabs)
	}
}

channel_key :: proc(code: sdl.Keycode) -> bool {
	if channel_sort_open {
		sorts := len(catalog.channel.sorts)
		if sorts == 0 {close_channel_sort(); return false}
		switch code {
		case sdl.K_UP:
			channel_sort_cursor = max(0, channel_sort_cursor - 1)
		case sdl.K_DOWN:
			channel_sort_cursor = min(sorts - 1, channel_sort_cursor + 1)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			activate_channel_sort(channel_sort_cursor)
		case sdl.K_ESCAPE, sdl.K_AC_BACK, sdl.K_LEFT:
			close_channel_sort()
		case:
			return true
		}
		dirty = true
		return true
	}
	count := channel_bar_count()
	if count == 0 {return false}
	if !channel_focus {
		if code != sdl.K_UP || selected >= grid_columns {return false}
		channel_focus = true
		channel_cursor = clamp(channel_cursor, 0, count - 1)
	} else {
		switch code {
		case sdl.K_LEFT:
			if channel_cursor == 0 {
				channel_focus = false
				rail_focus = true
				rail_cursor = rail_active
			} else {channel_cursor -= 1}
		case sdl.K_RIGHT:
			channel_cursor = min(count - 1, channel_cursor + 1)
		case sdl.K_DOWN:
			channel_focus = false
			library_focus_pending = true
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if channel_cursor < len(catalog.channel.tabs) {
				activate_channel_option(channel_cursor)
			} else if len(catalog.channel.sorts) > 0 &&
			   channel_cursor == len(catalog.channel.tabs) {
				open_channel_sort()
			} else if channel_subscribe_visible() && channel_cursor == channel_subscribe_index() {
				toggle_channel_subscription()
			}
		case:
			return false
		}
	}
	dirty = true
	return true
}

channel_pointer :: proc(activate: bool) -> bool {
	if channel_sort_open {
		for _, i in catalog.channel.sorts {
			if pointer_hit(clay.ID("channel-sort-option", u32(i))) {
				channel_sort_cursor = i
				if activate {activate_channel_sort(i)}
				return true
			}
		}
		if pointer_hit(clay.ID("channel-sort")) {
			if activate {close_channel_sort()}
			return true
		}
		if activate &&
		   pointer_outside(clay.ID("channel-sort-menu")) &&
		   pointer_outside(clay.ID("channel-sort")) {
			close_channel_sort()
		}
		return true
	}
	// Never enable D-pad channel_focus on mouse hover; hover uses subtle neutral tint only.
	for _, i in catalog.channel.tabs {
		if !pointer_hit(clay.ID("channel-option", u32(i))) {continue}
		if activate {
			rail_focus = false
			channel_cursor = i
			activate_channel_option(i)
			channel_focus = false
		}
		return true
	}
	if len(catalog.channel.sorts) > 0 && pointer_hit(clay.ID("channel-sort")) {
		if activate {
			rail_focus = false
			channel_cursor = len(catalog.channel.tabs)
			channel_focus = false
			open_channel_sort()
		}
		return true
	}
	if channel_subscribe_visible() && pointer_hit(clay.ID("channel-subscribe")) {
		if activate {
			rail_focus = false
			channel_focus = false
			toggle_channel_subscription()
		}
		return true
	}
	return false
}

@(private = "file")
channel_tab_button :: proc(option: model.Channel_Option, index: int, compact: bool) {
	id := clay.ID("channel-option", u32(index))
	focused := !touch_mode && channel_focus && !channel_sort_open && channel_cursor == index
	hovered := pointer_hovered(id)
	height := scaled(compact ? 64 : 56)
	ring := spacing(3)
	text_color := option.selected || hovered || focused ? COLOR_TEXT : COLOR_MUTED
	inner_bg := focused ? COLOR_HOVER : (hovered ? COLOR_SURFACE : clay.Color{})
	if clay.UI(id)(
	{
		layout = {
			sizing = {height = clay.SizingFixed(height)},
			layoutDirection = .TopToBottom,
			childAlignment = {x = .Center},
			childGap = spacing(6),
		},
	},
	) {
		// Outer ring gives D-pad focus the same neutral outline language as the navigation rail,
		// while mouse hover stays an understated surface tint with zero shape jump.
		if clay.UI()(
		{
			layout = {sizing = {height = clay.SizingGrow({})}, padding = clay.PaddingAll(ring)},
			backgroundColor = focused ? COLOR_TEXT : clay.Color{},
			cornerRadius = clay.CornerRadiusAll(scaled(10)),
		},
		) {
			if clay.UI()(
			{
				layout = {
					sizing = {height = clay.SizingGrow({})},
					padding = padding(compact ? 12 : 16, compact ? 12 : 16, 0, 0),
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = inner_bg,
				cornerRadius = clay.CornerRadiusAll(max(0, scaled(10) - f32(ring))),
			},
			) {label(option.label, .Small, text_color)}
		}
		// Underline bar stays intact across default, hover, and focus (Android TV tabs spec).
		if clay.UI()(
		{
			layout = {
				sizing = {
					width = clay.SizingGrow({}),
					height = clay.SizingFixed(max(2, scaled(3))),
				},
			},
			backgroundColor = option.selected ? COLOR_TEXT : clay.Color{},
			cornerRadius = clay.CornerRadiusAll(scaled(2)),
		},
		) {}
	}
}

@(private = "file")
channel_sort_button :: proc(compact: bool) {
	if len(catalog.channel.sorts) == 0 {return}
	id := clay.ID("channel-sort")
	sort_idx := channel_active_sort_index()
	active_label := catalog.channel.sorts[sort_idx].label
	focused :=
		!touch_mode &&
		channel_focus &&
		!channel_sort_open &&
		channel_cursor == len(catalog.channel.tabs)
	hovered := pointer_hovered(id)
	ring := spacing(3)
	height := scaled(compact ? 56 : 48) + 2 * f32(ring)
	inner_bg := channel_sort_open || hovered || focused ? COLOR_HOVER : COLOR_SURFACE
	if clay.UI(id)(
	{
		layout = {sizing = {height = clay.SizingFixed(height)}, padding = clay.PaddingAll(ring)},
		backgroundColor = focused ? COLOR_TEXT : clay.Color{},
		cornerRadius = clay.CornerRadiusAll(height / 2),
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {height = clay.SizingGrow({})},
				padding = padding(14, 12, 0, 0),
				childGap = spacing(8),
				childAlignment = {x = .Center, y = .Center},
			},
			backgroundColor = inner_bg,
			cornerRadius = clay.CornerRadiusAll(max(0, height / 2 - f32(ring))),
		},
		) {
			icon(.Move_Vertical, 18, &TINT_MUTED)
			label(active_label, .Small, COLOR_TEXT)
			icon(.Chevron_Down, 18, &TINT_MUTED)
		}
	}
}

channel_sort_menu_layout :: proc() {
	if !channel_sort_open || len(catalog.channel.sorts) == 0 {return}
	active_idx := channel_active_sort_index()
	radius := scaled(16)
	if clay.UI(clay.ID("channel-sort-menu"))(
	{
		layout = {sizing = {width = clay.SizingFixed(scaled(240))}, padding = clay.PaddingAll(1)},
		userData = &POPUP_SHADOW,
		backgroundColor = COLOR_BORDER,
		cornerRadius = clay.CornerRadiusAll(radius),
		floating = {
			attachTo = .ElementWithId,
			parentId = clay.ID("channel-sort").id,
			attachment = {element = .RightTop, parent = .RightBottom},
			offset = {0, scaled(8)},
			zIndex = 11,
		},
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {width = clay.SizingGrow({})},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(spacing(8)),
				childGap = spacing(4),
			},
			backgroundColor = COLOR_SURFACE,
			cornerRadius = clay.CornerRadiusAll(max(0, radius - 1)),
		},
		) {
			for sort, i in catalog.channel.sorts {
				id := clay.ID("channel-sort-option", u32(i))
				focused := !touch_mode && channel_sort_cursor == i
				hovered := pointer_hovered(id)
				selected := i == active_idx
				bg := focused ? COLOR_TEXT : (hovered ? COLOR_HOVER : COLOR_SURFACE)
				fg := focused ? COLOR_BACKGROUND : (selected ? COLOR_TEXT : COLOR_MUTED)
				if clay.UI(id)(
				{
					layout = {
						sizing = {
							width = clay.SizingGrow({}),
							height = clay.SizingFixed(scaled(mobile_device ? 68 : 52)),
						},
						padding = padding(14, 14, 0, 0),
						childGap = spacing(10),
						childAlignment = {y = .Center},
					},
					backgroundColor = bg,
					cornerRadius = clay.CornerRadiusAll(scaled(10)),
				},
				) {
					if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {
						label(sort.label, .Small, fg)
					}
					if selected {
						icon(.Check, 20, focused ? &TINT_DARK : nil)
					}
				}
			}
		}
	}
}

@(private = "file")
channel_subscribe_button :: proc(compact: bool) {
	if !channel_subscribe_visible() {return}
	id := clay.ID("channel-subscribe")
	focused :=
		!touch_mode &&
		channel_focus &&
		!channel_sort_open &&
		channel_cursor == channel_subscribe_index()
	hovered := pointer_hovered(id)
	subscribed := catalog.channel.subscribed == .Subscribed
	ring := spacing(3)
	height := scaled(compact ? 52 : 44) + 2 * f32(ring)
	inner_bg :=
		subscribed ? (hovered || focused ? COLOR_HOVER : COLOR_SURFACE) : (hovered && !focused ? COLOR_MUTED : COLOR_TEXT)
	fg := subscribed ? COLOR_TEXT : COLOR_BACKGROUND
	tint: ^clay.Color = subscribed ? nil : &TINT_DARK
	if clay.UI(id)(
	{
		layout = {sizing = {height = clay.SizingFixed(height)}, padding = clay.PaddingAll(ring)},
		backgroundColor = focused ? COLOR_TEXT : clay.Color{},
		cornerRadius = clay.CornerRadiusAll(height / 2),
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {height = clay.SizingGrow({})},
				padding = padding(18, 18, 0, 0),
				childGap = spacing(8),
				childAlignment = {x = .Center, y = .Center},
			},
			backgroundColor = inner_bg,
			cornerRadius = clay.CornerRadiusAll(max(0, height / 2 - f32(ring))),
		},
		) {
			if channel_sub_waiting {
				icon(.Spinner, 20, tint)
			} else if subscribed {
				icon(.Check, 20, tint)
			}
			label(subscribed ? "Subscribed" : "Subscribe", .Small, fg)
		}
	}
}

channel_layout :: proc() {
	channel := catalog.channel
	if channel.title == "" {channel_sort_open = false; return}
	if len(channel.sorts) == 0 {channel_sort_open = false}
	portrait := mobile_portrait()
	compact_land := mobile_landscape()
	header_pad: clay.Padding
	if portrait {
		header_pad = {spacing(8), spacing(8), u16(safe_top) + spacing(20), 0}
	} else if compact_land {
		header_pad = {spacing(4), 0, u16(safe_top) + spacing(18), 0}
	} else {
		header_pad = {0, 0, u16(safe_top) + spacing(28), 0}
	}
	compact := portrait || compact_land
	if clay.UI(clay.ID("channel-header"))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({})},
			layoutDirection = .TopToBottom,
			padding = header_pad,
		},
	},
	) {
		avatar_size := scaled(portrait ? 64 : (compact_land ? 52 : 80))
		if clay.UI()(
		{
			layout = {
				sizing = {width = clay.SizingGrow({})},
				padding = {bottom = spacing(compact_land ? 12 : 16)},
				childGap = spacing(portrait ? 16 : (compact_land ? 14 : 20)),
				childAlignment = {y = .Center},
			},
		},
		) {
			if clay.UI()(
			{
				layout = {
					sizing = {
						width = clay.SizingFixed(avatar_size),
						height = clay.SizingFixed(avatar_size),
					},
				},
				image = {imageData = rawptr(channel_avatar)},
				backgroundColor = channel_avatar == nil ? COLOR_SURFACE : clay.Color{},
				cornerRadius = clay.CornerRadiusAll(avatar_size / 2),
			},
			) {}
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					layoutDirection = .TopToBottom,
					childGap = spacing(compact ? 4 : 6),
				},
				clip = {horizontal = true},
			},
			) {
				label(channel.title, compact ? .Body : .Heading)
				if channel.meta != "" {
					label(channel.meta, compact ? .Caption : .Small, COLOR_MUTED)
				}
			}
			channel_subscribe_button(compact)
		}
		if len(channel.tabs) > 0 || len(channel.sorts) > 0 {
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					childGap = spacing(compact ? 8 : 12),
					childAlignment = {y = .Center},
				},
			},
			) {
				for tab, i in channel.tabs {channel_tab_button(tab, i, compact)}
				if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
				channel_sort_button(compact)
			}
		}
		// Subtle bottom hairline separates channel chrome from the scrolling video grid.
		if clay.UI()(
		{
			layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(1)}},
			backgroundColor = COLOR_SURFACE,
		},
		) {}
	}
}
