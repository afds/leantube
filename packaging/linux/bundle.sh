#!/bin/sh
set -eu
out=${1:?output .tar.zst path required}
arch=amd64
if [ "$(uname -m)" = "aarch64" ]; then arch=arm64; fi
bin=build/linux-$arch/release/leantube
mkdir -p "$(dirname "$out")"
tar --zstd -cf "$out" \
	"$bin" \
	packaging/linux/leantube.desktop \
	app/icon.svg \
	packaging/linux/install.sh \
	LICENSE \
	app/fonts/OFL.txt \
	app/icons/LICENSE \
	vendor/qr/LICENSE \
	vendor/clay/LICENSE.md \
	vendor/quickjs/LICENSE
