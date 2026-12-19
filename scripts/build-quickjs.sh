#!/usr/bin/env bash
set -euo pipefail

out_dir=$1
cc_bin=$2
shift 2

qjs_src="${WEBOS_TOOLCHAIN:-$PWD/.cache/toolchain}/src/quickjs"
qjs_a="$out_dir/libqjs.a"
if [[ -f "$qjs_a" && ! "$qjs_src/quickjs.c" -nt "$qjs_a" ]]; then
	exit 0
fi
if [[ ! -f "$qjs_src/quickjs.c" ]]; then
	echo "error: missing quickjs sources at $qjs_src; run just setup-toolchain first" >&2
	exit 1
fi

mkdir -p "$out_dir"
launcher=()
if command -v ccache >/dev/null 2>&1; then launcher=(ccache); fi

objs=()
pids=()
for f in quickjs.c dtoa.c libregexp.c libunicode.c; do
	obj="$out_dir/${f%.c}.o"
	objs+=("$obj")
	"${launcher[@]}" "$cc_bin" "$@" -std=c11 -D_GNU_SOURCE -DNDEBUG -fPIC -Os -ffunction-sections -fdata-sections -c "$qjs_src/$f" -I"$qjs_src" -o "$obj" &
	pids+=("$!")
done
for pid in "${pids[@]}"; do
	wait "$pid"
done
ar rcs "$qjs_a" "${objs[@]}"
rm -f "${objs[@]}"
