#!/usr/bin/env bash
set -euo pipefail

host_arch=$(uname -m)
default_arch=amd64
if [ "$host_arch" = "aarch64" ]; then default_arch=arm64; fi
arch="${1:-$default_arch}"
profile=${2:-dev}
odin_flags=(-source-code-locations:filename)
native_link_flags=(-no-rpath)
cross_link_flags=()
case "$profile" in
dev)
	odin_flags+=(-debug)
	;;
release)
	odin_flags+=(-o:speed)
	native_link_flags+=(-extra-linker-flags:-s)
	cross_link_flags+=(-s)
	;;
*)
	echo 'expected dev or release' >&2
	exit 2
	;;
esac
out="build/linux-$arch/$profile/leantube"
mkdir -p "$(dirname "$out")"

if [ "$arch" = "amd64" ] && [ "$host_arch" = "x86_64" ]; then
	bash scripts/build-quickjs.sh vendor/quickjs/linux cc -march=x86-64 -mtune=generic
	odin build src -out:"$out" "${odin_flags[@]}" "${native_link_flags[@]}"
	exit 0
fi

if [ "$arch" = "arm64" ] && [ -z "${SYSROOT:-}" ] && [ -z "${ARM64_SYSROOT:-}" ] && [ "$host_arch" = "aarch64" ]; then
	mkdir -p vendor/clay/linux-arm64
	if [ ! -f vendor/clay/linux-arm64/clay.a ] || [ vendor/clay/clay.h -nt vendor/clay/linux-arm64/clay.a ]; then
		cc -fPIC -O3 -x c -DCLAY_IMPLEMENTATION -c vendor/clay/clay.h -o vendor/clay/linux-arm64/clay.o
		ar rcs vendor/clay/linux-arm64/clay.a vendor/clay/linux-arm64/clay.o
	fi
	bash scripts/build-quickjs.sh vendor/quickjs/linux-arm64 cc
	odin build src -out:"$out" "${odin_flags[@]}" "${native_link_flags[@]}"
	exit 0
fi

if [ "$arch" != "arm64" ]; then
	echo "error: expected amd64 or arm64 (amd64 requires an amd64 host)" >&2
	exit 1
fi

SYSROOT="${SYSROOT:-${ARM64_SYSROOT:-$HOME/.cache/arm64-sysroot}}"
if [ ! -d "$SYSROOT/usr/lib" ]; then
	echo "error: missing arm64 sysroot at $SYSROOT (set SYSROOT or sync ~/.cache/arm64-sysroot)" >&2
	exit 1
fi

mkdir -p vendor/clay/linux-arm64
cc_flags=(--target=aarch64-unknown-linux-gnu "--sysroot=$SYSROOT" -isystem "$SYSROOT/usr/include")

clay_a="vendor/clay/linux-arm64/clay.a"
if [ ! -f "$clay_a" ] || [ vendor/clay/clay.h -nt "$clay_a" ]; then
	clang "${cc_flags[@]}" -fPIC -O3 -x c -DCLAY_IMPLEMENTATION -c vendor/clay/clay.h -o vendor/clay/linux-arm64/clay.o
	ar rcs "$clay_a" vendor/clay/linux-arm64/clay.o
fi

qjs_a="vendor/quickjs/linux-arm64/libqjs.a"
bash scripts/build-quickjs.sh vendor/quickjs/linux-arm64 clang "${cc_flags[@]}"

odin build src -target:linux_arm64 -use-single-module -build-mode:obj -out:"${out}.o" "${odin_flags[@]}"
clang "${cc_flags[@]}" -fuse-ld=lld "${cross_link_flags[@]}" \
	"${out}.o" \
	"$clay_a" \
	"$qjs_a" \
	-L"$SYSROOT/opt/ffmpeg-amlogic/lib" -L"$SYSROOT/usr/lib" \
	-Wl,-rpath,/opt/ffmpeg-amlogic/lib \
	-lSDL3 -lSDL3_ttf -lSDL3_image -lcurl -lmpv -lm \
	-o "$out"
rm -f "${out}.o"
