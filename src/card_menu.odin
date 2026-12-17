package main

import clay "../vendor/clay"
import "./model"
import yt "./youtube"
import "core:strings"
import sdl "vendor:sdl3"

CARD_HOLD_MS :: 650
card_press: struct {
	active, pointer: bool,
	started:         u64,
	page:            u32,
	index:           int,
}
card_menu: bool
card_menu_selected: int
card_menu_focus_pending: bool
card_menu_actions: [dynamic]model.Card_Action
card_menu_waiting: bool
card_menu_revision: int
card_menu_error: string
card_action_cover := -1
card_action_done_until: u64

can_press_card :: proc() -> bool {
	return(
		browsing &&
		!rail_focus &&
		!channel_focus &&
		!search_editing &&
		!account_menu &&
		!settings_open &&
		!login_screen &&
		!card_menu &&
		!card_menu_waiting &&
		card_action_done_until == 0 &&
		selected >= 0 &&
		selected < len(catalog.videos) &&
		!model.video_is_channel(catalog.videos[selected]) \
	)
}

begin_card_press :: proc(pointer: bool, now: u64) {
	if !can_press_card() {return}
	card_press = {
		active  = true,
		pointer = pointer,
		started = now,
		page    = page,
		index   = selected,
	}
}

valid_card_press :: proc() -> bool {
	return can_press_card() && card_press.page == page && card_press.index == selected
}

finish_card_press :: proc(pointer: bool, now: u64) {
	if !card_press.active || card_press.pointer != pointer {return}
	card_press.active = false
	if !valid_card_press() {return}
	if now - card_press.started >= CARD_HOLD_MS {open_card_menu()} else {open_selected()}
}

poll_card_press :: proc(now: u64) {
	poll_touch_hold(now)
	if card_action_done_until != 0 && now >= card_action_done_until {
		dismiss_card_menu()
	}
	if !card_press.active {return}
	if !valid_card_press() {card_press.active = false; return}
	if now - card_press.started < CARD_HOLD_MS {return}
	card_press.active = false
	open_card_menu()
}

close_card_menu :: proc() {
	card_action_cover, card_action_done_until = -1, 0
	card_press.active = false
	card_menu = false
	card_menu_waiting = false
	card_menu_error = ""
	card_menu_revision += 1
	model.card_actions_destroy(&card_menu_actions)
	dirty = true
}

// Only actions that change this feed remove a card. Other saves leave it untouched.
dismiss_card_menu :: proc() {
	remove := false
	cover := card_action_cover
	if card_action_done_until != 0 {
		action := card_menu_actions[card_menu_selected]
		remove =
			action.kind == .Feedback ||
			(action.kind == .Edit_Playlist &&
					action.remove &&
					strings.trim_prefix(browse_id, "VL") == action.target)
	}
	close_card_menu()
	if remove {remove_catalog_card(cover)}
}

card_action_video :: proc() -> ^model.Video {
	for &video in catalog.videos {
		if video.cover_index == card_action_cover {return &video}
	}
	return nil
}

set_watch_later_menu_action :: proc(video: ^model.Video) {
	action, ok := yt.watch_later_action(video.id, video.watch_later)
	if !ok {return}
	for &existing, i in card_menu_actions {
		if existing.kind == .Edit_Playlist && existing.target == "WL" {
			model.card_action_destroy(&existing)
			existing = action
			if video.watch_later == .Unknown {card_menu_selected = i}
			return
		}
	}
	inject_at(&card_menu_actions, 0, action)
	card_menu_selected = 0
}

ensure_playlist_menu_actions :: proc(video: ^model.Video) {
	if !signed_in || video.id == "" {return}
	insert_at := 0
	if len(card_menu_actions) > 0 &&
	   card_menu_actions[0].kind == .Edit_Playlist &&
	   card_menu_actions[0].target == "WL" {
		insert_at = 1
	}
	has_playlists := false
	for action in card_menu_actions {
		if action.kind == .Playlists {has_playlists = true; break}
	}
	if !has_playlists {
		if action, ok := yt.save_to_playlist_action(video.id); ok {
			inject_at(&card_menu_actions, insert_at, action)
			insert_at += 1
		}
	}
	if strings.has_prefix(browse_id, "VL") {
		playlist_id := strings.trim_prefix(browse_id, "VL")
		if playlist_id != "" && playlist_id != "WL" && playlist_id != "LL" {
			has_remove := false
			for action in card_menu_actions {
				if action.kind == .Edit_Playlist && action.remove && action.target == playlist_id {
					has_remove = true
					break
				}
			}
			if !has_remove {
				if action, ok := yt.remove_from_playlist_action(video.id, playlist_id); ok {
					inject_at(&card_menu_actions, insert_at, action)
				}
			}
		}
	}
}

prepare_watch_later :: proc() {
	video := card_action_video()
	if video == nil || video.id == "" {return}
	set_watch_later_menu_action(video)
	ensure_playlist_menu_actions(video)
	if video.watch_later != .Unknown || !signed_in {return}
	card_menu_error = ""
	card_menu_waiting = true
	if !submit_network(
		{
			kind = .Card_Membership,
			page = page,
			index = card_menu_revision,
			text = strings.clone(video.id),
		},
	) {
		card_menu_waiting = false
		card_menu_error = "Could not load actions"
	}
}

read_watch_later_membership :: proc(actions: []model.Card_Action) -> model.Watch_Later_State {
	for action in actions {
		if action.kind == .Edit_Playlist && action.target == "WL" {
			return action.remove ? .Present : .Absent
		}
	}
	return .Unknown
}

open_card_menu :: proc() {
	close_channel_sort()
	close_card_menu()
	if selected < 0 || selected >= len(catalog.videos) {return}
	for action in catalog.videos[selected].actions {
		append(&card_menu_actions, model.card_action_clone(action))
	}
	card_action_cover = catalog.videos[selected].cover_index
	card_menu = true
	card_menu_selected = 0
	card_menu_focus_pending = true
	if len(card_menu_actions) == 1 && card_menu_actions[0].kind == .Menu {
		activate_card_action()
	} else {prepare_watch_later()}
	if len(card_menu_actions) == 0 {close_card_menu(); show_notice("No actions available")}
}

// Use the existing action request and pending state without opening a popup.
toggle_watch_later :: proc(video_id: string) {
	if card_menu_waiting || card_action_done_until != 0 {return}
	if !signed_in {start_login(); return}
	video := catalog.videos[selected]
	close_card_menu()
	card_action_cover = video.cover_index
	notice = ""
	if video.watch_later == .Unknown {
		prepare_watch_later()
	} else {
		action, ok := yt.watch_later_action(video_id, video.watch_later)
		if !ok {close_card_menu(); return}
		append(&card_menu_actions, action)
		card_menu_selected = 0
		activate_card_action()
	}
	if !card_menu_waiting {
		show_notice(card_menu_error)
		close_card_menu()
	}
}

activate_card_action :: proc() {
	if card_menu_waiting ||
	   card_action_done_until != 0 ||
	   card_menu_selected < 0 ||
	   card_menu_selected >= len(card_menu_actions) {return}
	action := card_menu_actions[card_menu_selected]
	switch action.kind {
	case .Browse:
		// start_browse clones this ID before clearing the catalog and popup.
		start_browse(action.target)
	case .Edit_Playlist, .Feedback, .Playlists, .Menu:
		if !signed_in {close_card_menu(); start_login(); return}
		if action.kind == .Edit_Playlist && action.target == "WL" {
			if video := card_action_video(); video != nil && video.watch_later == .Unknown {
				prepare_watch_later()
				return
			}
		}
		card_menu_waiting = true
		card_menu_error = ""
		if !submit_network(
			{
				kind = .Card_Action,
				page = page,
				index = card_menu_revision,
				action = model.card_action_clone(action),
			},
		) {
			card_menu_waiting = false
			card_menu_error = "Could not send action"
		}
	}
	dirty = true
}

card_menu_key :: proc(code: sdl.Keycode) {
	if code == sdl.K_ESCAPE || code == sdl.K_AC_BACK {dismiss_card_menu(); return}
	if card_menu_waiting || card_action_done_until != 0 {return}
	switch code {
	case sdl.K_UP:
		card_menu_selected = max(0, card_menu_selected - 1)
		card_menu_focus_pending = true
	case sdl.K_DOWN:
		card_menu_selected = min(len(card_menu_actions) - 1, card_menu_selected + 1)
		card_menu_focus_pending = true
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		activate_card_action()
	}
	dirty = true
}

card_menu_pointer :: proc(activate: bool) {
	if activate && pointer_outside(clay.ID("card-menu")) {dismiss_card_menu(); return}
	if card_menu_waiting || card_action_done_until != 0 {return}
	for _, i in card_menu_actions {
		if pointer_hit(clay.ID("card-action", u32(i))) {
			card_menu_selected = i
			if activate {activate_card_action()}
			return
		}
	}
}

card_action_icon :: proc(action: model.Card_Action) -> (glyph: Icon) {
	switch action.kind {
	case .Browse:
		glyph = .Account
	case .Playlists, .Menu:
		glyph = .Playlists
	case .Edit_Playlist:
		glyph =
			action.target == "WL" ? (action.remove ? .Watch_Later_Saved : .Watch_Later) : .Playlists
	case .Feedback:
		glyph = .Hide
	}
	return
}

card_menu_layout :: proc() {
	modal_scrim()
	radius := scaled(20)
	max_w := min(scaled(720), safe_width() - scaled(mobile_portrait() ? 32 : 64))
	max_h := safe_height() - scaled(64)
	if clay.UI(clay.ID("card-menu"))(
	{
		layout = {
			sizing = {
				width = clay.SizingFit({max = max_w}),
				height = clay.SizingFit({max = max_h}),
			},
			padding = clay.PaddingAll(1),
		},
		userData = &POPUP_SHADOW,
		backgroundColor = COLOR_BORDER,
		cornerRadius = clay.CornerRadiusAll(radius),
		floating = {
			attachTo = .Root,
			attachment = {element = .CenterCenter, parent = .CenterCenter},
			zIndex = 11,
		},
	},
	) {
		if clay.UI()(
		{
			layout = {
				sizing = {width = clay.SizingGrow({}), height = clay.SizingFit({max = max_h - 2})},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(spacing(16)),
				childGap = spacing(10),
			},
			backgroundColor = COLOR_SURFACE,
			cornerRadius = clay.CornerRadiusAll(max(0, radius - 1)),
		},
		) {
			if card_menu_error != "" {label(card_menu_error, .Small, COLOR_MUTED)}
			if clay.UI(clay.ID("card-menu-scroll"))(
			{
				layout = {
					sizing = {
						width = clay.SizingGrow({}),
						height = clay.SizingFit(
							{max = max(scaled(72), safe_height() - scaled(128))},
						),
					},
					layoutDirection = .TopToBottom,
					childGap = spacing(4),
				},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			},
			) {
				for action, i in card_menu_actions {
					id := clay.ID("card-action", u32(i))
					focused := !touch_mode && i == card_menu_selected
					hovered := pointer_hovered(id)
					bg := focused ? COLOR_TEXT : (hovered ? COLOR_HOVER : COLOR_SURFACE)
					fg := focused ? COLOR_BACKGROUND : COLOR_TEXT
					if clay.UI(id)(
					{
						layout = {
							sizing = {
								width = clay.SizingGrow({}),
								height = clay.SizingFixed(scaled(68)),
							},
							padding = padding(16, 20, 8, 8),
							childGap = spacing(16),
							childAlignment = {y = .Center},
						},
						backgroundColor = bg,
						cornerRadius = clay.CornerRadiusAll(scaled(12)),
					},
					) {
						glyph := card_action_icon(action)
						if i == card_menu_selected {
							if card_menu_waiting {glyph = .Spinner} else if card_action_done_until != 0 {glyph = .Check}
						}
						icon(glyph, 28, focused ? &TINT_DARK : nil)
						label(action.label, .Small, fg)
					}
				}
			}
		}
	}
}

apply_card_result :: proc(result: ^Network_Result) {
	if (!card_menu && !card_menu_waiting) || result.index != card_menu_revision {return}
	card_menu_waiting = false
	if result.error != .None {
		if card_menu {card_menu_error = "Action failed"} else {
			close_card_menu()
			show_notice("Could not update Watch later")
		}
	} else if result.kind == .Card_Membership {
		if video := card_action_video(); video != nil {
			video.watch_later = read_watch_later_membership(result.actions[:])
			set_watch_later_menu_action(video)
			if !card_menu {
				if video.watch_later != .Unknown {
					activate_card_action()
					if !card_menu_waiting {
						show_notice(card_menu_error)
						close_card_menu()
					}
				} else {
					close_card_menu()
					show_notice("Could not update Watch later")
				}
			} else if video.watch_later == .Unknown {
				card_menu_error = "Could not load Watch later"
			}
		} else if !card_menu {
			close_card_menu()
		}
	} else if result.append {
		panel := card_menu_actions[card_menu_selected].kind == .Menu
		if !panel {
			if video := card_action_video(); video != nil {
				video.watch_later = read_watch_later_membership(result.actions[:])
			}
		}
		model.card_actions_destroy(&card_menu_actions)
		card_menu_actions = result.actions
		result.actions = nil
		card_menu_selected = 0
		if panel {prepare_watch_later()}
	} else {
		action := card_menu_actions[card_menu_selected]
		if action.kind == .Edit_Playlist && action.target == "WL" {
			if video := card_action_video(); video != nil {
				video.watch_later = action.remove ? .Absent : .Present
			}
		}
		card_action_done_until = sdl.GetTicks() + 1000
	}
	dirty = true
}
