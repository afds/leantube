#!/bin/sh
set -eu
# Run from the source tree.
dest=${1:?package root required}
package=${2:-leantube}
arch=amd64
if [ "$(uname -m)" = "aarch64" ]; then arch=arm64; fi
bin=${3:-build/linux-$arch/release/leantube}
install -Dm755 "$bin" "$dest/usr/bin/leantube"
install -Dm644 packaging/linux/leantube.desktop "$dest/usr/share/applications/leantube.desktop"
install -Dm644 app/icon.svg "$dest/usr/share/icons/hicolor/scalable/apps/leantube.svg"
licenses="$dest/usr/share/licenses/$package"
install -Dm644 LICENSE "$licenses/LICENSE"
install -Dm644 app/fonts/OFL.txt "$licenses/fonts.txt"
install -Dm644 app/icons/LICENSE "$licenses/icons.txt"
install -Dm644 vendor/qr/LICENSE "$licenses/qr.txt"
install -Dm644 vendor/clay/LICENSE.md "$licenses/clay.txt"
install -Dm644 vendor/quickjs/LICENSE "$licenses/quickjs.txt"
