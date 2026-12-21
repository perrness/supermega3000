#!/bin/bash
set -euo pipefail

bin=${1:?Expected SwiftPM build products directory}
contents=${2:?Expected app Contents directory}
source=Sources/AgentWorkspace/Resources
ghostty="$bin/GhosttyKit_GhosttyTerminal.bundle"

if [[ ! -d "$source" || ! -d "$ghostty" ]]; then
    echo "Expected resource directories at $source and $ghostty" >&2
    exit 1
fi

contents=$(cd -- "$contents" && pwd -P)
resources="$contents/Resources"
if [[ "$contents" != *.app/Contents || -L "$resources" ]]; then
    echo "Expected a Resources directory inside a macOS app bundle: $resources" >&2
    exit 1
fi

rsync -a --delete "$source/" "$ghostty" "$resources/"
