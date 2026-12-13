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

activate_channel_option :: proc(index: int) {
	if search_loading {return}
	tabs := len(catalog.channel.tabs)
	if index < 0 || index >= tabs + len(catalog.channel.sorts) {return}
	if index < tabs {
		option := catalog.channel.tabs[index]
		if option.selected && notice == "" {return}
		start_browse(browse_id, option.params, "", false)
	} else {
		sort_index := index - tabs
		option := catalog.channel.sorts[sort_index]
		if option.selected && notice == "" {return}
		for &sort, i in catalog.channel.sorts {sort.selected = i == sort_index}
		start_browse(browse_id, browse_params, option.token, false)
	}
	channel_focus = true
	channel_cursor = index
}

channel_key :: proc(code: sdl.Keycode) -> bool {
	count := len(catalog.channel.tabs) + len(catalog.channel.sorts)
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
			activate_channel_option(channel_cursor)
		case:
			return false
		}
	}
	dirty = true
	return true
}

channel_pointer :: proc(activate: bool) -> bool {
	count := len(catalog.channel.tabs) + len(catalog.channel.sorts)
	for i in 0 ..< count {
		if !pointer_hit(clay.ID("channel-option", u32(i))) {continue}
		channel_focus = true
		rail_focus = false
		channel_cursor = i
		if activate {activate_channel_option(i)}
		return true
	}
	return false
}

channel_option :: proc(option: model.Channel_Option, index: int) {
	focused := channel_focus && channel_cursor == index
	if clay.UI(clay.ID("channel-option", u32(index)))(
	{
		layout = {
			sizing = {height = clay.SizingFixed(scaled(56))},
			padding = padding(16, 16, 8, 8),
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = focused ? COLOR_ACCENT : pointer_hovered(clay.ID("channel-option", u32(index))) ? COLOR_HOVER : option.selected ? COLOR_TRACK : COLOR_SURFACE,
		cornerRadius = clay.CornerRadiusAll(scaled(12)),
	},
	) {label(option.label, .Small)}
}

channel_layout :: proc() {
	channel := catalog.channel
	if channel.title == "" {return}
	if clay.UI(clay.ID("channel-header"))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({})},
			layoutDirection = .TopToBottom,
			padding = padding(0, 0, 32, 0),
			childGap = spacing(20),
		},
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {width = clay.SizingGrow({})},
				childGap = spacing(24),
				childAlignment = {y = .Center},
			},
		},
		) {
			if clay.UI()(
			{
				layout = {
					sizing = {
						width = clay.SizingFixed(scaled(CHANNEL_AVATAR_SIZE)),
						height = clay.SizingFixed(scaled(CHANNEL_AVATAR_SIZE)),
					},
				},
				image = {imageData = rawptr(channel_avatar)},
				backgroundColor = channel_avatar == nil ? COLOR_SURFACE : clay.Color{},
				cornerRadius = clay.CornerRadiusAll(scaled(CHANNEL_AVATAR_SIZE / 2)),
			},
			) {}
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					layoutDirection = .TopToBottom,
					childGap = spacing(8),
				},
				clip = {horizontal = true},
			},
			) {
				label(channel.title, .Heading)
				if channel.meta != "" {label(channel.meta, .Small, COLOR_MUTED)}
			}
		}
		if clay.UI()(
		{
			layout = {
				sizing = {width = clay.SizingGrow({})},
				childGap = spacing(12),
				childAlignment = {y = .Center},
			},
		},
		) {
			for tab, i in channel.tabs {channel_option(tab, i)}
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
			for sort, i in channel.sorts {channel_option(sort, len(channel.tabs) + i)}
		}
	}
}
