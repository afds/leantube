package main

import clay "../vendor/clay"
import "core:math"
import sdl "vendor:sdl3"

Navigation :: enum {
	Account,
	Search,
	Subscriptions,
	Channels,
	Watch_Later,
	History,
	Home,
	Playlists,
	Liked,
	Settings,
}
NAV_ITEMS := [Navigation]struct {
	icon:             Icon,
	label, browse_id: string,
	key:              string,
} {
	.Account       = {.Account, "Account", "", "account"},
	.Search        = {.Search, "Search", "", "search"},
	.Subscriptions = {.Subscriptions, "Subscriptions", "FEsubscriptions", "subscriptions"},
	.Channels      = {.Channels, "Channels", "FEchannels", "channels"},
	.Watch_Later   = {.Watch_Later, "Watch later", "VLWL", "watch_later"},
	.History       = {.History, "History", "FEhistory", "history"},
	.Home          = {.Home, "Home", "FEwhat_to_watch", "home"},
	.Playlists     = {.Playlists, "Playlists", "FEplaylist_aggregation", "playlists"},
	.Liked         = {.Liked, "Liked videos", "VLLL", "liked"},
	.Settings      = {.Settings, "Settings", "", "settings"},
}
browse_id: string
rail_focus: bool
rail_cursor: Navigation = .Search
rail_active: Navigation = .Search

section_key :: proc(item: Navigation) -> string {
	return NAV_ITEMS[item].key
}

section_from_key :: proc(key: string) -> (Navigation, bool) {
	for id in CONFIGURABLE_SECTIONS {
		if NAV_ITEMS[id].key == key {return id, true}
	}
	return .Subscriptions, false
}

reload_feed :: proc() {
	if browse_id != "" {
		start_browse(browse_id, browse_params, browse_filter, false)
	} else if rail_active == .Search {
		if catalog.query != "" {start_search(catalog.query)} else {start_search()}
	} else {
		start_browse(NAV_ITEMS[rail_active].browse_id)
	}
}

start_default_section :: proc(window: ^sdl.Window = nil) {
	target := config_effective_default_section()
	if !signed_in {
		if target == .Search {
			edit_search(window)
		} else {
			activate_navigation(target, window)
		}
		return
	}
	activate_navigation(target, window, fallback_home = target == .Subscriptions)
}

activate_navigation :: proc(
	item: Navigation,
	window: ^sdl.Window = nil,
	fallback_home: bool = false,
) {
	rail_cursor = item
	switch item {
	case .Account:
		if search_editing {finish_search_input(window)}
		if signed_in {
			account_menu_selected = max(0, auth_active)
			account_menu = true
		} else {start_login()}
	case .Settings:
		if search_editing {finish_search_input(window)}
		open_settings()
	case .Search:
		edit_search(window)
	case .Subscriptions, .Channels, .Watch_Later, .History, .Home, .Playlists, .Liked:
		if search_editing {finish_search_input(window)}
		if !signed_in {start_login(); return}
		if rail_active == item &&
		   browse_id == NAV_ITEMS[item].browse_id &&
		   notice == "" &&
		   !fallback_home {return}
		start_browse(NAV_ITEMS[item].browse_id, remember = !fallback_home)
		rail_active = item
		default_subs_fallback = fallback_home && item == .Subscriptions
	}
	dirty = true
}

@(private = "file")
rail_index :: proc(items: []Navigation, target: Navigation) -> int {
	for item, i in items {
		if item == target {return i}
	}
	return 0
}

navigation_key :: proc(code: sdl.Keycode, window: ^sdl.Window) -> bool {
	buf: [len(Navigation)]Navigation
	items := config_visible_rail(&buf)
	if !rail_focus {
		if code == sdl.K_LEFT && selected % grid_columns == 0 {
			rail_focus = true
			rail_cursor = items[rail_index(items, rail_active)]
			dirty = true
			return true
		}
		return false
	}
	current := rail_index(items, rail_cursor)
	switch code {
	case sdl.K_UP:
		rail_cursor = items[max(0, current - 1)]
	case sdl.K_DOWN:
		rail_cursor = items[min(len(items) - 1, current + 1)]
	case sdl.K_RIGHT:
		rail_focus = false
		channel_focus = len(catalog.channel.tabs) > 0
		library_focus_pending = true
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		activate_navigation(rail_cursor, window)
	case sdl.K_ESCAPE, sdl.K_AC_BACK:
		rail_focus = false
	case:
		return false
	}
	dirty = true
	return true
}

navigation_layout :: proc() {
	buf: [len(Navigation)]Navigation
	items := config_visible_rail(&buf)
	count := len(items)
	pad_y := f32(spacing(32))
	item_size := scaled(72)
	gap := scaled(20)
	if count > 1 {
		needed := pad_y * 2 + item_size * f32(count)
		if needed > view_height {
			pad_y = f32(spacing(16))
			min_gap := scaled(6)
			item_size = math.floor(
				clamp(
					(view_height - pad_y * 2 - min_gap * f32(count - 1)) / f32(count),
					scaled(44),
					scaled(72),
				),
			)
		}
		gap = clamp(
			(view_height - pad_y * 2 - item_size * f32(count)) / f32(count - 1),
			0,
			scaled(20),
		)
	}
	glyph_size := 32 * (item_size / scaled(72))
	account_size := 56 * (item_size / scaled(72))
	pad_top := u16(math.round(pad_y))
	if clay.UI(clay.ID("navigation"))(
	{
		layout = {
			sizing = {width = clay.SizingFixed(scaled(128)), height = clay.SizingGrow({})},
			layoutDirection = .TopToBottom,
			padding = {spacing(24), spacing(24), pad_top, pad_top},
			childGap = u16(math.floor(gap)),
			childAlignment = {x = .Center},
		},
	},
	) {
		for item in items {
			focused := rail_focus && rail_cursor == item
			active := rail_active == item
			hover := pointer_hovered(clay.ID("navigation-item", u32(item)))
			if clay.UI(clay.ID("navigation-item", u32(item)))(
			{
				layout = {
					sizing = {
						width = clay.SizingFixed(item_size),
						height = clay.SizingFixed(item_size),
					},
					padding = clay.PaddingAll(spacing(3)),
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = focused ? COLOR_TEXT : clay.Color{},
				cornerRadius = clay.CornerRadiusAll(item_size / 2),
			},
			) {
				if clay.UI()(
				{
					layout = {
						sizing = {width = clay.SizingGrow({}), height = clay.SizingGrow({})},
						childAlignment = {x = .Center, y = .Center},
					},
					backgroundColor = hover || active || focused ? COLOR_SURFACE : COLOR_BACKGROUND,
					cornerRadius = clay.CornerRadiusAll(max(0, item_size / 2 - scaled(3))),
				},
				) {
					if item == .Account {
						account_button(true, account_size)
					} else {
						icon(NAV_ITEMS[item].icon, glyph_size)
					}
				}
				if (focused || hover) && !account_menu && !card_menu && !settings_open {
					if clay.UI(clay.ID("navigation-tooltip", u32(item)))(
					{
						layout = {padding = padding(16, 16, 8, 8)},
						userData = &POPUP_SHADOW,
						backgroundColor = COLOR_TEXT,
						cornerRadius = clay.CornerRadiusAll(scaled(8)),
						floating = {
							attachTo = .Parent,
							attachment = {element = .LeftCenter, parent = .RightCenter},
							offset = {scaled(16), 0},
							zIndex = 5,
							pointerCaptureMode = .Passthrough,
						},
					},
					) {label(NAV_ITEMS[item].label, .Small, COLOR_BACKGROUND)}
				}
			}
		}
	}
}
