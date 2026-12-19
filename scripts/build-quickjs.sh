#!/usr/bin/env bash
set -euo pipefail

out_dir=$1
cc_bin=$2
shift 2

root="${WEBOS_TOOLCHAIN:-$PWD/.cache/toolchain}"
qjs_src="$root/src/quickjs"
qjs_a="$out_dir/libqjs.a"
if [[ -f "$qjs_a" && -f "$qjs_src/quickjs.c" && ! "$qjs_src/quickjs.c" -nt "$qjs_a" ]]; then
	exit 0
fi
if [[ ! -f "$qjs_src/quickjs.c" ]]; then
	read -r _ checksum url < <(awk '$1 == "src/quickjs" { print $1, $2, $3; exit }' scripts/toolchain.sources)
	if [[ -z "${checksum:-}" || -z "${url:-}" ]]; then
		echo "error: missing src/quickjs pin in scripts/toolchain.sources" >&2
		exit 1
	fi
	mkdir -p "$root/downloads" "$qjs_src"
	archive="$root/downloads/$checksum.tar"
	if [[ ! -f "$archive" ]]; then
		curl -fL --retry 3 "$url" -o "$archive.part"
		printf '%s  %s\n' "$checksum" "$archive.part" | sha256sum -c -
		mv "$archive.part" "$archive"
	else
		printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -
	fi
	tar -xf "$archive" --strip-components=1 -C "$qjs_src"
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
