package main

import "./model"
import "core:strings"
import sdl "vendor:sdl3"

key :: proc(code: sdl.Keycode, window: ^sdl.Window = nil, mods: sdl.Keymod = {}) {
	code := code
	if !search_editing &&
	   mods & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI) == {} &&
	   (browsing ||
			   player_menu_open() ||
			   card_menu ||
			   settings_open ||
			   account_menu ||
			   login_screen) {
		switch code {
		case sdl.K_H:
			code = sdl.K_LEFT
		case sdl.K_J:
			code = sdl.K_DOWN
		case sdl.K_K:
			code = sdl.K_UP
		case sdl.K_L:
			code = sdl.K_RIGHT
		}
	}
	if card_menu {card_menu_key(code); return}
	if settings_open {settings_key(code); return}
	if channel_sort_open {_ = channel_key(code); return}
	if account_menu {
		add := len(auth_accounts) < MAX_ACCOUNTS
		last := len(auth_accounts) + int(add)
		switch code {
		case sdl.K_ESCAPE, sdl.K_AC_BACK:
			account_menu = false
		case sdl.K_UP:
			account_menu_selected = max(0, account_menu_selected - 1)
		case sdl.K_DOWN:
			account_menu_selected = min(last, account_menu_selected + 1)
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if account_menu_selected < len(auth_accounts) {
				activate_account(account_menu_selected)
			} else if add && account_menu_selected == len(auth_accounts) {
				account_menu = false
				start_login(true)
			} else {
				sign_out()
			}
		}
		dirty = true
		return
	}
	if login_screen {
		switch code {
		case sdl.K_ESCAPE, sdl.K_AC_BACK:
			leave_login(window)
		case sdl.K_UP, sdl.K_DOWN, sdl.K_TAB:
			if login_failed() {login_retry_selected = !login_retry_selected}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if login_retry_selected {retry_login()} else {leave_login(window)}
		}
		dirty = true
		return
	}
	if browsing && !search_editing {
		if (code == sdl.K_ESCAPE || code == sdl.K_AC_BACK) && browse_back() {return}
		if code == sdl.K_AC_FORWARD && browse_go_forward() {return}
		if !rail_focus && channel_key(code) {return}
		if navigation_key(code, window) {return}
	}
	if browsing && search_key(code, window, mods) {return}
	if browsing {
		library_focus_pending = true
		switch code {
		case sdl.K_ESCAPE, sdl.K_AC_BACK:
			if rail_active == .Playlists && strings.has_prefix(browse_id, "VL") {
				start_browse(NAV_ITEMS[.Playlists].browse_id)
			}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			open_selected()
		case sdl.K_LEFT:
			selected = model.grid_move(selected, len(catalog.videos), -1, 0, grid_columns)
		case sdl.K_RIGHT:
			selected = model.grid_move(selected, len(catalog.videos), 1, 0, grid_columns)
		case sdl.K_UP:
			selected = model.grid_move(selected, len(catalog.videos), 0, -1, grid_columns)
		case sdl.K_DOWN:
			selected = model.grid_move(selected, len(catalog.videos), 0, 1, grid_columns)
		}
	} else {
		player_key(code, window, mods)
		return
	}
	dirty = true
}
