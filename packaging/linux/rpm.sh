#!/bin/sh
set -eu
umask 022
# RPM package: reuses install.sh so binary, desktop entry, icon, and
# licenses stay aligned with the Arch and Debian packages.
out=${1:?output .rpm path required}
version=${2:?package version required}
arch=${3:?RPM architecture required}

case $arch in
x86_64) bin_arch=amd64 ;;
aarch64) bin_arch=arm64 ;;
*)
	echo "unsupported RPM architecture: $arch" >&2
	exit 1
	;;
esac

bin=${4:-build/linux-$bin_arch/release/leantube}

case $version in
[0-9]*[!0-9A-Za-z.+:~^]* | [!0-9]*)
	echo "invalid RPM version: $version" >&2
	exit 1
	;;
esac

if ! command -v rpmbuild >/dev/null 2>&1; then
	echo "rpmbuild is required to build RPM packages" >&2
	exit 1
fi

topdir=$(mktemp -d)
trap 'rm -rf "$topdir"' EXIT
mkdir -p "$topdir/BUILD" "$topdir/BUILDROOT" "$topdir/RPMS" "$topdir/SOURCES" "$topdir/SPECS" "$topdir/SRPMS" "$topdir/stage"
chmod 0755 "$topdir" "$topdir/stage"

sh packaging/linux/install.sh "$topdir/stage" leantube "$bin"

cat >"$topdir/SPECS/leantube.spec" <<EOF
%global debug_package %{nil}
%global _build_id_links none
%global __strip /bin/true

Name:           leantube
Version:        $version
Release:        1
Summary:        Lightweight native YouTube client for TV and desktop
License:        MIT AND Zlib AND ISC AND OFL-1.1
URL:            https://github.com/hyperpuncher/leantube
Requires:       hicolor-icon-theme

%description
Native YouTube client built with Odin, SDL3, Clay, and libmpv.

%install
cp -a "$topdir/stage/." "%{buildroot}/"

%files
/usr/bin/leantube
/usr/share/applications/leantube.desktop
/usr/share/icons/hicolor/scalable/apps/leantube.svg
%dir /usr/share/licenses/leantube
%license /usr/share/licenses/leantube/LICENSE
%license /usr/share/licenses/leantube/fonts.txt
%license /usr/share/licenses/leantube/icons.txt
%license /usr/share/licenses/leantube/qr.txt
%license /usr/share/licenses/leantube/clay.txt
%license /usr/share/licenses/leantube/quickjs.txt
EOF

rpmbuild -bb --target "$arch" --define "_topdir $topdir" --define "_rpmdir $topdir/RPMS" "$topdir/SPECS/leantube.spec"

built="$topdir/RPMS/$arch/leantube-$version-1.$arch.rpm"
if [ ! -f "$built" ]; then
	echo "expected RPM artifact not found: $built" >&2
	exit 1
fi

mkdir -p "$(dirname "$out")"
cp "$built" "$out"
