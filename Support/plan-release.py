#!/usr/bin/env python3
"""Plan a private release from the checked-out dispatch commit."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


HOST = "github.com"
REPOSITORY = "perrness/supermega3000"
MAX_COMPONENT = 2**64 - 1
CONVENTIONAL = re.compile(r"(feat|fix)(?:\([^)]*\))?!?: +(.+)")
TAG = re.compile(r"v(0|[1-9][0-9]{0,19})\.(0|[1-9][0-9]{0,19})\.(0|[1-9][0-9]{0,19})")


class ReleaseError(Exception):
    pass


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise ReleaseError("Git could not read the required release history.")
    return result.stdout


def api(path, *, allow_missing=False):
    result = subprocess.run(
        ["gh", "api", "--hostname", HOST, "--include", f"repos/{REPOSITORY}/{path}"],
        capture_output=True, text=True, check=False,
    )
    headers, separator, body = result.stdout.partition("\n\n")
    status = re.match(r"HTTP/\S+ (\d{3})(?:\s|$)", headers)
    if allow_missing and status and status[1] == "404" and result.returncode != 0:
        return None
    if result.returncode != 0 or not status or status[1] != "200" or not separator:
        raise ReleaseError("GitHub did not return the required release metadata.")
    try:
        decoded = json.loads(body)
        if decoded is None:
            raise ReleaseError("GitHub returned empty release metadata.")
        return decoded
    except json.JSONDecodeError as error:
        raise ReleaseError("GitHub returned malformed release metadata.") from error


def bump_tag(previous, bump):
    match = TAG.fullmatch(previous)
    if not match:
        raise ReleaseError("The latest release tag must be vMAJOR.MINOR.PATCH.")
    parts = [int(part) for part in match.groups()]
    if any(part > MAX_COMPONENT for part in parts):
        raise ReleaseError("A release version component is out of range.")
    index = ["major", "minor", "patch"].index(bump)
    parts[index] += 1
    if parts[index] > MAX_COMPONENT:
        raise ReleaseError("The selected release version component would overflow.")
    return "v" + ".".join(str(part) for part in parts[:index + 1] + [0] * (2 - index))


def plan(bump, sha):
    if os.environ.get("GITHUB_REF") != "refs/heads/main" or not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ReleaseError("Dispatch this workflow on main.")
    if git("rev-parse", "HEAD").strip() != sha:
        raise ReleaseError("The checkout does not match the dispatch commit.")
    latest = api("releases/latest", allow_missing=True)
    if latest is None:
        releases = api("releases?per_page=1")
        if releases != []:
            raise ReleaseError("No latest stable release was found, and release history is nonempty.")
        tag, history = "v0.1.0", sha
    else:
        if (not isinstance(latest, dict) or latest.get("draft") is not False
                or latest.get("prerelease") is not False or not isinstance(latest.get("tag_name"), str)):
            raise ReleaseError("The latest release metadata is invalid.")
        previous = latest["tag_name"]
        tag = bump_tag(previous, bump)
        base = git("rev-parse", "--verify", f"refs/tags/{previous}^{{commit}}").strip()
        result = subprocess.run(["git", "merge-base", "--is-ancestor", base, sha], check=False)
        if result.returncode != 0:
            raise ReleaseError("The previous release tag is outside the dispatch commit’s history.")
        if base == sha:
            raise ReleaseError("The dispatch commit was already released.")
        history = f"{base}..{sha}"

    if git("tag", "--list", tag).strip() or api(f"git/ref/tags/{tag}", allow_missing=True) is not None:
        raise ReleaseError(f"The release tag {tag} already exists.")
    subjects = git("log", "--no-merges", "--format=%s", history, "--").splitlines()
    return tag[1:], release_notes(subjects)


def release_notes(subjects):
    groups = {"feat": [], "fix": [], "other": []}
    for subject in subjects:
        match = CONVENTIONAL.fullmatch(subject)
        if match:
            groups[match[1]].append(match[2])
        elif subject:
            groups["other"].append(subject)
    if not any(groups.values()):
        groups["other"].append("Merge-only changes since the last release.")
    sections = []
    for key, heading in [("feat", "New features"), ("fix", "Fixes"), ("other", "Other changes")]:
        if groups[key]:
            sections.append("\n".join([heading, "", *[f"- {subject}" for subject in groups[key]]]))
    return "\n\n".join(sections) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bump", default="patch", choices=["patch", "minor", "major"])
    parser.add_argument("--sha", required=True)
    parser.add_argument("--notes", type=Path, required=True)
    args = parser.parse_args()
    try:
        version, notes = plan(args.bump, args.sha)
        args.notes.write_text(notes, encoding="utf-8")
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write(f"version={version}\n")
    except (ReleaseError, OSError, KeyError) as error:
        print(f"Release planning failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
