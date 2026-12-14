#!/usr/bin/env python3
"""Publish the tested main-branch VERSION; leave published releases unchanged."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
VERSION_PATTERN = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")


def gh(*arguments: str) -> str:
    result = subprocess.run(["gh", *arguments], capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "GitHub CLI command failed.")
    return result.stdout


def api(endpoint: str, *, missing_ok: bool = False):
    result = subprocess.run(["gh", "api", endpoint], capture_output=True, text=True, check=False)
    if result.returncode:
        if missing_ok and "(HTTP 404)" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip() or f"GitHub API request failed: {endpoint}")
    return json.loads(result.stdout)


def find_release(endpoint: str, tag: str):
    # The tag endpoint only returns published releases.
    release = api(f"{endpoint}/releases/tags/{tag}", missing_ok=True)
    if release is not None:
        return release
    page = 1
    while True:
        batch = api(f"{endpoint}/releases?per_page=100&page={page}")
        if not isinstance(batch, list):
            raise RuntimeError("GitHub returned an invalid release list.")
        for release in batch:
            if release.get("tag_name") == tag:
                return release
        if len(batch) < 100:
            return None
        page += 1


def version_tuple(tag: str):
    value = tag.removeprefix("v")
    return tuple(map(int, value.split("."))) if VERSION_PATTERN.fullmatch(value) else None


def publish(artifact_dir: Path, *, version=None, commit=None, notes=None, make_latest=None) -> None:
    version = version if version is not None else (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    repository = os.environ.get("GITHUB_REPOSITORY", "")
    commit = commit if commit is not None else os.environ.get("GITHUB_SHA", "")
    if not VERSION_PATTERN.fullmatch(version):
        raise ValueError("VERSION must contain a numeric major.minor.patch version.")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("GITHUB_REPOSITORY is missing or invalid.")
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("GITHUB_SHA must identify the tested commit.")
    if os.environ.get("GITHUB_REF") != "refs/heads/main":
        raise ValueError("Releases may only be published from main.")

    tag = f"v{version}"
    endpoint = f"repos/{repository}"
    release = find_release(endpoint, tag)
    if release and not release["draft"]:
        print(f"{tag} is already published; leaving the release and its assets unchanged.")
        return
    if release and release["target_commitish"] != commit:
        raise ValueError(f"Draft {tag} belongs to another commit; review it before retrying.")

    existing_tag = api(f"{endpoint}/git/ref/tags/{tag}", missing_ok=True)
    if existing_tag:
        # The commits endpoint also resolves an annotated tag to its actual commit.
        tagged_commit = api(f"{endpoint}/commits/{tag}")["sha"]
        if tagged_commit != commit:
            raise ValueError(f"Tag {tag} points to another commit; refusing to move it.")

    archive = artifact_dir / f"MailFlow-Monitor-{tag}.zip"
    checksum = archive.with_suffix(archive.suffix + ".sha256")
    expected_checksum = f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}"
    if checksum.read_text(encoding="utf-8").strip() != expected_checksum:
        raise ValueError("The release archive does not match its checksum file.")

    if not release:
        gh("release", "create", tag, "--repo", repository, "--target", commit,
           "--title", f"MailFlow Monitor {version}", "--draft",
           *(["--notes-file", str(notes)] if notes is not None else ["--generate-notes"]))
        release = find_release(endpoint, tag)
    if release is None or not release["draft"] or release["target_commitish"] != commit:
        raise ValueError("Release state changed; refusing to alter its assets.")

    assets = {asset["name"]: asset for asset in release["assets"]}
    for path in (archive, checksum):
        if path.name in assets:
            # Resume interrupted draft uploads only when the existing asset is identical.
            asset = assets[path.name]
            response = subprocess.run(
                ["gh", "api", f"{endpoint}/releases/assets/{asset['id']}",
                 "-H", "Accept: application/octet-stream"], capture_output=True, check=False)
            if response.returncode or hashlib.sha256(response.stdout).digest() != hashlib.sha256(path.read_bytes()).digest():
                raise ValueError(f"Existing draft asset {path.name} differs; refusing to overwrite it.")
            print(f"Verified existing draft asset: {path.name}")
        else:
            gh("release", "upload", tag, str(path), "--repo", repository)

    latest = api(f"{endpoint}/releases/latest", missing_ok=True)
    latest_version = version_tuple(latest["tag_name"]) if latest else None
    if make_latest is None:
        make_latest = latest_version is None or version_tuple(tag) >= latest_version
    gh("release", "edit", tag, "--repo", repository, "--draft=false",
       f"--latest={'true' if make_latest else 'false'}")
    print(f"Published https://github.com/{repository}/releases/tag/{tag}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifact-dir", type=Path, default=Path("dist"))
    args = parser.parse_args()
    try:
        publish(args.artifact_dir.resolve())
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        print(f"Release publication failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
