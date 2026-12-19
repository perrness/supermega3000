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
rsync -a Sources/AgentWorkspace/Resources/ "$bin/GhosttyKit_GhosttyTerminal.bundle" \
    "$scratch"/artifacts/libghostty-spm/libghostty/GhosttyKit.xcframework/macos-*/Headers/Licenses "$contents/Resources/"
install -m 644 "$scratch/checkouts/DisplayLink/LICENSE" "$contents/Resources/Licenses/DisplayLink.txt"
install -m 644 "$scratch/checkouts/Yams/LICENSE" "$contents/Resources/Licenses/Yams.txt"
for parser in tree-sitter tree-sitter-java tree-sitter-kotlin tree-sitter-c-sharp; do
    install -m 644 "$scratch/checkouts/$parser/LICENSE" "$contents/Resources/Licenses/$parser.txt"
done
install -m 644 "$scratch/checkouts/tree-sitter/lib/src/unicode/LICENSE" "$contents/Resources/Licenses/tree-sitter-icu.txt"

/usr/bin/codesign --force --sign - "$contents/MacOS/AgentWorkspaceUpdateInstaller"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
/usr/bin/ditto -c -k --keepParent "$bundle" "$dist/supermega3000-$version-macOS.zip"

swiftc -O -package-name AgentWorkspace Support/sign-update.swift Sources/AgentWorkspaceUpdate/*.swift \
    -o "$root/sign-update"
