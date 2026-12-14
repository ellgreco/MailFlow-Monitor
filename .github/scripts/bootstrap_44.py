#!/usr/bin/env python3
"""One-time import of reviewed 4.4 release packages."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(os.environ["RUNNER_TEMP"]) / "mailflow-history"
REPOSITORY = "ellgreco/MailFlow-Monitor"
HISTORY = [
    ("4.4.0", "5f2b75879195e52454152fc89a0704af7441bb3b", "fdd67e285f0495c1aee27e1ec4d0ed278ed185a520aaa60eeb12767537b308f3",
     "Separate end-to-end and Exchange mailbox service statuses; independent tenant pending-message, transport and quarantine workers; observed pending totals and new versus previously pending counts; configurable branding and time zone."),
    ("4.4.1", "0b413823009d177ea7c7627f8eb676f72dca6309", "a6e4baaf1025bc436b1d614ccfe5ae2215d5e753ee2c285e230eb98b19bfe856",
     "Monitoring history, Service checks and Tenant mail flow tabs; concurrent tenant queue windows; bounded pagination and scan deadlines; improved timeout diagnostics."),
    ("4.4.2", "61a778bb36c8e992f5d9c1b4ab05b336823d15e8", "831e402c71b321c3c7f268e958c0cee05d5dee9578dba5b7c061e9229f266931",
     "Help for all 21 service checks; recent-Inbox discovery followed by exact-subject fallback; verified candidate reads; bounded Graph requests and polling; detailed Graph diagnostics."),
    ("4.4.3", "89b4907064a99e779d8b8251c98ec901cf20e73d", "bfec887d26c1304b6872277bde49a526e4daa94506e283f2a76ff7bb38aa0d49",
     "More spacious dashboard and KPI cards; Help displays effective configuration thresholds and explains transport and quarantine measurements."),
    ("4.4.4", "49e88f979fcf458c92a7dec6f333c8f089174845", "90631839beb69272bf1f9b6f46596100e89767bd1d1b6fe7e336a05194fe0497",
     "Separate per-run transport and hourly quarantine/transport graphs; a Failed tests tab containing Date, Time and Test, newest first and 25 checks per page."),
]


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


publisher = module("release_publisher", ROOT / "scripts/publish-release.py")
builder = module("release_builder", ROOT / "scripts/build-release.py")


def git(*args):
    return subprocess.run(["git", "-C", str(ROOT), *args], check=True,
                          stdout=subprocess.PIPE).stdout


def snapshot(commit):
    git("merge-base", "--is-ancestor", commit, "HEAD")
    files = {}
    for record in git("ls-tree", "-r", "-z", "--full-tree", commit).split(b"\0"):
        if not record:
            continue
        metadata, raw_name = record.split(b"\t", 1)
        mode, kind, sha = metadata.decode("ascii").split()
        name = raw_name.decode("utf-8")
        path = PurePosixPath(name)
        if kind != "blob" or mode not in ("100644", "100755"):
            raise ValueError(f"Unsupported source object: {name}")
        if path.is_absolute() or any(p in ("", ".", "..", ".git") for p in path.parts):
            raise ValueError(f"Unsafe source path: {name}")
        files[name] = git("cat-file", "blob", sha)
    return files


def archive_path(version):
    return OUT / f"MailFlow-Monitor-v{version}.zip"


def verify_archive(version, expected):
    archive = archive_path(version)
    actual = hashlib.sha256(archive.read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError(f"Historical package hash mismatch for {version}: {actual}")
    return archive


def prepare():
    OUT.mkdir(parents=True, exist_ok=True)
    for version, commit, expected, description in HISTORY:
        files = snapshot(commit)
        if "config.ini" in files or files["VERSION"].decode().strip() != version:
            raise ValueError(f"Unexpected source configuration or version for {version}")
        if not files["LICENSE"].startswith(b"MIT License"):
            raise ValueError(f"Missing MIT license for {version}")
        files["config.ini"] = files["config.example.ini"]
        archive = archive_path(version)
        with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as bundle:
            for name, content in sorted(files.items()):
                info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
                info.create_system = 3
                mode = 0o600 if name == "config.ini" else 0o755 if name == "run-monitor.sh" else 0o644
                info.external_attr = (stat.S_IFREG | mode) << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                bundle.writestr(info, content, compresslevel=9)
        with zipfile.ZipFile(archive) as bundle:
            if bundle.testzip() is not None:
                raise ValueError(f"Invalid archive for {version}")
        verify_archive(version, expected)
        archive.with_suffix(".zip.sha256").write_text(f"{expected}  {archive.name}\n", encoding="utf-8")
        suites = 13 if version in ("4.4.0", "4.4.1") else 14
        notes = (
            f"## Changes\n\n{description}\n\n"
            "## Upgrade\n\nPreserve your deployed config.ini, scheduler and private log directory. "
            "Replace the application scripts and the complete lib directory together, then run the monitor. "
            "Update pinned inline script or style hashes if your web server uses them.\n\n"
            "## Package\n\nIncludes the MIT license, clean configuration template and starter INI, "
            "administrative helpers, diagnostics, deployment files, offline tests and synthetic examples.\n\n"
            f"## Validation\n\nAll {suites} offline suites passed on Linux with PowerShell 7.6.11 "
            "and Node.js 24.24.0. These tests use fixtures and do not contact a live Microsoft 365 tenant.\n"
        )
        (OUT / f"v{version}.md").write_text(notes, encoding="utf-8")
        print(f"Verified historical v{version}: {expected}", flush=True)

    current = ROOT / "dist/MailFlow-Monitor-v4.4.5.zip"
    expected_latest = "8b20deebd97ed81686064dbf8a281cabb11134d84cb5e80ab1c9cdb80edab571"
    if hashlib.sha256(current.read_bytes()).hexdigest() != expected_latest:
        raise ValueError("Current package differs from the reviewed v4.4.5 archive.")
    print(f"Verified current v4.4.5: {expected_latest}", flush=True)


def check_context():
    if os.environ.get("GITHUB_REPOSITORY") != REPOSITORY or os.environ.get("GITHUB_REF") != "refs/heads/main":
        raise ValueError("Historical publication is restricted to this repository's main branch.")


def resume_latest():
    check_context()
    endpoint = f"repos/{REPOSITORY}"
    commit = os.environ["GITHUB_SHA"]
    release_id = 482158475
    release = publisher.api(f"{endpoint}/releases/{release_id}")
    if release["id"] != release_id:
        raise ValueError("The reviewed release identity changed.")
    if not release["draft"]:
        if release["tag_name"] != "v4.4.5":
            raise ValueError("The reviewed release was published under another tag.")
        publisher.publish(ROOT / "dist", release_id=release_id)
        return

    old_commit = "ffa102069ca5ddaac7462a3ec65f1455f1abe9af"
    original_state = (release["target_commitish"] == old_commit
                      and release["tag_name"] == "untagged-453391ed172413c54e32"
                      and not release["assets"])
    resumed_state = (release["target_commitish"] == commit
                     and release["tag_name"] == "v4.4.5")
    if not original_state and not resumed_state:
        raise ValueError("The reviewed draft changed; manual review is required.")

    # Remove only the duplicate empty draft created by the interrupted import.
    duplicate_id = 482184640
    duplicate = publisher.api(f"{endpoint}/releases/{duplicate_id}", missing_ok=True)
    if duplicate is not None:
        if (duplicate["id"] != duplicate_id or not duplicate["draft"]
                or duplicate["target_commitish"] != old_commit
                or duplicate["tag_name"] != "v4.4.5" or duplicate["assets"]):
            raise ValueError("The duplicate draft changed; refusing to delete it.")
        publisher.api(f"{endpoint}/releases/{duplicate_id}", method="DELETE")
        if publisher.api(f"{endpoint}/releases/{duplicate_id}", missing_ok=True) is not None:
            raise ValueError("The duplicate draft was not removed.")

    if original_state:
        tag = publisher.api(f"{endpoint}/git/ref/tags/v4.4.5", missing_ok=True)
        if tag is not None and publisher.api(f"{endpoint}/commits/v4.4.5")["sha"] != commit:
            raise ValueError("An existing tag points to another commit.")
        with tempfile.TemporaryDirectory(prefix="mailflow-draft-") as folder:
            source = Path(folder) / "source"
            source.mkdir()
            for name, content in snapshot(old_commit).items():
                path = source / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(content)
            old_archive, _ = builder.build(source, Path(folder) / "dist")
            current = ROOT / "dist/MailFlow-Monitor-v4.4.5.zip"
            if old_archive.read_bytes() != current.read_bytes():
                raise ValueError("Draft migration would change the tested runtime archive.")

        publisher.ensure_tag(endpoint, "v4.4.5", commit)
        notes = (
            "## Changes\n\n"
            "- Contextual help bubbles on statuses, tests, measurements and charts.\n"
            "- Hover, keyboard-focus and touch support, with configured threshold explanations.\n"
            "- Public README, operations guide and MIT license.\n"
            "- Linux and Windows CI, deterministic packages and tested release automation.\n\n"
            "## Validation\n\nAll 14 monitoring regression suites passed on Linux and Windows. "
            "Release tooling regression checks also passed. Tests use offline fixtures.\n\n"
            "## Upgrade\n\nPreserve your deployed config.ini and private log directory. "
            "Replace the scripts and complete lib directory together, then run the monitor.\n"
        )
        updated = publisher.api(f"{endpoint}/releases/{release_id}", method="PATCH", payload={
            "tag_name": "v4.4.5", "target_commitish": commit,
            "name": "MailFlow Monitor 4.4.5", "body": notes,
        })
        if (updated["id"] != release_id or not updated["draft"] or updated["assets"]
                or updated["tag_name"] != "v4.4.5" or updated["target_commitish"] != commit):
            raise ValueError("Draft migration did not return the expected state.")
        print("Restored the reviewed draft with an identical runtime package.", flush=True)
    publisher.publish(ROOT / "dist", release_id=release_id)


def publish_history():
    check_context()
    for version, _, expected, _ in HISTORY:
        verify_archive(version, expected)
    for version, commit, _, _ in HISTORY:
        endpoint = f"repos/{REPOSITORY}"
        tag = publisher.api(f"{endpoint}/git/ref/tags/v{version}", missing_ok=True)
        if tag is not None and publisher.api(f"{endpoint}/commits/v{version}")["sha"] != commit:
            raise ValueError(f"Historical tag v{version} points to another commit.")
        publisher.publish(OUT, version=version, commit=commit,
                          notes=OUT / f"v{version}.md", make_latest=False)


if __name__ == "__main__":
    operations = {"prepare": prepare, "resume-latest": resume_latest, "publish": publish_history}
    try:
        if len(sys.argv) != 2 or sys.argv[1] not in operations:
            raise ValueError("Expected prepare, resume-latest or publish.")
        operations[sys.argv[1]]()
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Historical release import failed: {error}", file=sys.stderr)
        sys.exit(1)

