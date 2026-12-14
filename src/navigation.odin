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

mobile_top_bar :: proc() {
	title := NAV_ITEMS[rail_active].label
	if rail_active == .Search && catalog.query != "" {title = catalog.query}
	if clay.UI(clay.ID("mobile-top-bar"))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({})},
			padding = {
				left = u16(safe_left) + spacing(16),
				right = u16(safe_right) + spacing(16),
				top = u16(safe_top) + spacing(8),
				bottom = spacing(10),
			},
			childGap = spacing(10),
			childAlignment = {y = .Center},
		},
	},
	) {
		if clay.UI()(
		{layout = {sizing = {width = clay.SizingGrow({})}}, clip = {horizontal = true}},
		) {
			label(title, .Body)
		}
		for item in ([2]Navigation{.Search, .Settings}) {
			if item == .Search && !config_section_visible(.Search) {continue}
			btn_id := clay.ID("navigation-item", u32(item))
			hover := pointer_hovered(btn_id)
			if clay.UI(btn_id)(
			{
				layout = {
					sizing = {
						width = clay.SizingFixed(scaled(64)),
						height = clay.SizingFixed(scaled(64)),
					},
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = hover ? COLOR_HOVER : COLOR_SURFACE,
				cornerRadius = clay.CornerRadiusAll(scaled(32)),
			},
			) {
				icon(NAV_ITEMS[item].icon, 26)
			}
		}
		if clay.UI(clay.ID("navigation-item", u32(Navigation.Account)))(
		{
			layout = {
				sizing = {
					width = clay.SizingFixed(scaled(64)),
					height = clay.SizingFixed(scaled(64)),
				},
				childAlignment = {x = .Center, y = .Center},
			},
		},
		) {
			account_button(true, 60)
		}
	}
}

mobile_bottom_bar :: proc() {
	// Top hairline separates the bottom nav from scrolling thumbnails.
	if clay.UI()(
	{
		layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(1)}},
		backgroundColor = COLOR_SURFACE,
	},
	) {}
	bot_pad := max(u16(safe_bottom), spacing(12)) + spacing(6)
	if clay.UI(clay.ID("navigation"))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({})},
			padding = {
				left = u16(safe_left) + spacing(10),
				right = u16(safe_right) + spacing(10),
				top = spacing(8),
				bottom = bot_pad,
			},
			childGap = spacing(8),
			childAlignment = {y = .Center},
		},
		backgroundColor = COLOR_BACKGROUND,
	},
	) {
		for section in app_config.sections {
			if !section.visible || !is_feed_section(section.id) {continue}
			item := section.id
			active := rail_active == item
			btn_id := clay.ID("navigation-item", u32(item))
			hover := pointer_hovered(btn_id)
			if clay.UI(btn_id)(
			{
				layout = {
					sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(scaled(70))},
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = active || hover ? COLOR_SURFACE : clay.Color{},
				cornerRadius = clay.CornerRadiusAll(scaled(35)),
			},
			) {
				icon(NAV_ITEMS[item].icon, 30, active ? nil : &TINT_MUTED)
			}
		}
	}
}

navigation_layout :: proc() {
	buf: [len(Navigation)]Navigation
	items := config_visible_rail(&buf)
	count := len(items)
	usable_h := max(scaled(120), safe_height())
	pad_y := f32(spacing(mobile_device ? 16 : 32))
	item_size := scaled(72)
	gap := scaled(mobile_device ? 12 : 20)
	if count > 1 {
		needed := pad_y * 2 + item_size * f32(count)
		if needed > usable_h {
			pad_y = f32(spacing(10))
			min_gap := scaled(6)
			item_size = math.floor(
				clamp(
					(usable_h - pad_y * 2 - min_gap * f32(count - 1)) / f32(count),
					scaled(48),
					scaled(72),
				),
			)
		}
		gap = clamp(
			(usable_h - pad_y * 2 - item_size * f32(count)) / f32(count - 1),
			0,
			scaled(mobile_device ? 14 : 20),
		)
	}
	glyph_size := 32 * (item_size / scaled(72))
	account_size := 56 * (item_size / scaled(72))
	pad_top := u16(math.round(safe_top + pad_y))
	pad_bottom := u16(math.round(safe_bottom + pad_y))
	rail_w := scaled(f32(mobile_device ? RAIL_WIDTH_MOBILE : RAIL_WIDTH_DESKTOP))
	side_x := spacing(mobile_device ? 12 : 24)
	left_pad := u16(safe_left) + side_x
	if clay.UI(clay.ID("navigation"))(
	{
		layout = {
			sizing = {width = clay.SizingFixed(rail_w + safe_left), height = clay.SizingGrow({})},
			layoutDirection = .TopToBottom,
			padding = {left_pad, side_x, pad_top, pad_bottom},
			childGap = u16(math.floor(gap)),
			childAlignment = {x = .Center},
		},
	},
	) {
		for item in items {
			focused := !touch_mode && rail_focus && rail_cursor == item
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
				if !touch_mode &&
				   (focused || hover) &&
				   !account_menu &&
				   !card_menu &&
				   !settings_open &&
				   !channel_sort_open {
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
