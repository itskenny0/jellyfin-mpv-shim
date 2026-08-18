#!/bin/bash
mkdir -p publish publish/Installer publish/InstallerLegacy publish/Debug publish/Flatpak publish/Portable
version=$(cat jellyfin_mpv_shim/constants.py | grep '^CLIENT_VERSION' | cut -d '"' -f 2)

# Resolved on first use, like gen_pkg.sh's copy: "python3" is not on PATH
# under a stock Windows Python install, "python" and "py" are.
PYTHON=""
function find_python {
    if [[ "$PYTHON" != "" ]]
    then
        return 0
    fi
    for candidate in python3 python py
    do
        if command -v "$candidate" > /dev/null 2>&1
        then
            PYTHON="$candidate"
            return 0
        fi
    done
    echo "Error: no Python interpreter found on PATH." >&2
    return 1
}

function zip_dir {
    # $1: directory to archive (its basename becomes the top-level folder in
    #     the zip, so the user unpacks a folder rather than 487 loose files)
    # $2: zip file to write
    #
    # Python rather than `zip`, because the ARM64 runner has no MSYS2
    # userland and so no zip -- the same reason gen_pkg.sh reaches for
    # `python -m zipfile`. Not `python -m zipfile -c` itself, though: that
    # stores uncompressed, which takes the Windows download from 73MB to
    # 180MB. Entries are walked in sorted order so two builds of the same
    # tree produce the same archive.
    find_python || return 1
    "$PYTHON" - "$1" "$2" <<'PYTHON_EOF'
import os
import sys
import zipfile

source, target = sys.argv[1], sys.argv[2]
base = os.path.dirname(os.path.abspath(source))
with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for root, dirs, files in os.walk(source):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(root, name)
            archive.write(path, os.path.relpath(path, base))
PYTHON_EOF
}

function make_portable {
    # $1: build variant -- picks the file name and the one paragraph that
    #     differs between the four Windows builds, which is the CPU the
    #     payload needs.
    #
    # The payload is dist/run, byte for byte what "Jellyfin MPV Shim.iss"
    # packages, so a portable copy and an installed one are the same program.
    # What the zip adds is a launcher: run.exe on its own writes to %APPDATA%
    # like any installed app, and --config (conffile.confdir, which the cache
    # directory follows) is what makes the folder self-contained instead.
    local variant="$1"
    local requires

    case "$variant" in
        win64)
            requires="64-bit Windows on an x86-64-v3 CPU (AVX2: Intel Haswell/2013,
  AMD Excavator/2015 or newer). On an older CPU use the LEGACY64 build,
  which is the same program against a baseline x86_64 libmpv."
            ;;
        legacy64)
            requires="64-bit Windows on any x86-64 CPU. This is the baseline build for
  machines the standard one refuses; if yours is from 2015 or later,
  prefer that."
            ;;
        legacy32)
            requires="32-bit or 64-bit Windows on any x86 CPU."
            ;;
        arm64)
            requires="Windows on ARM (ARM64) -- a Snapdragon/Surface Pro X class machine.
  Not for x64 PCs: those emulate this well enough to launch it and then
  run everything slower than the native build would."
            ;;
        *)
            echo "artifacts.sh portable: unknown variant '$variant'" >&2
            echo "Expected one of: win64 legacy64 legacy32 arm64" >&2
            return 1
            ;;
    esac

    local stage="publish/portable-stage/jellyfin-mpv-shim-${version}"
    rm -rf publish/portable-stage
    mkdir -p "$stage" || return 1
    cp -r dist/run/. "$stage/" || return 1
    cp LICENSE.md "$stage/" || return 1

    # CRLF on both files. The .cmd because a batch file with LF line endings
    # is executed by cmd.exe but the trailing CR joins the next token, and
    # the README because Notepad is what opens it.
    sed 's/$/\r/' > "$stage/jellyfin-mpv-shim-portable.cmd" <<'LAUNCHER_EOF'
@echo off
rem Jellyfin MPV Shim - portable launcher.
rem
rem Starts the app with its configuration, credentials and artwork cache in a
rem "config" folder next to this file, instead of in %APPDATA%. Delete that
rem folder to reset; copy this whole directory to move an installation.
rem
rem To use the normal per-user location under %APPDATA% instead, run run.exe
rem directly.
start "" "%~dp0run.exe" --config "%~dp0config"
LAUNCHER_EOF

    local built_by=""
    if [[ "${GITHUB_RUN_ID:-}" != "" ]]
    then
        built_by="
  Built by ${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}
  from commit ${GITHUB_SHA}."
    fi

    local title="Jellyfin MPV Shim ${version} - portable build (${variant})"
    local rule
    rule=$(printf '%*s' "${#title}" '' | tr ' ' '=')

    sed 's/$/\r/' > "$stage/PORTABLE-README.txt" <<EOF
${title}
${rule}

WHAT THIS IS
  The payload the Windows installer ships, with nothing installed. No
  registry writes, no shortcuts, no uninstaller: unzip the folder anywhere
  and run it, delete the folder to remove it.

HOW TO RUN IT
  jellyfin-mpv-shim-portable.cmd
      Portable mode. Settings, server credentials, mpv.conf, input.conf,
      themes and the artwork cache all live in a "config" folder created
      next to run.exe, so the directory can be carried to another machine
      with its state.

  run.exe
      Normal mode, identical to an installed copy: configuration goes to
      %APPDATA%\jellyfin-mpv-shim and the artwork cache to
      %LOCALAPPDATA%\jellyfin-mpv-shim.

  The app lives in the system tray once started; quit it from there.
  Run "run.exe --help" from a command prompt for the other options.

REQUIREMENTS
  ${requires}

UPDATING
  Unzip the new version into a fresh folder and move your "config" folder
  across (portable mode). In normal mode there is nothing to move: the
  settings are in %APPDATA% and this folder holds no state at all.

LICENCE
  GPL-3.0-or-later -- see LICENSE.md. Source, and the official releases:
  https://github.com/jellyfin/jellyfin-mpv-shim${built_by}
EOF

    zip_dir "$stage" "publish/Portable/jellyfin-mpv-shim_${version}_portable_${variant}.zip" || return 1
    rm -rf publish/portable-stage
    echo "Wrote publish/Portable/jellyfin-mpv-shim_${version}_portable_${variant}.zip"
}

if [[ "$1" == "standard" ]]
then
    cp dist/jellyfin-mpv-shim_version_installer.exe publish/Installer/jellyfin-mpv-shim_${version}_installer.exe || exit 1
    #mv dist/run publish/Debug/ || exit 1
elif [[ "$1" == "legacy" ]]
then
    cp dist/jellyfin-mpv-shim_version_installer.exe publish/InstallerLegacy/jellyfin-mpv-shim_${version}_LEGACY32_installer.exe || exit 1
elif [[ "$1" == "legacy64" ]]
then
    cp dist/jellyfin-mpv-shim_version_installer.exe publish/Installer/jellyfin-mpv-shim_${version}_LEGACY64_installer.exe || exit 1
elif [[ "$1" == "arm64" ]]
then
    cp dist/jellyfin-mpv-shim_version_installer.exe publish/Installer/jellyfin-mpv-shim_${version}_ARM64_installer.exe || exit 1
elif [[ "$1" == "portable" ]]
then
    # $2 is the build variant: win64 | legacy64 | legacy32 | arm64
    make_portable "$2" || exit 1
elif [[ "$1" == "flatpak" ]]
then
    # $2 is the architecture label (amd64/arm64). The bundle is exported from
    # the ostree repo flatpak-builder wrote, not copied out of dist/.
    flatpak build-bundle repo \
        "publish/Flatpak/jellyfin-mpv-shim_v${version}_${2}.flatpak" \
        com.github.iwalton3.jellyfin-mpv-shim || exit 1
fi
