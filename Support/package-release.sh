#!/bin/bash
set -euo pipefail

version=${1:?Usage: make release VERSION=0.1.0}
python3 - "$version" <<'PY'
import re, sys
v = sys.argv[1]
if not re.fullmatch(r"(0|[1-9][0-9]{0,19})(\.(0|[1-9][0-9]{0,19})){2}", v) or any(int(n) >= 2**64 for n in v.split(".")):
    sys.exit("VERSION must be a numeric major.minor.patch triple")
PY

root=$PWD/.build/macos-release
dist=$root/dist
scratch=$PWD/.build/macos-release-swift
bundle="$root/supermega3000.app"
contents="$bundle/Contents"
rm -rf "$root"
mkdir -p "$contents/MacOS" "$contents/Resources" "$dist"

for arch in arm64 x86_64; do
    opts=(--disable-keychain --force-resolved-versions --scratch-path "$scratch" --triple "$arch-apple-macosx14.0" -c release)
    swift build "${opts[@]}" --product AgentWorkspace
    swift build "${opts[@]}" --product AgentWorkspaceUpdateInstaller
    bin=$(swift build "${opts[@]}" --show-bin-path)
    for name in AgentWorkspace AgentWorkspaceUpdateInstaller; do
        install -m 755 "$bin/$name" "$root/$name-$arch"
    done
done

for name in AgentWorkspace AgentWorkspaceUpdateInstaller; do
    /usr/bin/lipo -create "$root/$name-arm64" "$root/$name-x86_64" -output "$contents/MacOS/$name"
    /usr/bin/lipo "$contents/MacOS/$name" -verify_arch arm64 x86_64
done

cp Support/Info.plist "$contents/"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" -c "Set :CFBundleShortVersionString $version" \
    -c 'Add :AgentWorkspaceReleaseBuild bool true' "$contents/Info.plist"
rsync -a Sources/AgentWorkspace/Resources/ "$bin/GhosttyKit_GhosttyTerminal.bundle" "$contents/Resources/"
/bin/bash Support/copy-licenses.sh "$scratch" "$contents/Resources"

/usr/bin/codesign --force --sign - "$contents/MacOS/AgentWorkspaceUpdateInstaller"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
zip="$dist/supermega3000-$version-macOS.zip"
/usr/bin/ditto -c -k --keepParent "$bundle" "$zip"

(
    extracted=$(mktemp -d "${TMPDIR:-/tmp}/supermega3000-release.XXXXXX")
    # SwiftPM resources can include read-only directories.
    trap 'chmod -R -P u+rwX "$extracted" || true; rm -rf "$extracted"' EXIT
    /usr/bin/ditto -x -k "$zip" "$extracted"

    shopt -s dotglob nullglob
    set -- "$extracted"/*
    app="$extracted/supermega3000.app"
    if [[ $# -ne 1 || ${1-} != "$app" || ! -d "$app" || -L "$app" ]]; then
        echo "Release ZIP must contain only supermega3000.app at its top level" >&2
        exit 1
    fi

    for name in AgentWorkspace AgentWorkspaceUpdateInstaller; do
        executable="$app/Contents/MacOS/$name"
        if [[ ! -f "$executable" || ! -x "$executable" || -L "$executable" ]]; then
            echo "Release ZIP must contain a regular executable at Contents/MacOS/$name" >&2
            exit 1
        fi
        /usr/bin/lipo "$executable" -verify_arch arm64 x86_64
    done

    for code in "$app" "$app/Contents/MacOS/AgentWorkspaceUpdateInstaller"; do
        /usr/bin/codesign --verify --deep --strict "$code"
    done

    plist="$app/Contents/Info.plist"
    for key in CFBundleVersion CFBundleShortVersionString; do
        # Keep trailing newlines in the plist value so the comparison is exact.
        if ! value=$(/usr/bin/plutil -extract "$key" raw -expect string -n "$plist" && printf '.') ||
            [[ "$value" != "$version." ]]; then
            echo "Release ZIP must have $key set to $version" >&2
            exit 1
        fi
    done
    if [[ $(/usr/bin/plutil -extract AgentWorkspaceReleaseBuild raw -expect bool "$plist") != true ]]; then
        echo "Release ZIP must have AgentWorkspaceReleaseBuild set to true" >&2
        exit 1
    fi
)

swiftc -O -package-name AgentWorkspace Support/sign-update.swift Sources/AgentWorkspaceUpdate/*.swift \
    -o "$root/sign-update"
