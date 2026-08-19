#!/usr/bin/env bash
# Build libmpv into build/mpv/prefix, for the AppImage to bundle.
#
# The AppImage exists to run on distributions older than the machine that
# built it, so it is built on the oldest one whose libraries the app still
# likes -- and that distribution's own libmpv is then too old for the app.
# Ubuntu 24.04 has 0.37: `background=color` is 0.38+ and set_browse_window
# raises on it, which leaves the library browser drawing over whatever mpv
# painted last. Building the pinned version against 24.04's ffmpeg and
# libplacebo gets both halves.
#
# The version comes from the Flatpak manifest rather than a constant here:
# the two Linux packages shipping different mpv releases is a difference
# nobody would think to look for when one of them misbehaves.
#
# Needs: meson, ninja, a C compiler, curl, and the -dev packages for ffmpeg,
# libass, libplacebo, X11, Wayland, EGL, Vulkan, ALSA, PulseAudio, PipeWire,
# JACK, VA-API, VDPAU, Lua 5.2, libarchive, lcms2, libjpeg, uchardet, zimg,
# SDL2 and libbluray/libdvdnav/libcdio.
set -euo pipefail
cd "$(dirname "$0")/.."

prefix="$PWD/build/mpv/prefix"
work="$PWD/build/mpv/src"
stamp="$prefix/.built"

tag=$(python3 - <<'PYTHON_EOF'
import json
import sys

manifest = "flatpak/com.github.iwalton3.jellyfin-mpv-shim.json"
with open(manifest) as handle:
    modules = json.load(handle)["modules"]

for module in modules:
    if isinstance(module, dict) and module.get("name") == "mpv":
        for source in module.get("sources", []):
            if source.get("tag"):
                print(source["tag"])
                sys.exit(0)

sys.exit(f"no mpv tag in {manifest}")
PYTHON_EOF
)
version="${tag#v}"

# nv-codec-headers is header-only and not packaged by Ubuntu. Without it mpv
# builds without cuda-hwaccel, which costs NVIDIA users hardware decoding --
# they are left on VDPAU, which the driver still has but is deprecated.
nvcodec_version=12.2.72.0

# The headers are architecture independent and so is the option, but a CUDA
# capable machine running this on anything but x86-64 is a Jetson -- so
# outside x86-64 the feature is left to auto-detection rather than demanded.
cuda_hwaccel=enabled
if [[ "$(uname -m)" != "x86_64" ]]
then
    cuda_hwaccel=auto
fi

if [[ -f "$stamp" && "$(cat "$stamp")" == "$tag" ]]
then
    echo "libmpv $tag is already built in $prefix"
    exit 0
fi

rm -rf "$prefix" "$work"
mkdir -p "$prefix" "$work"

echo "==> building libmpv $tag"
(
    cd "$work"
    curl -sSfL "https://github.com/FFmpeg/nv-codec-headers/releases/download/n$nvcodec_version/nv-codec-headers-$nvcodec_version.tar.gz" \
        | tar xz
    make -C "nv-codec-headers-$nvcodec_version" install "PREFIX=$prefix" > /dev/null

    curl -sSfL "https://github.com/mpv-player/mpv/archive/refs/tags/$tag.tar.gz" | tar xz
    cd "mpv-$version"

    # -Dcplayer=false: the app drives libmpv in process and never runs the
    # binary. Everything else mirrors the Flatpak's option list, except the
    # options whose dependencies Ubuntu 24.04 does not package (drm wants
    # libdisplay-info) -- being explicit rather than trusting auto-detection
    # is the point, since a missing -dev package otherwise turns into a
    # feature quietly missing from the build.
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig:${PKG_CONFIG_PATH:-}" meson setup build \
        --prefix="$prefix" \
        --buildtype=release \
        -Dlibmpv=true \
        -Dcplayer=false \
        -Dbuild-date=false \
        -Dmanpage-build=disabled \
        -Dlua=lua52 \
        -Dvaapi=enabled \
        -Dvdpau=enabled \
        "-Dcuda-hwaccel=$cuda_hwaccel" \
        -Dpulse=enabled \
        -Dpipewire=enabled \
        -Dalsa=enabled \
        -Djack=enabled \
        -Duchardet=enabled \
        -Dwayland=enabled \
        -Degl-wayland=enabled \
        -Ddmabuf-wayland=enabled \
        -Dvulkan=enabled \
        -Dlcms2=enabled \
        -Djpeg=enabled \
        -Dlibarchive=enabled \
        -Dcplugins=enabled \
        -Dsdl2-gamepad=enabled | tee meson-setup.log

    # Lua is not a nicety: the library browser, the playback HUD and the stock
    # OSC are all Lua scripts, and an mpv built -Dlua=disabled has no --osc
    # option at all and refuses to start when told to set one. meson only
    # *warns* about a feature it could not enable, so the build would
    # otherwise succeed and the failure would surface as the app coming up
    # with no interface.
    for feature in lua52 vulkan wayland x11
    do
        if ! grep -q "List of enabled features:.* $feature" meson-setup.log
        then
            echo "build_mpv.sh: mpv configured without $feature." >&2
            exit 1
        fi
    done

    ninja -C build
    ninja -C build install > /dev/null
)

libmpv=$(find "$prefix/lib" -name 'libmpv.so.2' -print -quit)
if [[ -z "$libmpv" ]]
then
    echo "build_mpv.sh: the build produced no libmpv.so.2." >&2
    exit 1
fi

echo "$tag" > "$stamp"
rm -rf "$work"
echo "Built $libmpv ($tag)"
