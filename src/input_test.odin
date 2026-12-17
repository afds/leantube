#+test
package main

import yt "./youtube"
import "core:strings"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
remote_back_uses_the_same_action_as_standard_back :: proc(t: ^testing.T) {
	testing.expect_value(t, input_key(412, sdl.K_UNKNOWN), sdl.Keycode(sdl.K_AC_BACK))
	testing.expect_value(t, input_key(412, sdl.Keycode(0x200003)), sdl.Keycode(sdl.K_AC_BACK))
	// A held back key must not dismiss successive screens through repeats.
	saved_menu := account_menu
	defer {account_menu = saved_menu}
	account_menu = true
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.raw = 412
	event.key.repeat = true
	handle_event(nil, event)
	testing.expect(t, account_menu)
}

@(test)
remote_play_and_pause_keep_their_own_keys :: proc(t: ^testing.T) {
	testing.expect_value(t, input_key(207, sdl.K_UNKNOWN), sdl.Keycode(sdl.K_MEDIA_PLAY))
	testing.expect_value(t, input_key(119, sdl.K_UNKNOWN), sdl.Keycode(sdl.K_MEDIA_PAUSE))
}

@(test)
desktop_player_keybinds_seek_step_speed_subtitles_and_volume :: proc(t: ^testing.T) {
	saved_browsing, saved_loaded, saved_paused := browsing, loaded, paused
	saved_duration, saved_timeline, saved_rate := duration_ms, timeline, rate
	saved_seek, saved_until, saved_dismissed :=
		seek_pending, controls_until, player_controls_dismissed
	saved_muted, saved_vol, saved_tv := player_muted, player_volume, desktop_is_tv
	defer {
		clear_player_qualities()
		browsing, loaded, paused = saved_browsing, saved_loaded, saved_paused
		duration_ms, timeline, rate = saved_duration, saved_timeline, saved_rate
		seek_pending, controls_until, player_controls_dismissed =
			saved_seek, saved_until, saved_dismissed
		player_muted, player_volume, desktop_is_tv = saved_muted, saved_vol, saved_tv
	}
	browsing, loaded, paused = false, true, false
	duration_ms = 100000
	timeline = {
		position_ms    = 20000,
		seek_target_ms = -1,
	}
	rate = 1
	seek_pending = {}
	desktop_is_tv = false
	player_muted, player_volume = false, 80
	append(&player_chapters, yt.Chapter{title = strings.clone("Intro"), start_ms = 0})
	append(&player_chapters, yt.Chapter{title = strings.clone("Main"), start_ms = 30000})
	append(&player_chapters, yt.Chapter{title = strings.clone("Outro"), start_ms = 70000})
	append(&player_subtitles, yt.Subtitle_Track{label = strings.clone("English")})

	// j / k / l
	key(sdl.K_L)
	testing.expect_value(t, seek_pending.target_ms, f64(30000))
	key(sdl.K_J)
	testing.expect_value(t, seek_pending.target_ms, f64(20000))
	key(sdl.K_K)
	testing.expect(t, paused)
	key(sdl.K_K)
	testing.expect(t, !paused)

	// , / . frame step pauses playback
	key(sdl.K_PERIOD)
	testing.expect(t, paused)
	_ = player_pause(false)
	key(sdl.K_COMMA)
	testing.expect(t, paused)

	// < / > and Shift+, / Shift+. speed
	key(sdl.K_PERIOD, nil, sdl.KMOD_SHIFT)
	testing.expect_value(t, rate, f64(1.25))
	key(sdl.K_COMMA, nil, sdl.KMOD_SHIFT)
	testing.expect_value(t, rate, f64(1.0))
	key(sdl.K_LESS)
	testing.expect_value(t, rate, f64(0.75))
	key(sdl.K_GREATER)
	testing.expect_value(t, rate, f64(1.0))

	// 0..9, Home, End
	key(sdl.K_5)
	testing.expect_value(t, timeline.seek_target_ms, f64(50000))
	key(sdl.K_HOME)
	testing.expect_value(t, timeline.seek_target_ms, f64(0))
	key(sdl.K_END)
	testing.expect_value(t, timeline.seek_target_ms, f64(99000))

	// Shift+Right / Shift+Left chapters
	timeline = {
		position_ms    = 10000,
		seek_target_ms = -1,
	}
	key(sdl.K_RIGHT, nil, sdl.KMOD_SHIFT)
	testing.expect_value(t, timeline.seek_target_ms, f64(30000))
	timeline = {
		position_ms    = 31000,
		seek_target_ms = -1,
	}
	key(sdl.K_LEFT, nil, sdl.KMOD_SHIFT)
	testing.expect_value(t, timeline.seek_target_ms, f64(0))

	// c subtitles toggle & m mute
	key(sdl.K_C)
	testing.expect_value(t, player_subtitle_index, 0)
	key(sdl.K_C)
	testing.expect_value(t, player_subtitle_index, -1)
	key(sdl.K_M)
	testing.expect(t, player_muted)
	key(sdl.K_M)
	testing.expect(t, !player_muted)

	// Up/Down adjust volume when controls are hidden
	paused = false
	hide_player_controls()
	key(sdl.K_UP)
	testing.expect_value(t, player_volume, 85)
	key(sdl.K_DOWN)
	testing.expect_value(t, player_volume, 80)
}
