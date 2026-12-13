#+test
package model

import "core:testing"

@(test)
time_labels_handle_hours_and_unknown_duration :: proc(t: ^testing.T) {
	cases := []struct {
		ms:             f64,
		zero, expected: string,
	}{{0, "00:00", "00:00"}, {0, "--:--", "--:--"}, {3661000, "00:00", "1:01:01"}}
	buf: [16]u8
	for c in cases {
		testing.expect_value(t, format_time(buf[:], c.ms, c.zero), c.expected)
	}
}

@(test)
quality_labels_use_the_standard_tier_not_the_raw_frame_size :: proc(t: ^testing.T) {
	for c in ([]struct {
			width, height: int,
			label:         string,
		}{{1920, 804, "FHD"}, {2048, 858, "FHD"}, {3840, 1600, "4K"}, {1280, 720, "HD"}, {854, 480, "SD"}, {256, 144, "SD"}, {2560, 1440, "2K"}, {1440, 1080, "FHD"}, {2560, 1080, "FHD"}, {1080, 1920, "FHD"}, {0, 0, ""}}) {
		testing.expect_value(t, quality_label(c.width, c.height), c.label)
	}
}

@(test)
grid_navigation_preserves_rows_and_handles_missing_cards :: proc(t: ^testing.T) {
	testing.expect_value(t, grid_move(0, 6, -1, 0), 0)
	testing.expect_value(t, grid_move(2, 6, 1, 0), 2)
	testing.expect_value(t, grid_move(1, 6, 0, 1), 4)
	testing.expect_value(t, grid_move(4, 6, 0, -1), 1)
	testing.expect_value(t, grid_move(2, 5, 0, 1), 4)
	testing.expect_value(t, grid_move(4, 5, 1, 0), 4)
	testing.expect_value(t, grid_move(0, 1, 0, 1), 0)
	testing.expect_value(t, grid_move(0, 0, 1, 0), 0)
	testing.expect_value(t, grid_move(1, 6, 0, 1, 2), 3)
	testing.expect_value(t, grid_move(4, 6, 0, -1, 2), 2)
	testing.expect_value(t, grid_move(1, 6, 0, 1, 1), 2)
}

@(test)
view_counts_round_to_one_compact_caption :: proc(t: ^testing.T) {
	for c in ([]struct {
			views: u64,
			label: string,
		}{{0, ""}, {7, "7"}, {987, "987"}, {1_000, "1.0K"}, {1_234, "1.2K"}, {12_345, "12K"}, {179_000, "179K"}, {999_499, "999K"}, {1_234_567, "1.2M"}, {12_345_678, "12M"}, {345_000_000, "345M"}, {1_234_567_890, "1.2B"}}) {
		label := views_label(c.views)
		testing.expect_value(t, label, c.label)
		delete(label)
	}
}

@(test)
served_view_text_becomes_a_count :: proc(t: ^testing.T) {
	for c in ([]struct {
			text:  string,
			views: u64,
		}{{"179K views", 179_000}, {"1.1M views", 1_100_000}, {"1,234,567 views", 1_234_567}, {"12 views", 12}, {"1 view", 1}, {"No views", 0}, {"", 0}, {"views", 0}}) {testing.expect_value(t, views_count(c.text), c.views)}
}

@(test)
relative_dates_become_sortable_ages :: proc(t: ^testing.T) {
	for c in ([]struct {
			text:    string,
			seconds: i64,
			ok:      bool,
		}{{"just now", 0, true}, {"1 minute ago", 60, true}, {"2 hours ago", 2 * 60 * 60, true}, {"3 days ago", 3 * 24 * 60 * 60, true}, {"4 weeks ago", 4 * 7 * 24 * 60 * 60, true}, {"Streamed 5 months ago", 5 * 30 * 24 * 60 * 60, true}, {"6 years ago", 6 * 365 * 24 * 60 * 60, true}, {"yesterday", 0, false}}) {
		seconds, ok := relative_age(c.text)
		testing.expect_value(t, ok, c.ok)
		if c.ok {testing.expect_value(t, seconds, c.seconds)}
	}
}

@(test)
latest_sort_puts_newest_first_and_unknown_dates_last :: proc(t: ^testing.T) {
	videos := []Video {
		{id = "3 days", published_age_s = 3 * 24 * 60 * 60},
		{id = "unknown", published_age_s = -1},
		{id = "1 hour", published_age_s = 60 * 60},
		{id = "2 days", published_age_s = 2 * 24 * 60 * 60},
	}
	sort_latest(videos)
	testing.expect_value(t, videos[0].id, "1 hour")
	testing.expect_value(t, videos[1].id, "2 days")
	testing.expect_value(t, videos[2].id, "3 days")
	testing.expect_value(t, videos[3].id, "unknown")
}

@(test)
card_meta_joins_views_and_the_relative_date :: proc(t: ^testing.T) {
	joined := video_meta(1_234_567, " Streamed 2 years ago ")
	defer delete(joined)
	testing.expect_value(t, joined, "1.2M · Streamed 2 years ago")
	only_date := video_meta(0, "2 years ago")
	defer delete(only_date)
	testing.expect_value(t, only_date, "2 years ago")
}

@(test)
title_sort_orders_channels_alphabetically_case_insensitively :: proc(t: ^testing.T) {
	channels := []Video {
		{title = "Технофильм"},
		{title = "Ben Awad"},
		{title = "aantonop"},
		{title = "Astrum"},
		{title = "Adam Millard"},
		{title = "xiaomify"},
	}
	sort_titles(channels)
	testing.expect_value(t, channels[0].title, "aantonop")
	testing.expect_value(t, channels[1].title, "Adam Millard")
	testing.expect_value(t, channels[2].title, "Astrum")
	testing.expect_value(t, channels[3].title, "Ben Awad")
	testing.expect_value(t, channels[4].title, "xiaomify")
	testing.expect_value(t, channels[5].title, "Технофильм")
}
