#!/usr/bin/env bash
set -euo pipefail
archives=${1:-build/release}
out="$PWD/build/package-tests"
rm -rf "$out"
checksum_x86_64=$(sha256sum "$archives/leantube-linux-x64.tar.zst")
if [[ -f "$archives/leantube-linux-arm64.tar.zst" ]]; then
	checksum_aarch64=$(sha256sum "$archives/leantube-linux-arm64.tar.zst")
else
	# makepkg on x86-64 never fetches the aarch64 source; the release sets the real digest.
	echo "no aarch64 archive in $archives; the recipe gets a placeholder digest" >&2
	checksum_aarch64="$(printf '0%.0s' {1..64})  placeholder"
fi
bash scripts/prepare-aur.sh 0.0.0 "${checksum_x86_64%% *}" "${checksum_aarch64%% *}" "$out"

# use the local archive; never download an unpublished test release.
cp "$archives/leantube-linux-x64.tar.zst" "$out/leantube-bin/leantube-bin-0.0.0-linux-x64.tar.zst"
makepkg --dir "$out/leantube-bin" --force --noconfirm

# build the current checkout rather than the older public main branch.
source="$out/leantube-git/src/leantube"
mkdir -p "$source"
tar --exclude='./.git' --exclude='./build' --exclude='./.cache' --exclude='./node_modules' -cf - . | tar -xf - -C "$source"
git_makepkg_flags=(--dir "$out/leantube-git" --noextract --force --noconfirm)
if ! pacman -T 'odin>=dev_2026_12' >/dev/null 2>&1; then
	# Allow testing against a newer Odin outside pacman while Arch's package lags.
	git_makepkg_flags+=(--nodeps)
fi
makepkg "${git_makepkg_flags[@]}"

for package in leantube-bin leantube-git; do
	directory="$out/$package"
	report=$(namcap "$directory/PKGBUILD" "$directory/"*.pkg.tar.zst)
	printf '%s\n' "$report"
	if [[ $report == *' E: '* ]]; then exit 1; fi
	root="$directory/pkg/$package"
	test -x "$root/usr/bin/leantube"
	if grep -q 'not found' < <(ldd "$root/usr/bin/leantube"); then exit 1; fi
	test -f "$root/usr/share/applications/leantube.desktop"
	test -f "$root/usr/share/icons/hicolor/scalable/apps/leantube.svg"
	for license in LICENSE fonts.txt icons.txt qr.txt clay.txt; do
		test -s "$root/usr/share/licenses/$package/$license"
	done
done
