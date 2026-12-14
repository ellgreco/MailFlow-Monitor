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
from urllib.parse import quote


ROOT = Path(__file__).resolve().parents[1]
VERSION_PATTERN = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")


def gh(*arguments: str) -> str:
    result = subprocess.run(["gh", *arguments], capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "GitHub CLI command failed.")
    return result.stdout


def api(endpoint: str, *, missing_ok: bool = False, method="GET", payload=None,
        input_file=None, headers=()):
    if payload is not None and input_file is not None:
        raise ValueError("Choose a JSON body or a binary input file, not both.")
    arguments = ["gh", "api", endpoint, "--method", method,
                 "-H", "Accept: application/vnd.github+json"]
    request_body = None
    if payload is not None:
        arguments += ["--input", "-", "-H", "Content-Type: application/json"]
        request_body = json.dumps(payload)
    elif input_file is not None:
        arguments += ["--input", str(input_file)]
    for header in headers:
        arguments += ["-H", header]
    try:
        result = subprocess.run(arguments, input=request_body, capture_output=True,
                                text=True, check=False, timeout=120)
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("GitHub request timed out; retry publication from the same commit.") from error
    if result.returncode:
        if method == "GET" and missing_ok and "(HTTP 404)" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip() or f"GitHub API request failed: {endpoint}")
    return json.loads(result.stdout) if result.stdout.strip() else None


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


def ensure_tag(endpoint: str, tag: str, commit: str):
    existing = api(f"{endpoint}/git/ref/tags/{tag}", missing_ok=True)
    if existing is not None:
        # The commits endpoint resolves annotated tags as well as lightweight tags.
        if api(f"{endpoint}/commits/{tag}")["sha"] != commit:
            raise ValueError(f"Tag {tag} points to another commit; refusing to move it.")
        return existing
    created = api(f"{endpoint}/git/refs", method="POST",
                  payload={"ref": f"refs/tags/{tag}", "sha": commit})
    if (created.get("ref") != f"refs/tags/{tag}" or
            created.get("object", {}).get("type") != "commit" or
            created["object"].get("sha") != commit):
        raise ValueError("GitHub did not create the expected Git tag.")
    return created


def validate_release(release, tag, *, release_id=None, commit=None, draft=None):
    if (not isinstance(release, dict) or type(release.get("id")) is not int or
            release["id"] <= 0 or release.get("tag_name") != tag):
        raise ValueError("Release identity does not match the requested version.")
    if release_id is not None and release["id"] != release_id:
        raise ValueError("GitHub returned a different release ID.")
    if commit is not None and release.get("target_commitish") != commit:
        raise ValueError(f"Draft {tag} belongs to another commit; review it before retrying.")
    if draft is not None and release.get("draft") is not draft:
        raise ValueError("Release publication state changed; refusing to alter it.")
    return release["id"]


def verify_asset(endpoint, asset, path):
    content = path.read_bytes()
    expected = "sha256:" + hashlib.sha256(content).hexdigest()
    if (asset.get("name") != path.name or asset.get("size") != len(content) or
            asset.get("state") != "uploaded" or type(asset.get("id")) is not int):
        raise ValueError(f"Draft asset {path.name} has unexpected metadata.")
    if asset.get("digest"):
        if asset["digest"] != expected:
            raise ValueError(f"Existing draft asset {path.name} differs; refusing to overwrite it.")
    else:
        response = subprocess.run(
            ["gh", "api", f"{endpoint}/releases/assets/{asset['id']}",
             "-H", "Accept: application/octet-stream"], capture_output=True, check=False, timeout=120)
        if response.returncode or hashlib.sha256(response.stdout).digest() != hashlib.sha256(content).digest():
            raise ValueError(f"Existing draft asset {path.name} differs; refusing to overwrite it.")


def upload_asset(endpoint, release, path):
    base = release.get("upload_url", "").split("{", 1)[0]
    expected_url = f"https://uploads.github.com/{endpoint}/releases/{release['id']}/assets"
    if base != expected_url:
        raise ValueError("GitHub returned an unexpected asset upload URL.")
    content_type = "application/zip" if path.suffix == ".zip" else "text/plain"
    asset = api(f"{base}?name={quote(path.name, safe='')}", method="POST", input_file=path,
                headers=(f"Content-Type: {content_type}", f"Content-Length: {path.stat().st_size}"))
    verify_asset(endpoint, asset, path)
    return asset


def publish(artifact_dir: Path, *, version=None, commit=None, notes=None, make_latest=None,
            release_id=None) -> None:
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
    if release_id is not None and (type(release_id) is not int or release_id <= 0):
        raise ValueError("release_id must be a positive integer.")

    tag = f"v{version}"
    endpoint = f"repos/{repository}"
    release = (api(f"{endpoint}/releases/{release_id}") if release_id is not None
               else find_release(endpoint, tag))
    if release is not None:
        validate_release(release, tag, release_id=release_id)
        if release.get("draft") is False:
            print(f"{tag} is already published; leaving the release and its assets unchanged.")
            return
        validate_release(release, tag, commit=commit, draft=True)

    archive = artifact_dir / f"MailFlow-Monitor-{tag}.zip"
    checksum = archive.with_suffix(archive.suffix + ".sha256")
    expected_checksum = f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}"
    if checksum.read_text(encoding="utf-8").strip() != expected_checksum:
        raise ValueError("The release archive does not match its checksum file.")

    # A real Git ref keeps draft identity stable. Never update or move an existing tag.
    ensure_tag(endpoint, tag, commit)
    if release is None:
        payload = {"tag_name": tag, "target_commitish": commit,
                   "name": f"MailFlow Monitor {version}", "draft": True,
                   "prerelease": False, "generate_release_notes": notes is None}
        if notes is not None:
            payload["body"] = Path(notes).read_text(encoding="utf-8")
        # The creation response is authoritative; do not immediately rediscover by tag.
        release = api(f"{endpoint}/releases", method="POST", payload=payload)
    release_id = validate_release(release, tag, release_id=release_id, commit=commit, draft=True)
    print(f"Using draft release {release_id} for {tag}.")

    assets = {asset["name"]: asset for asset in release["assets"]}
    allowed_names = {archive.name, checksum.name}
    if len(assets) != len(release["assets"]) or not set(assets).issubset(allowed_names):
        raise ValueError("Draft contains unexpected or duplicate assets; review it before publishing.")
    for path in (archive, checksum):
        if path.name in assets:
            verify_asset(endpoint, assets[path.name], path)
            print(f"Verified existing draft asset: {path.name}")
        else:
            upload_asset(endpoint, release, path)

    # Refresh only by the known ID before the final mutation.
    current = api(f"{endpoint}/releases/{release_id}")
    validate_release(current, tag, release_id=release_id, commit=commit, draft=True)
    current_assets = {asset["name"]: asset for asset in current["assets"]}
    if len(current_assets) != len(current["assets"]) or set(current_assets) != allowed_names:
        raise ValueError("Draft assets changed before publication.")
    for path in (archive, checksum):
        verify_asset(endpoint, current_assets[path.name], path)
    ensure_tag(endpoint, tag, commit)

    latest = api(f"{endpoint}/releases/latest", missing_ok=True)
    latest_version = version_tuple(latest["tag_name"]) if latest else None
    if make_latest is None:
        make_latest = latest_version is None or version_tuple(tag) >= latest_version
    published = api(f"{endpoint}/releases/{release_id}", method="PATCH",
                    payload={"tag_name": tag, "target_commitish": commit, "draft": False,
                             "prerelease": False, "make_latest": "true" if make_latest else "false"})
    validate_release(published, tag, release_id=release_id, commit=commit, draft=False)
    print(f"Published https://github.com/{repository}/releases/tag/{tag}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifact-dir", type=Path, default=Path("dist"))
    parser.add_argument("--release-id", type=int, help="Resume this reviewed draft by its exact numeric ID.")
    args = parser.parse_args()
    try:
        publish(args.artifact_dir.resolve(), release_id=args.release_id)
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"Release publication failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

