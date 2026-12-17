#+build linux:default amd64, linux:default arm64
package main

import clay "../vendor/clay"
import "./model"
import "core:strings"
import sdl "vendor:sdl3"

check_channel_ui :: proc(renderer: ^sdl.Renderer, surface: ^sdl.Surface) {
	saved_channel, saved_avatar := catalog.channel, channel_avatar
	saved_selected, saved_rail, saved_focus, saved_cursor :=
		selected, rail_focus, channel_focus, channel_cursor
	catalog.channel = {
		id    = strings.clone("UC-example"),
		title = strings.clone("Linus Tech Tips"),
		meta  = strings.clone("@LinusTechTips · 16.9M subscribers · 7.9K videos"),
	}
	channel_avatar = load_texture(renderer, "tests/ui/cover.webp")
	defer {
		model.channel_destroy(&catalog.channel)
		sdl.DestroyTexture(channel_avatar)
		catalog.channel, channel_avatar = saved_channel, saved_avatar
		selected, rail_focus, channel_focus, channel_cursor =
			saved_selected, saved_rail, saved_focus, saved_cursor
	}
	for label, i in ([]string{"Videos", "Live", "Playlists"}) {
		append(
			&catalog.channel.tabs,
			model.Channel_Option{label = strings.clone(label), selected = i == 0},
		)
	}
	for label, i in ([]string{"Newest", "Popular", "Oldest"}) {
		append(
			&catalog.channel.sorts,
			model.Channel_Option{label = strings.clone(label), selected = i == 0},
		)
	}
	selected, rail_focus, channel_focus, channel_cursor = 0, false, false, 0
	library_focus_pending = true
	snapshot(renderer, surface, "channel")
	header := clay.GetElementData(clay.ID("channel-header"))
	grid := clay.GetElementData(clay.ID("library-scroll"))
	assert(header.found && grid.found)
	assert(header.boundingBox.y + header.boundingBox.height <= grid.boundingBox.y)
	for i in 0 ..< 3 {
		button := clay.GetElementData(clay.ID("channel-option", u32(i)))
		assert(button.found && button.boundingBox.width > 0)
		assert(
			button.boundingBox.x + button.boundingBox.width <= view_width,
			"channel tabs must fit the display",
		)
	}
	sort_btn := clay.GetElementData(clay.ID("channel-sort"))
	assert(
		sort_btn.found &&
		sort_btn.boundingBox.width > 0 &&
		sort_btn.boundingBox.x + sort_btn.boundingBox.width <= view_width,
		"channel sort pill must fit the display",
	)
	key(sdl.K_UP)
	assert(channel_focus && !can_press_card(), "up from the first row must focus channel controls")
	for _ in 0 ..< 3 {key(sdl.K_RIGHT)}
	assert(channel_cursor == 3, "sort pill must be a single focus stop after tabs")
	snapshot(renderer, surface, "channel-focused")
	focused := clay.GetElementData(clay.ID("channel-sort")).boundingBox
	red, green, blue: u8
	assert(
		sdl.ReadSurfacePixel(
			surface,
			i32(focused.x + focused.width / 2),
			i32(focused.y + 1),
			&red,
			&green,
			&blue,
			nil,
		),
	)
	assert(
		red == u8(COLOR_TEXT[0]) && green == u8(COLOR_TEXT[1]) && blue == u8(COLOR_TEXT[2]),
		"remote focus must use neutral inverted highlight on channel controls",
	)
	// Enter on sort pill opens the anchored 3-item sort popover; Back closes it.
	key(sdl.K_RETURN)
	assert(channel_sort_open && render(renderer))
	pop := clay.GetElementData(clay.ID("channel-sort-menu"))
	assert(pop.found && pop.boundingBox.x + pop.boundingBox.width <= view_width)
	key(sdl.K_DOWN)
	assert(channel_sort_cursor == 1)
	key(sdl.K_AC_BACK)
	assert(!channel_sort_open && channel_focus)
	key(sdl.K_DOWN)
	assert(
		!channel_focus && selected == 0 && can_press_card(),
		"down must return focus to the cards",
	)
	// Hovering a channel tab with a mouse must not trigger D-pad focus.
	tab0 := clay.GetElementData(clay.ID("channel-option", 0)).boundingBox
	controls_pointer(renderer, tab0.x + tab0.width / 2, tab0.y + tab0.height / 2, false, false)
	assert(!channel_focus, "mouse hover on channel tab must not enable D-pad focus")
	clay.SetPointerState({-1, -1}, false)

	// Subscribe button renders in the channel header when signed in and subscription state is known.
	saved_signed := signed_in
	defer {signed_in = saved_signed}
	signed_in = true
	catalog.channel.subscribed = .Unsubscribed
	assert(render(renderer))
	sub_btn := clay.GetElementData(clay.ID("channel-subscribe"))
	assert(
		sub_btn.found &&
		sub_btn.boundingBox.width > 0 &&
		sub_btn.boundingBox.x + sub_btn.boundingBox.width <= view_width,
		"channel subscribe button must fit the display",
	)
}
