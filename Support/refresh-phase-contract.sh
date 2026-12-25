#!/bin/bash
# Copies the external phase contract from a checkout of perrness/skills. Runs that repository's own fixture check.
set -euo pipefail

skills=${1:?Expected a checkout of perrness/skills}
commit=${2:?Expected a full commit hash}
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Expected a full 40-character commit hash, not $commit" >&2
    exit 1
fi

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
app=Sources/AgentWorkspace/Resources/PhaseContract
tests=Tests/AgentWorkspaceTests/Fixtures/PhaseContract
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

git -C "$skills" archive --format=tar --output="$scratch/skills.tar" "$commit" orchestrate
tar -xf "$scratch/skills.tar" -C "$scratch"
source="$scratch/orchestrate"
python3 -B "$source/scripts/validate_external.py" fixtures

# Version 1 is fixed. A changed schema needs a new contract version, and code that supports it.
for schema in assignment result observation; do
    file="schemas/external-$schema-v1.schema.json"
    current="$tests/orchestrate/$file"
    if [[ ! -f "$current" ]]; then
        echo "$current is missing, so the new schema can't be compared with it. Run: git restore $app $tests" >&2
        exit 1
    fi
    if ! cmp -s "$source/$file" "$current"; then
        echo "$file differs from the version 1 schema already in use" >&2
        exit 1
    fi
done

bundled=(
    SKILL.md
    fixtures/external-v1/plan/completed.result.json
    fixtures/external-v1/re-review/completed.result.json
    fixtures/external-v1/repair/disputed.result.json
    references/external-phase-v1.md
    schemas/external-result-v1.schema.json
)
# Build both copies completely before replacing anything.
new="$scratch/new"
mkdir -p "$new/app" "$new/tests/orchestrate/fixtures"
for file in "${bundled[@]}"; do
    if [[ ! -f "$source/$file" ]]; then
        echo "$commit has no orchestrate/$file. Nothing was replaced" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$new/app/orchestrate/$file")"
    install -m 644 "$source/$file" "$new/app/orchestrate/$file"
done
cp -R "$source/schemas" "$new/tests/orchestrate/schemas"
cp -R "$source/fixtures/external-v1" "$new/tests/orchestrate/fixtures/external-v1"
(cd "$new/tests" && find orchestrate -type f | LC_ALL=C sort | tr '\n' '\0' | xargs -0 shasum -a 256 > SHA256SUMS)

# The same digest as SkillSnapshot.sha256.
digest=$(cd "$new/app/orchestrate" && printf '%s\n' "${bundled[@]}" | LC_ALL=C sort | tr '\n' '\0' | xargs -0 shasum -a 256 |
    shasum -a 256 | cut -d ' ' -f 1)

rm -rf "$app/orchestrate" "$tests/orchestrate"
cp -R "$new/app/orchestrate" "$app/orchestrate"
cp -R "$new/tests/orchestrate" "$tests/orchestrate"
cp "$new/tests/SHA256SUMS" "$tests/SHA256SUMS"
echo "Update the files listed in $tests/README.md:"
echo "revision $commit"
echo "sha256 $digest"
