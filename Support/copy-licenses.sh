#!/bin/bash
set -euo pipefail

scratch=${1:?Expected SwiftPM scratch directory}
resources=${2:?Expected app Resources directory}
licenses="$resources/Licenses"

rsync -a --delete "$scratch"/artifacts/libghostty-spm/libghostty/GhosttyKit.xcframework/macos-*/Headers/Licenses "$resources/"
install -m 644 LICENSE "$licenses/supermega3000.txt"
install -m 644 THIRD_PARTY_NOTICES.md "$licenses/THIRD_PARTY_NOTICES.md"
install -m 644 Support/licenses/libyaml.txt "$licenses/libyaml.txt"
install -m 644 "$scratch/checkouts/libghostty-spm/LICENSE" "$licenses/libghostty-spm.txt"
for dependency in DisplayLink Yams tree-sitter tree-sitter-java tree-sitter-kotlin tree-sitter-c-sharp; do
    install -m 644 "$scratch/checkouts/$dependency/LICENSE" "$licenses/$dependency.txt"
done
install -m 644 "$scratch/checkouts/tree-sitter/lib/src/unicode/LICENSE" "$licenses/tree-sitter-icu.txt"
