set shell := ["bash", "-euo", "pipefail", "-c"]
set script-interpreter := ["bash", "-euo", "pipefail"]
set dotenv-load

export PATH := "node_modules/.bin:" + env("PATH")

linux_arch := if arch() == "aarch64" { "arm64" } else if arch() == "x86_64" { "amd64" } else { error("unsupported arch: " + arch()) }
pkg_arch := if arch() == "x86_64" { "x64" } else if arch() == "aarch64" { "arm64" } else { error("unsupported arch: " + arch()) }
rpm_arch := if arch() == "aarch64" { "aarch64" } else if arch() == "x86_64" { "x86_64" } else { error("unsupported arch: " + arch()) }
app_id := `jq -r .id app/appinfo.json`
app_version := `jq -r .version app/appinfo.json`
vet_flags := "-vet -vet-cast -vet-style -vet-semicolon -vet-tabs -vet-atomic-access"
project_packages := "http,main,model,playback,sponsorblock,youtube"

# Show the available project tasks. No TV command runs by default.
default:
	@just --list

# Type-check Linux desktop, UI tests, TV entry points, and shared code.
[group('dev')]
check: host-clay host-quickjs
	odin check src {{vet_flags}} -vet-packages:{{project_packages}}
	odin check src {{vet_flags}} -vet-packages:{{project_packages}} -define:UI_TEST=true
	odin check src {{vet_flags}} -vet-packages:{{project_packages}} -define:UI_SHOWCASE=true
	odin check src/playback -no-entry-point {{vet_flags}} -vet-packages:{{project_packages}}
	odin check src {{vet_flags}} -vet-packages:{{project_packages}} -target:linux_arm32
	source scripts/env.sh; \
	if [[ -d "$WEBOS_TOOLCHAIN/android-sdk/ndk/$ANDROID_NDK_VERSION" ]]; then \
		ODIN_ANDROID_NDK="$WEBOS_TOOLCHAIN/android-sdk/ndk/$ANDROID_NDK_VERSION" odin check src {{vet_flags}} -vet-packages:{{project_packages}} -target:linux_arm64 -subtarget:android -minimum-os-version:29 -no-entry-point; \
		ODIN_ANDROID_NDK="$WEBOS_TOOLCHAIN/android-sdk/ndk/$ANDROID_NDK_VERSION" odin check src {{vet_flags}} -vet-packages:{{project_packages}} -target:linux_arm32 -subtarget:android -minimum-os-version:29 -no-entry-point; \
	fi
	shopt -s globstar; shellcheck -x scripts/**/*.sh tests/**/*.sh
	bun check

# Run independent suites in parallel. No TV access.
[group('dev')]
[parallel]
test: test-unit test-http test-ui test-native test-player test-reader-http

# Test the app and its imported packages in one process.
[group('dev')]
test-unit: host-clay host-quickjs (dir "build")
	odin test src -all-packages {{vet_flags}} -vet-packages:{{project_packages}} -out:build/unit-test -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
	odin test vendor/quickjs {{vet_flags}} -out:build/quickjs-test -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

# Check TLS safety and request recovery against a real local HTTPS server.
[group('dev')]
test-http:
	bun tests/http/run.ts

# Check partial-range recovery and its retry limit against a real local server.
[group('dev')]
test-reader-http:
	bun tests/playback/http-retry.ts

[private]
@dir path:
	mkdir -p {{quote(path)}}

# Build the ARM64 Clay archive when running on an ARM64 Linux host.
[private]
[script]
host-clay:
	if [[ {{arch()}} == aarch64 ]]; then
		mkdir -p vendor/clay/linux-arm64
		if [[ ! -f vendor/clay/linux-arm64/clay.a || vendor/clay/clay.h -nt vendor/clay/linux-arm64/clay.a ]]; then
			cc -fPIC -O3 -x c -DCLAY_IMPLEMENTATION -c vendor/clay/clay.h -o vendor/clay/linux-arm64/clay.o
			ar rcs vendor/clay/linux-arm64/clay.a vendor/clay/linux-arm64/clay.o
		fi
	fi

# Build the host QuickJS static archive from the pinned toolchain sources.
[private]
[script]
host-quickjs:
	source scripts/env.sh
	if [[ {{arch()}} == aarch64 ]]; then
		bash scripts/build-quickjs.sh vendor/quickjs/linux-arm64 cc
	else
		bash scripts/build-quickjs.sh vendor/quickjs/linux cc -march=x86-64 -mtune=generic
	fi

# Test deferred display metadata without a TV.
[group('dev')]
test-native:
	bash tests/native/run.sh
	bash tests/native/starfish.sh

# Test native player controls and lifecycle with only the LG boundary replaced.
[group('dev')]
test-player:
	bash tests/player/run.sh

# Test the real UI offscreen at TV sizes, without PNG export.
[group('dev')]
test-ui: host-clay (dir "build/ui-test")
	odin build src {{vet_flags}} -vet-packages:{{project_packages}} -define:UI_TEST=true -out:build/ui-test/leantube
	./build/ui-test/leantube 1080p

# Run the same UI tests and save size-prefixed images in build/ui-test.
[group('dev')]
screenshots: host-clay (dir "build/ui-test")
	odin build src {{vet_flags}} -vet-packages:{{project_packages}} -define:UI_TEST=true -define:UI_SCREENSHOTS=true -out:build/ui-test/leantube
	pids=(); for size in 720p 1080p 1440p 4k; do ./build/ui-test/leantube "$size" & pids+=($!); done; for pid in "${pids[@]}"; do wait "$pid"; done

# Render showcase screenshots from scripts/showcase.json into .github/screenshots.
[group('dev')]
showcase *args: host-clay (dir "build/showcase")
	odin build src {{vet_flags}} -vet-packages:{{project_packages}} -define:UI_SHOWCASE=true -out:build/showcase/leantube
	bun scripts/showcase.ts {{args}}

# Run the app (defaults to building and running the local Linux dev build).
[group('dev')]
[arg('platform', pattern='linux|webos|android')]
[script]
run platform="linux":
	case {{quote(platform)}} in
		linux)
			just build linux dev
			exec ./build/linux-{{linux_arch}}/dev/leantube
			;;
		webos)
			ares-launch {{app_id}}
			;;
		android)
			adb shell am start -n {{app_id}}.dev/{{app_id}}.LeanTubeActivity
			;;
	esac

# Build an artifact without accessing a device.
[group('build')]
[arg('platform', pattern='linux|amd64|arm64|webos|android')]
[arg('profile', pattern='dev|release')]
[script]
build platform="linux" profile="dev":
	case {{quote(platform)}} in
		linux) bash scripts/build-linux.sh '' {{quote(profile)}} ;;
		amd64|arm64) bash scripts/build-linux.sh {{quote(platform)}} {{quote(profile)}} ;;
		webos)
			bash scripts/build-webos.sh {{quote(profile)}}
			ares-package build/webos/{{profile}}/app -o build/webos/{{profile}}
			;;
		android) bash scripts/build-android.sh {{quote(profile)}} ;;
	esac

[group('build')]
bundle: (build "linux" "release")
	sh packaging/linux/bundle.sh "build/release/leantube-linux-{{pkg_arch}}.tar.zst"

[group('build')]
rpm version=app_version: (build "linux" "release")
	sh packaging/linux/rpm.sh "build/release/leantube-linux-{{rpm_arch}}.rpm" {{quote(version)}} "{{rpm_arch}}"

[group('dev')]
test-packaging:
	bash scripts/test-packaging.sh

[group('dev')]
check-packaging:
	shellcheck packaging/linux/*.sh scripts/build-linux.sh scripts/install-odroid.sh scripts/install-webos.sh scripts/prepare-aur.sh scripts/test-packaging.sh
	shellcheck --shell=bash --exclude=SC2034,SC2154 packaging/aur/leantube-bin/PKGBUILD.in packaging/aur/leantube-git/PKGBUILD
	desktop-file-validate packaging/linux/leantube.desktop
	if command -v actionlint >/dev/null 2>&1; then actionlint; fi

# Check native YouTube and SponsorBlock HTTPS on the B9 without opening an app.
[group('tv')]
test-tv-http:
	bash scripts/test-tv-http.sh

# Rebuild the vendored x86_64 Linux Clay static archive when clay.h changes.
[group('build')]
clay: (dir "build") (dir "vendor/clay/linux")
	cc -std=c99 -march=x86-64 -mtune=generic -fPIC -O3 -DCLAY_IMPLEMENTATION -x c -c vendor/clay/clay.h -o build/clay.o
	ar rcs vendor/clay/linux/clay.a build/clay.o

[group('dev')]
fmt:
	odinfmt src -w
	odinfmt tests -w
	odinfmt vendor/quickjs -w
	shfmt -w scripts packaging tests
	clang-format -i src/native/bridge.c src/native/clay.c src/native/foreign.c tests/native/fixture.c
	bun fmt

# Provision the toolchain, then build native libraries. No TV access.
[group('setup')]
setup: setup-toolchain setup-libs setup-reader

# Download pinned inputs and build the patched compiler. Explicit, not a build dependency.
[group('setup')]
setup-toolchain:
	bash scripts/setup-toolchain.sh

# Build native libraries with upstream Meson, CMake, and Ninja tasks.
[group('setup')]
setup-libs:
	bash scripts/setup-libs.sh

# Build pinned FFmpeg inputs for native playback and diagnostics.
[group('setup')]
setup-reader:
	bash scripts/setup-reader.sh

# Provision Android SDK/NDK and build Android native libraries in the toolchain cache.
[group('setup')]
setup-android:
	bash scripts/setup-android.sh

# Build the same reader against host libraries to isolate device/library differences.
[group('bench')]
bench-host: (dir "build/playback-bench")
	odin build tests/playback/host -o:speed -out:build/playback-bench/reader-host

# Build the app with explicit playback test entry points.
[group('bench')]
bench-build:
	bash scripts/build-webos.sh bench

# Install benchmark code, not media fixtures or request files.
[group('bench')]
bench-install: bench-build
	ares-package build/webos/bench/app -o build
	ares-install build/{{app_id}}_{{app_version}}_arm.ipk

# Serve a remux-only fixture from this computer, not from TV storage.
[group('bench')]
bench-fixture player_json:
	exec bun tests/playback/fixture.ts {{quote(player_json)}}

# Compare readers with a paced consumer. This is not a displayed-video test.
[group('bench')]
bench-reader player_json output mode="ffmpeg" seconds="90" start="0" seek_after="-1" seek_to="0":
	bun tests/playback/reader.ts {{quote(player_json)}} {{quote(output)}} {{quote(mode)}} {{quote(seconds)}} {{quote(start)}} {{quote(seek_after)}} {{quote(seek_to)}}

# Feed the LG decoder through the small C interface. Requires a free, active TV.
[group('bench')]
bench-decoder player_json output mode="curl-h3" seconds="60" start="0" seek_after="-1" seek_to="0":
	bun tests/playback/reader.ts --decode {{quote(player_json)}} {{quote(output)}} {{quote(mode)}} {{quote(seconds)}} {{quote(start)}} {{quote(seek_after)}} {{quote(seek_to)}}

# Run the same input selection and queue checks on the host, without TV access.
[group('bench')]
bench-reader-host player_json output mode="ffmpeg" seconds="90" start="0" seek_after="-1" seek_to="0": bench-host
	bun tests/playback/reader.ts --host {{quote(player_json)}} {{quote(output)}} {{quote(mode)}} {{quote(seconds)}} {{quote(start)}} {{quote(seek_after)}} {{quote(seek_to)}}

# Read bounded ranges without FFmpeg, audio, playback pacing, or media files.
[group('bench')]
bench-transport player_json output mode="curl-h3" mib="64" byte_offset="0":
	bun tests/playback/reader.ts --transport {{quote(player_json)}} {{quote(output)}} {{quote(mode)}} {{quote(mib)}} {{quote(byte_offset)}}

[group('bench')]
bench-transport-host player_json output mode="curl-h3" mib="64" byte_offset="0": bench-host
	bun tests/playback/reader.ts --host --transport {{quote(player_json)}} {{quote(output)}} {{quote(mode)}} {{quote(mib)}} {{quote(byte_offset)}}

# Run the headless ABI/layout regression on the TV, without opening an app.
[group('tv')]
test-tv-layout:
	bash scripts/test-tv-layout.sh

# Build the release IPK in build/release/<version>/ without TV access.
[group('build')]
build-package: (build "webos" "release")
	if [[ -d build/release/{{app_version}} ]]; then trash -- build/release/{{app_version}}; fi
	mkdir -p build/release/{{app_version}}
	cp build/webos/release/{{app_id}}_{{app_version}}_arm.ipk build/release/{{app_version}}/

# Bump the version, then commit and tag it. Pushing the tag publishes it.
[group('build')]
release part:
	bash scripts/release.sh {{quote(part)}}

# Check live search, cover download, resolution, and CDN access locally.
[group('dev')]
test-youtube: (dir "build")
	odin run tests/youtube -out:build/youtube-check

# Save private playback inputs on the host. No TV access.
[group('bench')]
bench-resolve id_file output_file: (dir "build")
	odin run tests/playback/resolve -out:build/playback-resolve -- {{quote(id_file)}} {{quote(output_file)}}

# Build a host reference or compare a captured picture. No TV access.
[group('bench')]
bench-reference *args:
	bun tests/playback/reference.ts {{args}}

# Check real Linus Tech Tips sponsor segments locally, without playback.
[group('dev')]
test-sponsorblock: (dir "build")
	odin run tests/sponsorblock -out:build/sponsorblock-check

# Fast code-only deployment. Use install after asset or library changes.
[group('tv')]
deploy-webos:
	bash scripts/build-webos.sh dev
	bash scripts/deploy-webos.sh

# Open the normal app directly. Positions are seconds.
[group('tv')]
play video_id position="0" paused="false":
	ares-launch {{app_id}} -p "$(jq -nc --arg id {{quote(video_id)}} --argjson position {{quote(position)}} --argjson paused {{quote(paused)}} '{action:"open",videoId:$id,position:$position,paused:$paused}')"

[group('tv')]
seek position:
	ares-launch {{app_id}} -p "$(jq -nc --argjson position {{quote(position)}} '{action:"seek",position:$position}')"

[group('tv')]
pause:
	ares-launch {{app_id}} -p '{"action":"pause"}'

[group('tv')]
resume:
	ares-launch {{app_id}} -p '{"action":"resume"}'

# Read player state without captures or UI navigation.
[group('tv')]
state:
	ares-shell -r 'cat /tmp/leantube-state.json' | jq .

# Install an existing artifact without rebuilding or launching it.
[group('tv')]
[arg('platform', pattern='odroid|webos|android')]
[arg('profile', pattern='dev|release')]
[script]
install platform profile="dev" device="":
	case {{quote(platform)}} in
		odroid) bash scripts/install-odroid.sh {{quote(profile)}} {{quote(device)}} ;;
		webos) bash scripts/install-webos.sh {{quote(profile)}} {{quote(device)}} ;;
		android)
			apk="build/leantube-android-{{profile}}.apk"
			adb_args=()
			if [[ -n {{quote(device)}} ]]; then adb_args=(-s {{quote(device)}}); fi
			adb "${adb_args[@]}" install -r "$apk"
			;;
	esac

# Check the process and media pipelines, not only the close reply.
[group('tv')]
stop:
	-ares-launch --close {{app_id}}
	ares-shell -r 'for i in 1 2 3 4 5; do if ! pidof leantube >/dev/null; then exit 0; fi; sleep 1; done; exit 1'
	bash scripts/luna.sh com.webos.media/getActivePipelines | jq -e --arg id {{app_id}} '[.[] | select(.appId == $id)] | length == 0' >/dev/null

[group('tv')]
[arg('target', pattern='webos|odroid')]
[script]
logs target="webos" lines="100":
	case {{quote(target)}} in
		webos)
			mkdir -p build
			ares-pull /tmp/leantube.log build >/dev/null
			tail -n {{quote(lines)}} build/leantube.log
			;;
		odroid)
			ssh odroid "tail -n {{quote(lines)}} /run/user/1000/leantube.log 2>/dev/null || tail -n {{quote(lines)}} /tmp/leantube.log"
			;;
	esac

[group('tv')]
status:
	bash scripts/luna.sh com.webos.media/getActivePipelines | jq --arg id {{app_id}} '[.[] | select(.appId == $id) | {id,mediaState,is_foreground,resource}]'

# Turn only the panel off or on. This is not standby, so apps keep running.
# A repeated request fails with the current state, so check the result state instead.
[group('tv')]
[arg('state', pattern='on|off')]
screen state:
	bash scripts/luna.sh com.webos.service.tvpower/power/{{ if state == "off" { "turnOffScreen" } else { "turnOnScreen" } }} | jq -er --arg want {{ quote(if state == "off" { "Screen Off" } else { "Active" }) }} 'if .state == $want then .state else error(.errorText // "unexpected screen state") end'

# This capture API requires dimensions. It warns when the picture did not change.
[group('tv')]
capture width="1920" height="1080":
	bash scripts/capture.sh {{quote(width)}} {{quote(height)}}

[group('dev')]
clean:
	if [[ -d build ]]; then trash -- build; fi
