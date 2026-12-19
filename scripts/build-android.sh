#!/usr/bin/env bash
set -euo pipefail
source scripts/env.sh

mode="${1:-dev}"
case "$mode" in
dev | debug)
	mode="dev"
	odin_flags=(-debug)
	gradle_task="assembleDebug"
	apk_src="android/app/build/outputs/apk/debug/app-debug.apk"
	;;
release)
	odin_flags=(-o:speed)
	gradle_task="assembleRelease"
	apk_src="android/app/build/outputs/apk/release/app-release.apk"
	;;
*)
	printf 'usage: %s [dev|release]\n' "$0" >&2
	exit 2
	;;
esac

ANDROID_SDK_DIR="${ANDROID_SDK_DIR:-$WEBOS_TOOLCHAIN/android-sdk}"
ANDROID_NDK_DIR="$ANDROID_SDK_DIR/ndk/$ANDROID_NDK_VERSION"
ANDROID_PLATFORM_DIR="$WEBOS_TOOLCHAIN/android-platform"
ANDROID_ABIS="${ANDROID_ABIS:-arm64-v8a armeabi-v7a}"

if [[ ! -d "$ANDROID_NDK_DIR" ]]; then
	printf 'Android NDK missing in %s; run just setup-android first\n' "$ANDROID_NDK_DIR" >&2
	exit 1
fi

export ODIN_ANDROID_NDK="$ANDROID_NDK_DIR"
export ANDROID_HOME="$ANDROID_SDK_DIR"
unset ANDROID_SDK_ROOT

IFS=. read -r ver_major ver_minor ver_patch <<<"$app_version"
app_version_code=$((10#$ver_major * 10000 + 10#$ver_minor * 100 + 10#$ver_patch))

jni_root="$PWD/build/android/jniLibs"
mkdir -p "$jni_root"

# Remove ABI directories not requested in ANDROID_ABIS without wiping unchanged libs.
for existing in "$jni_root"/*; do
	[[ -d "$existing" ]] || continue
	name=${existing##*/}
	if [[ " $ANDROID_ABIS " != *" $name "* ]]; then
		rm -rf "$existing"
	fi
done

build_abi() {
	local abi="$1"
	local odin_target=""
	case "$abi" in
	arm64-v8a) odin_target="linux_arm64" ;;
	armeabi-v7a) odin_target="linux_arm32" ;;
	x86_64) odin_target="linux_amd64" ;;
	*)
		printf 'unsupported Android ABI: %s\n' "$abi" >&2
		return 2
		;;
	esac

	local lib_dir="$ANDROID_PLATFORM_DIR/$abi"
	if [[ ! -f "$lib_dir/libSDL3.so" || ! -f "$lib_dir/libclay.a" ]]; then
		printf 'Android native libraries missing for %s; run just setup-android first\n' "$abi" >&2
		return 1
	fi

	local out_abi="$jni_root/$abi"
	mkdir -p "$out_abi"
	cp -L -u "$lib_dir/libSDL3.so" "$out_abi/libSDL3.so"
	cp -L -u "$lib_dir/libSDL3_ttf.so" "$out_abi/libSDL3_ttf.so"
	cp -L -u "$lib_dir/libSDL3_image.so" "$out_abi/libSDL3_image.so"

	local odin_bin="odin"
	if ! command -v "$odin_bin" >/dev/null 2>&1; then
		odin_bin="$WEBOS_ODIN"
	fi
	local abi_odin_flags=("${odin_flags[@]}")
	if [[ "$abi" == armeabi-v7a ]]; then
		# Android armeabi-v7a uses the softfp AAPCS ABI; stock Odin treats float
		# structs as hard-float HFAs on linux_arm32, breaking Clay/SDL C calls.
		if [[ ! -x "$WEBOS_ODIN" ]]; then
			printf 'patched softfp Odin missing at %s; run just setup-toolchain first\n' "$WEBOS_ODIN" >&2
			return 1
		fi
		odin_bin="$WEBOS_ODIN"
		# Upstream LLVM hits an Align assertion at -o:speed/-o:size on linux_arm32 android.
		if [[ "$mode" == release ]]; then
			abi_odin_flags=(-o:minimal)
		fi
	fi

	printf 'building libmain.so for Android %s (%s)...\n' "$abi" "$mode"
	"$odin_bin" build src \
		-target:"$odin_target" \
		-subtarget:android \
		-minimum-os-version:29 \
		-build-mode:shared \
		-no-entry-point \
		"${abi_odin_flags[@]}" \
		-define:APP_ID="$app_id" \
		-define:APP_VERSION="$app_version" \
		-extra-linker-flags:"-L$lib_dir -lSDL3 -lSDL3_ttf -lSDL3_image -lclay -lqjs -llog -landroid" \
		-out:"$out_abi/libmain.so"
	if [[ "$mode" == release ]]; then
		"$ANDROID_NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded "$out_abi/libmain.so"
	fi
}

pids=()
for abi in $ANDROID_ABIS; do
	build_abi "$abi" &
	pids+=("$!")
done
for pid in "${pids[@]}"; do
	wait "$pid"
done

if ! command -v gradle >/dev/null 2>&1; then
	printf 'missing gradle; install Gradle 9.9+ first\n' >&2
	exit 1
fi
gradle -p android "$gradle_task" \
	-PSDL_JAVA_DIR="$WEBOS_TOOLCHAIN/src/SDL/android-project/app/src/main/java" \
	-PJNI_LIBS_DIR="$jni_root" \
	-PAPP_VERSION_NAME="$app_version" \
	-PAPP_VERSION_CODE="$app_version_code"

out_apk="build/leantube-android-$mode.apk"
cp "$apk_src" "$out_apk"
printf 'built %s (%s)\n' "$out_apk" "$ANDROID_ABIS"
