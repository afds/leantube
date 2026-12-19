#!/usr/bin/env bash
set -euo pipefail
source scripts/env.sh

ANDROID_SDK_DIR="${ANDROID_SDK_DIR:-$WEBOS_TOOLCHAIN/android-sdk}"
ANDROID_NDK_DIR="$ANDROID_SDK_DIR/ndk/$ANDROID_NDK_VERSION"
ANDROID_PLATFORM_DIR="$WEBOS_TOOLCHAIN/android-platform"
ANDROID_ABIS="${ANDROID_ABIS:-arm64-v8a armeabi-v7a}"

mkdir -p "$ANDROID_SDK_DIR"

find_sdk_tool() {
	local name="$1"
	if [[ -n "${ANDROID_HOME:-}" && -x "$ANDROID_HOME/cmdline-tools/latest/bin/$name" ]]; then
		printf '%s\n' "$ANDROID_HOME/cmdline-tools/latest/bin/$name"
	elif [[ -x "/opt/android-sdk/cmdline-tools/latest/bin/$name" ]]; then
		printf '%s\n' "/opt/android-sdk/cmdline-tools/latest/bin/$name"
	elif command -v "$name" >/dev/null 2>&1; then
		command -v "$name"
	fi
}

android_cli=$(find_sdk_tool android)
sdkmanager_cli=$(find_sdk_tool sdkmanager)

install_pkg() {
	local pkg="$1"
	if [[ -d "$ANDROID_SDK_DIR/$pkg" ]]; then
		return 0
	fi
	printf 'installing Android SDK package %s...\n' "$pkg"
	if [[ -n "$android_cli" ]]; then
		printf 'y\n%.0s' {1..5} | "$android_cli" --no-metrics sdk --sdk="$ANDROID_SDK_DIR" install "$pkg"
	elif [[ -n "$sdkmanager_cli" ]]; then
		local sdk_pkg="${pkg//\//;}"
		printf 'y\n%.0s' {1..10} | "$sdkmanager_cli" --sdk_root="$ANDROID_SDK_DIR" --licenses >/dev/null
		printf 'y\n%.0s' {1..5} | "$sdkmanager_cli" --sdk_root="$ANDROID_SDK_DIR" "$sdk_pkg"
	else
		printf 'missing Android SDK package %s and no android/sdkmanager CLI found\n' "$pkg" >&2
		exit 1
	fi
}

install_pkg "platforms/android-$ANDROID_PLATFORM_VERSION"
install_pkg "build-tools/$ANDROID_BUILD_TOOLS_VERSION"
install_pkg "ndk/$ANDROID_NDK_VERSION"

if [[ ! -d "$WEBOS_TOOLCHAIN/src/SDL" || ! -d "$WEBOS_TOOLCHAIN/src/SDL_ttf" || ! -d "$WEBOS_TOOLCHAIN/src/SDL_image" ]]; then
	printf 'SDL3 sources missing in %s/src; run just setup-toolchain first\n' "$WEBOS_TOOLCHAIN" >&2
	exit 1
fi

toolchain_file="$ANDROID_NDK_DIR/build/cmake/android.toolchain.cmake"
jobs="$(nproc)"
ccache_args=()
if command -v ccache >/dev/null 2>&1; then
	export CCACHE_DIR="$WEBOS_TOOLCHAIN/ccache"
	ccache_args=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
fi

for abi in $ANDROID_ABIS; do
	build_dir="$WEBOS_TOOLCHAIN/build/android-$abi"
	out_dir="$ANDROID_PLATFORM_DIR/$abi"
	mkdir -p "$out_dir"
	printf 'building Android native libraries for %s...\n' "$abi"
	cmake -S scripts/platform -B "$build_dir" -G Ninja \
		-DCMAKE_TOOLCHAIN_FILE="$toolchain_file" \
		-DANDROID_ABI="$abi" \
		-DANDROID_PLATFORM=android-29 \
		-DANDROID_STL=c++_static \
		-DCMAKE_BUILD_TYPE=Release \
		-DSOURCE_ROOT="$WEBOS_TOOLCHAIN/src" \
		-DPROJECT_ROOT="$PWD" \
		"${ccache_args[@]}"
	cmake --build "$build_dir" --parallel "$jobs"

	cp -L "$build_dir/SDL/libSDL3.so" "$out_dir/libSDL3.so"
	cp -L "$build_dir/SDL_ttf/libSDL3_ttf.so" "$out_dir/libSDL3_ttf.so"
	cp -L "$build_dir/SDL_image/libSDL3_image.so" "$out_dir/libSDL3_image.so"
	"$ANDROID_NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded \
		"$out_dir/libSDL3.so" "$out_dir/libSDL3_ttf.so" "$out_dir/libSDL3_image.so"
	cp -L "$build_dir/libclay.a" "$out_dir/libclay.a"
	cp -L "$build_dir/libqjs.a" "$out_dir/libqjs.a"
done

printf 'Android native libraries built for: %s\n' "$ANDROID_ABIS"
