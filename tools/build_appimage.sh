#!/usr/bin/env bash
# Build a self-contained AppImage of the working tree.
#
# The AppImage carries the interpreter, the standard library, every Python
# dependency and libmpv with its own dependency closure, so the only things it
# asks of the host are glibc, the graphics stack and a font. That makes the
# build host's glibc the compatibility floor, so CI runs this on the oldest
# runner image rather than the newest: Ubuntu 24.04, glibc 2.39. The libmpv it
# bundles is built by tools/build_mpv.sh instead of taken from that
# distribution -- see there for why.
#
# Run tools/build_mpv.sh and gen_pkg.sh --skip-build first. The second one is
# what puts the compiled translations and the shader pack in the working tree,
# and the wheel installed below picks them up from there; neither is in git.
#
# Needs: python3 with pip, curl, patchelf, file, desktop-file-utils, binutils,
# fonts-dejavu-core, and libfribidi/libpipewire/libjack.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(grep '^CLIENT_VERSION' jellyfin_mpv_shim/constants.py | cut -d '"' -f 2)
app_id=com.github.iwalton3.jellyfin-mpv-shim

arch=$(uname -m)
case "$arch" in
    x86_64|aarch64) ;;
    *)
        echo "build_appimage.sh: no AppImage tooling for '$arch'." >&2
        exit 1
        ;;
esac

work="build/appimage"
appdir="$work/AppDir"
tools="$work/tools"
rm -rf "$work"
mkdir -p "$appdir/usr/bin" "$appdir/usr/lib" "$appdir/usr/share" "$tools"

pyver=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')
pyhome=$(python3 -c 'import sys; print(sys.base_prefix)')
site="$appdir/usr/lib/python$pyver/site-packages"

echo "==> Python $pyver on $arch"

# --- interpreter and standard library ---------------------------------------
# Copied rather than built: the AppRun points PYTHONHOME at usr/, so the
# stdlib only has to sit at the path the interpreter derives from it. The
# .pyc files come along deliberately -- an AppImage is mounted read only, so
# anything not compiled here is recompiled on every single start.
install -Dm755 "$(readlink -f "$(command -v python3)")" "$appdir/usr/bin/python3"
cp -a "$pyhome/lib/python$pyver" "$appdir/usr/lib/"
rm -rf \
    "$appdir/usr/lib/python$pyver/test" \
    "$appdir/usr/lib/python$pyver/idlelib" \
    "$appdir/usr/lib/python$pyver/tkinter" \
    "$appdir/usr/lib/python$pyver/turtledemo" \
    "$appdir/usr/lib/python$pyver/ensurepip" \
    "$appdir/usr/lib/python$pyver/config-"*

# --- the application and its dependencies -----------------------------------
# --target rather than a venv: a venv records absolute paths of the machine
# that made it, and this tree is going to be mounted somewhere else entirely.
python3 -m pip install --no-cache-dir --upgrade --target "$site" ".[systray,discord]"
# Not fatal: a dependency is allowed to ship a file that will not compile on
# this interpreter, and the only cost is that one file being compiled again at
# import time.
python3 -m compileall -q "$site" > /dev/null || true

# An architecture-independent AppImage would be a lie -- Pillow ships a
# compiled extension -- but a *missing* one is a silent one, since the app
# falls back to the CLI when Pillow will not import.
if [[ -z "$(find "$site/PIL" -maxdepth 1 -name '_imaging*.so' -print -quit)" ]]
then
    echo "build_appimage.sh: Pillow installed without its compiled extension." >&2
    exit 1
fi

# --- desktop integration ----------------------------------------------------
install -Dm644 "jellyfin_mpv_shim/integration/$app_id.desktop" \
    "$appdir/usr/share/applications/$app_id.desktop"
install -Dm644 "jellyfin_mpv_shim/integration/$app_id.appdata.xml" \
    "$appdir/usr/share/metainfo/$app_id.appdata.xml"
for size in 16 32 48 64 128 256
do
    install -Dm644 "jellyfin_mpv_shim/integration/jellyfin-$size.png" \
        "$appdir/usr/share/icons/hicolor/${size}x${size}/apps/$app_id.png"
done

# Fonts. Pillow resolves a bare "DejaVuSans.ttf" by walking the fonts
# directory of every entry in XDG_DATA_DIRS, which the AppRun prefixes with
# our own share/ -- so bundling them here is what keeps the library browser
# from falling back to Pillow's bitmap default on a host without DejaVu.
# libass takes subtitle fonts from the host's fontconfig, as it should.
for font in /usr/share/fonts/truetype/dejavu/DejaVu*.ttf
do
    install -Dm644 "$font" "$appdir/usr/share/fonts/truetype/dejavu/$(basename "$font")"
done

# --- entry point ------------------------------------------------------------
# pip --target writes no console script, and the one setuptools generates
# would hard-code the build machine's interpreter path anyway.
cat > "$appdir/usr/bin/jellyfin-mpv-shim" <<'LAUNCHER_EOF'
#!/usr/bin/env python3
"""Entry point of the AppImage.

Everything the app dlopens goes through the dynamic loader, which reads the
LD_LIBRARY_PATH the AppRun sets -- except libmpv. python-mpv resolves that one
with ``ctypes.util.find_library``, which asks the host's ldconfig cache and a
compiler if it can find one, and neither of those has ever heard of the copy
inside this bundle. So the lookup is answered here, before ``import mpv``
happens anywhere.
"""

import ctypes.util
import os
import sys

APPDIR = os.environ.get("APPDIR") or os.path.dirname(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
)

#: ctypes name -> soname of the copy in the bundle.
BUNDLED = {"mpv": "libmpv.so.2"}

_host_find_library = ctypes.util.find_library


def find_library(name):
    soname = BUNDLED.get(name)
    if soname is not None:
        for libdir in ("lib", os.path.join("lib", os.uname().machine + "-linux-gnu")):
            path = os.path.join(APPDIR, "usr", libdir, soname)
            if os.path.exists(path):
                return path
    return _host_find_library(name)


ctypes.util.find_library = find_library

from jellyfin_mpv_shim.mpv_shim import main

sys.exit(main())
LAUNCHER_EOF
chmod +x "$appdir/usr/bin/jellyfin-mpv-shim"

cat > "$work/AppRun" <<'APPRUN_EOF'
#!/bin/sh
# Entry point of the AppImage: put the bundle's Python, libraries and data
# ahead of the host's, then start the app.
set -e
HERE="$(dirname "$(readlink -f "$0")")"
export APPDIR="${APPDIR:-$HERE}"

PYVER="$(basename "$(ls -d "$APPDIR"/usr/lib/python3.* | head -n 1)")"

# PYTHONHOME is what makes the bundled interpreter find the bundled stdlib.
export PYTHONHOME="$APPDIR/usr"
export PYTHONPATH="$APPDIR/usr/lib/$PYVER/site-packages${PYTHONPATH:+:$PYTHONPATH}"

# ctypes.CDLL("libmpv.so.2") is a dlopen from the interpreter, which does not
# see the rpath patched into our binaries -- so libmpv is found through here
# or not at all.
export LD_LIBRARY_PATH="$APPDIR/usr/lib:$APPDIR/usr/lib/$(uname -m)-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# Pillow's font lookup and the desktop's icon lookup both read this.
export XDG_DATA_DIRS="$APPDIR/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"

# -s keeps ~/.local/lib out of sys.path: a stray pip install of Pillow or
# python-mpv there would otherwise shadow the bundled one and be loaded
# against the wrong interpreter version.
exec "$APPDIR/usr/bin/python3" -s "$APPDIR/usr/bin/jellyfin-mpv-shim" "$@"
APPRUN_EOF
chmod +x "$work/AppRun"

# --- bundle the libraries ---------------------------------------------------
# linuxdeploy resolves the dependency closure and patches the rpaths. What it
# is really here for is its exclude list: libGL, libX11, libwayland and the
# rest have to come from the host, because a bundled copy is built against the
# host's driver and breaks the moment the two disagree.
find_lib() {
    # $1: soname. ldconfig knows the real path; ctypes.util.find_library and
    # `ls /usr/lib/*` between them know a guess and a wildcard.
    local path
    path=$(ldconfig -p | awk -v soname="$1" '$1 == soname { print $NF; exit }')
    if [[ -z "$path" || ! -e "$path" ]]
    then
        echo "build_appimage.sh: $1 not found on this machine." >&2
        return 1
    fi
    echo "$path"
}

# Libraries to deploy by name. linuxdeploy would leave every one of these to
# the host, and its exclude list is right about the *reason* -- a bundled copy
# of something that talks to a driver or a daemon has to match what is
# running. It is wrong about these three, and about libmpv itself, which is
# picked separately below because it is the payload -- nothing installs it on
# the machines an AppImage is for.
#
#   pipewire and JACK are linked outright by Ubuntu's libmpv, not dlopened, so
#   a host without them does not lose an audio output -- libmpv fails to load
#   entirely and the app falls back to an external mpv binary that an AppImage
#   user has even less reason to have. A bundled client library against a
#   different server at worst loses that one output, and mpv picks another.
#
#   fribidi is taken from the host by libass, which is fine for libass and
#   wrong for Pillow: its wheel compiles libraqm and HarfBuzz in but loads
#   FriBiDi by name at runtime, and without it text shaping silently drops to
#   Basic layout -- no bidi, and no kerning for anything, which every
#   measurement in mpvtk.metrics then inherits.
bundle_sonames=(
    libfribidi.so.0
    libpipewire-0.3.so.0
    libjack.so.0
)

# tools/build_mpv.sh puts one here. Falling back to the distribution's copy
# keeps this script usable on a machine that has a new enough one, but CI
# always takes the built one -- see that script for why 24.04's is not.
libmpv=$(find build/mpv/prefix/lib -name libmpv.so.2 -print -quit 2> /dev/null || true)
if [[ -z "$libmpv" ]]
then
    echo "==> no libmpv from tools/build_mpv.sh; using the system one"
    libmpv=$(find_lib libmpv.so.2) || exit 1
fi

library_args=(--library "$libmpv")
echo "==> bundling $libmpv"
for soname in "${bundle_sonames[@]}"
do
    path=$(find_lib "$soname") || exit 1
    echo "==> bundling $path"
    library_args+=(--library "$path")
done

fetch_tool() {
    # $1: repository, $2: tool name. Both publish a rolling "continuous"
    # release and nothing else, so there is no version to pin.
    local url="https://github.com/$1/releases/download/continuous/$2-$arch.AppImage"
    curl -sSfL "$url" -o "$tools/$2"
    chmod +x "$tools/$2"
}
fetch_tool linuxdeploy/linuxdeploy linuxdeploy
fetch_tool AppImage/appimagetool appimagetool

# Both tools are themselves AppImages, and mounting one needs FUSE -- which a
# container and most CI runners do not have.
export APPIMAGE_EXTRACT_AND_RUN=1
export NO_STRIP="${NO_STRIP:-}"

"$tools/linuxdeploy" \
    --appdir "$appdir" \
    --executable "$appdir/usr/bin/python3" \
    "${library_args[@]}" \
    --desktop-file "$appdir/usr/share/applications/$app_id.desktop" \
    --icon-file "$appdir/usr/share/icons/hicolor/256x256/apps/$app_id.png" \
    --custom-apprun "$work/AppRun"

# What the bundle still asks of the host. Every soname reached by anything in
# the AppDir either travels with it or is expected to be installed on the
# machine that runs it -- and the second list is the compatibility contract,
# so it is stated here rather than discovered by a user whose distribution
# left one of them out. A name that is on neither list is a build that will
# fail to start somewhere, which is exactly what shipped before pipewire and
# JACK were added above.
python3 - "$appdir" <<'PYTHON_EOF'
import os
import re
import subprocess
import sys

appdir = sys.argv[1]

#: Deliberately the host's. The graphics and input stack has to be the one the
#: driver was built for; fontconfig, freetype and harfbuzz are how the user's
#: own fonts and font settings reach libass; the rest is glibc and the C++
#: runtime. Everything here is present on any machine with a desktop on it.
FROM_HOST = {
    "ld-linux-x86-64.so.2", "ld-linux-aarch64.so.1", "libc.so.6", "libm.so.6",
    "libdl.so.2", "libpthread.so.0", "librt.so.1", "libresolv.so.2",
    "libutil.so.1", "libz.so.1", "libexpat.so.1", "libstdc++.so.6",
    "libgcc_s.so.1", "libGL.so.1", "libEGL.so.1", "libGLdispatch.so.0",
    "libGLX.so.0", "libOpenGL.so.0", "libX11.so.6", "libX11-xcb.so.1",
    "libXext.so.6", "libdrm.so.2", "libgbm.so.1", "libasound.so.2",
    "libfontconfig.so.1", "libfreetype.so.6", "libharfbuzz.so.0",
    "libcom_err.so.2", "libgmp.so.10", "libgpg-error.so.0",
    "libusb-1.0.so.0",
}
FROM_HOST_PREFIXES = ("libxcb", "libwayland-")

present, elves = set(), []
for root, _dirs, files in os.walk(appdir):
    for name in files:
        path = os.path.join(root, name)
        if os.path.islink(path):
            present.add(name)
            continue
        with open(path, "rb") as handle:
            if handle.read(4) != b"\x7fELF":
                continue
        present.add(name)
        elves.append(path)

needed = {}
for path in elves:
    dump = subprocess.run(
        ["objdump", "-p", path], capture_output=True, text=True
    ).stdout
    for match in re.finditer(r"NEEDED\s+(\S+)", dump):
        needed.setdefault(match.group(1), set()).add(os.path.basename(path))

unresolved = sorted(
    soname
    for soname in needed
    if soname not in present
    and soname not in FROM_HOST
    and not soname.startswith(FROM_HOST_PREFIXES)
)
print(f"scanned {len(elves)} ELF files, {len(needed)} distinct dependencies")
if unresolved:
    print("build_appimage.sh: bundled, but depends on the host for:", file=sys.stderr)
    for soname in unresolved:
        users = ", ".join(sorted(needed[soname])[:3])
        print(f"  {soname} <- {users}", file=sys.stderr)
    print(
        "Add it to bundle_sonames, or to FROM_HOST if every desktop has it.",
        file=sys.stderr,
    )
    sys.exit(1)
PYTHON_EOF

mkdir -p publish/AppImage
out="publish/AppImage/jellyfin-mpv-shim_${version}_${arch}.AppImage"
rm -f "$out"

# appimagetool from its own repository rather than the copy inside
# linuxdeploy: that one still packs the runtime that needs libfuse2 on the
# host, which Ubuntu has not shipped by default since 24.04.
ARCH="$arch" "$tools/appimagetool" --no-appstream "$appdir" "$out"
chmod +x "$out"

# Smoke test. The interesting line is logged before mpv is asked for a window,
# so this is meaningful on a headless machine too -- there the app gets as far
# as the backend and then exits because it cannot open one, which is why the
# run is behind a timeout and its exit status is not the thing being read.
smoke="$work/smoke"
mkdir -p "$smoke"
timeout 60 "$out" --config "$smoke" > "$work/smoke.log" 2>&1 || true
if ! grep -q "Using libmpv playback backend" "$work/smoke.log"
then
    echo "build_appimage.sh: the AppImage did not reach its own libmpv:" >&2
    tail -n 20 "$work/smoke.log" >&2
    exit 1
fi

echo "Wrote $out ($(du -h --apparent-size "$out" | cut -f1))"
