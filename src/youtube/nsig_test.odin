#+test
#+build !wasi
package youtube

import "core:strings"
import "core:testing"

@(test)
query_param_and_replace_n_param_handle_positions_and_false_matches :: proc(t: ^testing.T) {
	Case :: struct {
		url, want_val, solved, want_url: string,
	}
	cases := [?]Case {
		{
			"https://rr1.googlevideo.com/videoplayback?n=abc123&itag=313",
			"abc123",
			"SOLVED",
			"https://rr1.googlevideo.com/videoplayback?n=SOLVED&itag=313",
		},
		{
			"https://rr1.googlevideo.com/videoplayback?expire=1&cn=ignore&n=xyz-9&mime=video",
			"xyz-9",
			"NEW_N",
			"https://rr1.googlevideo.com/videoplayback?expire=1&cn=ignore&n=NEW_N&mime=video",
		},
		{
			"https://rr1.googlevideo.com/videoplayback?itag=140&n=end_val",
			"end_val",
			"DONE",
			"https://rr1.googlevideo.com/videoplayback?itag=140&n=DONE",
		},
	}
	for c in cases {
		val, _, _, ok := query_param(c.url, "n")
		testing.expect(t, ok)
		testing.expect_value(t, val, c.want_val)
		rep, ch := replace_n_param(c.url, c.solved)
		defer delete(rep)
		testing.expect(t, ch)
		testing.expect_value(t, rep, c.want_url)
	}
	_, _, _, missing := query_param(
		"https://rr1.googlevideo.com/videoplayback?itag=140&cn=foo",
		"n",
	)
	testing.expect(t, !missing)
}

@(test)
find_alr_function_and_inject_hook_match_player_shape :: proc(t: ^testing.T) {
	sample := `var _yt_player={};(function(g){g.$M=function(a){var d=new GM(a);d.set("alr","yes");return d};$9a=function(a){return g.Na(function(){c=jU(a,"redirector");c.set("alr","yes")})};JP=function(a,b,c){a=new g.qL(a,!0);a.set("alr","yes");return a};new g.No;})(_yt_player);`
	name, ok := find_alr_function_name(sample)
	testing.expect(t, ok)
	testing.expect_value(t, name, "JP")

	patched, hooked := inject_nsig_hook(sample, name)
	defer delete(patched)
	testing.expect(t, hooked)
	testing.expect(t, !strings.contains(patched, "new g.No;"))
	testing.expect(t, strings.contains(patched, "__leantube_solve_n"))
	testing.expect(t, strings.contains(patched, "__leantube_solve_sig"))
}
