#!/usr/bin/env bash
# Build a .deb for Debian and Ubuntu.
#
# Architecture: all, and that is a claim about the contents rather than a
# convenience -- everything shipped here is Python source. The two things the
# app needs compiled, Pillow and libmpv, come from the distribution, so the
# package is also independent of which Python 3 the target happens to have.
# That is what makes one file work on Debian 12, Ubuntu 24.04 and everything
# after them; the check below fails the build if a compiled extension ever
# creeps into the tree and quietly ties it to one.
#
# The four bundled dependencies are the ones Debian does not package. All are
# pure Python and none of them is Pillow-sized, so they go in a private
# directory rather than into dist-packages, where they would collide with a
# pip install of the same name.
#
# Run gen_pkg.sh --skip-build first, for the compiled translations and the
# shader pack.
#
# Needs: python3 with pip, dpkg-deb.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(grep '^CLIENT_VERSION' jellyfin_mpv_shim/constants.py | cut -d '"' -f 2)
app_id=com.github.iwalton3.jellyfin-mpv-shim
package=jellyfin-mpv-shim
libdir="/usr/share/$package"

# 3.0.0pre13 is a pre-release, and to dpkg it is a version *after* 3.0.0 --
# alphanumerics sort above nothing at all. "~" is the one character that sorts
# below the empty string, so 3.0.0~pre13 upgrades to 3.0.0 as intended.
deb_version=$(echo "$version" | sed -E 's/(pre|rc|a|b)([0-9])/~\1\2/')

# Every build of a given commit range carries the same CLIENT_VERSION, so
# without this apt has no reason to consider a newer build an upgrade at all.
if [[ "${GITHUB_RUN_NUMBER:-}" != "" ]]
then
    deb_version="${deb_version}+build.${GITHUB_RUN_NUMBER}"
fi

stage="build/deb/$package"
rm -rf "$stage"
mkdir -p "$stage/DEBIAN" "$stage$libdir" "$stage/usr/bin"

echo "==> $package $deb_version (all)"

# --- payload ----------------------------------------------------------------
python3 -m pip install --no-cache-dir --no-compile --no-deps --target "$stage$libdir" .
python3 -m pip install --no-cache-dir --no-compile --no-deps --target "$stage$libdir" \
    python-mpv python-mpv-jsonipc jellyfin-apiclient-python pypresence
rm -rf "${stage:?}${libdir:?}"/bin "${stage:?}${libdir:?}"/*.dist-info

# -print -quit rather than a pipe into `grep -q`: grep leaves early on a
# match, find dies of SIGPIPE, and pipefail then reports the whole check as
# failed exactly when it found what it was looking for.
if [[ ! -d "$stage$libdir/jellyfin_mpv_shim/default_shader_pack" ]] || \
   [[ -z "$(find "$stage$libdir/jellyfin_mpv_shim/messages" -name '*.mo' -print -quit)" ]]
then
    echo "build_deb.sh: no shader pack or no compiled translations in the" >&2
    echo "payload. Run ./gen_pkg.sh --skip-build first." >&2
    exit 1
fi

# The whole basis of Architecture: all.
if [[ -n "$(find "$stage$libdir" -name '*.so' -print -quit)" ]]
then
    echo "build_deb.sh: a compiled extension is in the payload:" >&2
    find "$stage$libdir" -name '*.so' >&2
    exit 1
fi

# --- entry point ------------------------------------------------------------
cat > "$stage/usr/bin/$package" <<LAUNCHER_EOF
#!/usr/bin/python3
"""Start Jellyfin MPV Shim from its private library directory."""

import sys

sys.path.insert(0, "$libdir")

from jellyfin_mpv_shim.mpv_shim import main

sys.exit(main())
LAUNCHER_EOF
chmod 755 "$stage/usr/bin/$package"

# --- desktop integration ----------------------------------------------------
# No maintainer scripts: desktop-file-utils and the icon theme both declare
# dpkg triggers on these directories, so installing here is enough for the
# menu entry and the icon to appear.
install -Dm644 "jellyfin_mpv_shim/integration/$app_id.desktop" \
    "$stage/usr/share/applications/$app_id.desktop"
install -Dm644 "jellyfin_mpv_shim/integration/$app_id.appdata.xml" \
    "$stage/usr/share/metainfo/$app_id.appdata.xml"
for size in 16 32 48 64 128 256
do
    install -Dm644 "jellyfin_mpv_shim/integration/jellyfin-$size.png" \
        "$stage/usr/share/icons/hicolor/${size}x${size}/apps/$app_id.png"
done

# --- documentation ----------------------------------------------------------
install -d "$stage/usr/share/doc/$package"
cat > "$stage/usr/share/doc/$package/copyright" <<'COPYRIGHT_EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: jellyfin-mpv-shim
Source: https://github.com/jellyfin/jellyfin-mpv-shim

Files: *
Copyright: Izzie Walton and the Jellyfin MPV Shim contributors
License: GPL-3.0-or-later

License: GPL-3.0-or-later
 This program is free software: you can redistribute it and/or modify it
 under the terms of the GNU General Public License as published by the Free
 Software Foundation, either version 3 of the License, or (at your option)
 any later version.
 .
 This program is distributed in the hope that it will be useful, but WITHOUT
 ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
 more details.
 .
 On Debian systems, the complete text of the GNU General Public License
 version 3 can be found in "/usr/share/common-licenses/GPL-3".
COPYRIGHT_EOF

{
    echo "$package ($deb_version) unstable; urgency=medium"
    echo
    echo "  * Build of $version from ${GITHUB_SHA:-the working tree}."
    echo
    echo " -- Jellyfin MPV Shim packaging <noreply@github.com>  $(date -R)"
} | gzip -9n > "$stage/usr/share/doc/$package/changelog.Debian.gz"

# --- control ----------------------------------------------------------------
# python3-pil rather than a bundled Pillow: it is the one dependency with a
# compiled extension, and Debian builds it against libraqm -- which is what
# gives the browser kerning and bidi, and is not a given elsewhere.
#
# pystray is only Recommends because the app is written to do without it: no
# tray icon, everything else as usual. fonts-dejavu-core is not, because
# DejaVu Sans is the only font the browser looks for on Linux and every text
# measurement in the layout is taken from it.
cat > "$stage/DEBIAN/control" <<CONTROL_EOF
Package: $package
Version: $deb_version
Architecture: all
Maintainer: Jellyfin MPV Shim packaging <noreply@github.com>
Section: video
Priority: optional
Homepage: https://github.com/jellyfin/jellyfin-mpv-shim
Depends: python3 (>= 3.9), python3-pil (>= 9), python3-requests, python3-websocket, libmpv2, fonts-dejavu-core
Recommends: python3-pystray, python3-xlib, mpv
Suggests: gir1.2-ayatanaappindicator3-0.1
Installed-Size: $(du -sk "$stage" | cut -f1)
Description: Cast media from Jellyfin to MPV
 Jellyfin MPV Shim is a Jellyfin client that plays through MPV. It appears
 as a cast target for the Jellyfin mobile and web apps, and browses the
 library itself in an interface drawn inside the player window.
 .
 It supports SyncPlay, subtitle and audio track selection, transcoding when
 direct play is not possible, shader packs, and Live TV.
CONTROL_EOF

mkdir -p publish/Deb
out="publish/Deb/${package}_${deb_version}_all.deb"
rm -f "$out"
dpkg-deb --root-owner-group --build "$stage" "$out" > /dev/null

echo "Wrote $out ($(du -h --apparent-size "$out" | cut -f1))"
dpkg-deb --info "$out" | sed -n '2,12p'
