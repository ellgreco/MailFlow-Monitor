#!/usr/bin/env python3
"""Build a reproducible release from source; never copy a configured config.ini."""

import argparse
import configparser
import hashlib
from pathlib import Path
import re
import stat
import sys
import zipfile


ROOT = Path(__file__).resolve().parents[1]
VERSION_PATTERN = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")
ROOT_FILES = (
    "VERSION", "LICENSE", "README.md", "config.example.ini", "run-monitor.sh",
    "Test-MailServices.ps1", "Reset-ExoMonitorPermissions.ps1", "Set-MonitorMailbox.ps1",
    "Test-ExoMonitorPermissions-PS51-v1.2.ps1", "Test-MessageTraceApi.ps1", "Test-SmtpDiagnostics.ps1",
    "example-status.html", "example-status.json", "example-stats.json",
    "scripts/Test-Release.ps1", "scripts/build-release.py",
)
DIRECTORIES = {
    "lib": {".ps1", ".cs", ".js", ".css", ".html"},
    "deploy": {".conf", ".crontab"},
    "docs": {".md"},
    "tests": {".ps1", ".cjs"},
    "screenshots": {".png"},
}
REQUIRED_SOURCE_FILES = (
    "docs/OPERATIONS.md",
    "lib/DnsMonitoring.ps1", "lib/DnsResolver.cs",
    "tests/Test-DnsMonitoring.ps1", "tests/Test-DnsStatus.ps1",
)


def read_version(root: Path) -> str:
    version = (root / "VERSION").read_text(encoding="utf-8").strip()
    if not VERSION_PATTERN.fullmatch(version):
        raise ValueError("VERSION must contain a numeric major.minor.patch version.")
    return version


def validate_source(root: Path, version: str) -> None:
    markers = {
        "lib/Invoke-MailServices.ps1": r"\bVersion\s*=\s*'([^']+)'",
        "lib/MonitorWatchdog.ps1": r"\bVersion\s*=\s*'([^']+)'",
        "lib/Statistics.ps1": r"\$report\.Version\s+-gt\s+\[version\]'([^']+)'",
        "config.example.ini": r"\A; MailFlow Monitor ([0-9.]+)\b",
        "example-status.html": r"<span>Version ([0-9.]+)</span>",
    }
    for name, pattern in markers.items():
        match = re.search(pattern, (root / name).read_text(encoding="utf-8"))
        if not match or match[1] != version:
            raise ValueError(f"Update the release version in {name} to match VERSION ({version}).")

    template = configparser.ConfigParser(interpolation=None)
    template.read_string((root / "config.example.ini").read_text(encoding="utf-8"))
    for section in template.sections():
        for key, value in template[section].items():
            if re.search(r"password|secret|token|thumbprint|^(tenantid|clientid|objectid|spobjectid|username)$", key):
                if value.strip() not in {"", "REPLACE_ME"}:
                    raise ValueError(f"config.example.ini [{section}] {key} must be empty or REPLACE_ME.")
    for section, key in (("SMTP", "Server"), ("SMTP", "FromAddress"), ("Mailbox", "Address")):
        host = template[section][key].rsplit("@", 1)[-1].lower()
        if host != "example.com" and not host.endswith(".example.com"):
            raise ValueError(f"config.example.ini [{section}] {key} must use the example.com domain.")
    for domain in template.get("DNS", "Domains", fallback="").split(","):
        name = domain.strip().lower().removesuffix(".")
        examples = ("example.com", "example.org", "example.net")
        if name and not any(name == example or name.endswith("." + example) for example in examples):
            raise ValueError("config.example.ini [DNS] Domains must use example.com, example.org or example.net domains.")


def source_files(root: Path) -> dict[str, bytes]:
    paths = [root / name for name in ROOT_FILES]
    for directory, suffixes in DIRECTORIES.items():
        folder = root / directory
        if not folder.is_dir() or folder.is_symlink():
            raise ValueError(f"Missing or symlinked source directory: {directory}")
        for path in folder.rglob("*"):
            if path.is_symlink():
                raise ValueError(f"Refusing a symlink in the release: {path.relative_to(root)}")
            if path.is_file() and path.suffix in suffixes:
                paths.append(path)
    files = {}
    for path in paths:
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"Missing or symlinked source file: {path.relative_to(root)}")
        files[path.relative_to(root).as_posix()] = path.read_bytes()
    for name in REQUIRED_SOURCE_FILES:
        if name not in files:
            raise ValueError(f"{name} is required in every release.")
    # Never read the operator's private config.ini, even when it exists locally.
    files["config.ini"] = files["config.example.ini"]
    return files


def build(root: Path, output: Path) -> tuple[Path, Path]:
    version = read_version(root)
    validate_source(root, version)
    files = source_files(root)
    output.mkdir(parents=True, exist_ok=True)
    archive = output / f"MailFlow-Monitor-v{version}.zip"
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as bundle:
        for name, content in sorted(files.items()):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            mode = 0o600 if name == "config.ini" else 0o755 if name == "run-monitor.sh" else 0o644
            info.external_attr = (stat.S_IFREG | mode) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            bundle.writestr(info, content, compresslevel=9)
    with zipfile.ZipFile(archive) as bundle:
        if bundle.testzip() is not None:
            raise ValueError("Release archive failed its integrity check.")
    checksum = archive.with_suffix(archive.suffix + ".sha256")
    checksum.write_text(f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n", encoding="utf-8")
    print(f"Built {archive} ({len(files)} files)")
    print(f"Checksum {checksum}")
    return archive, checksum


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, default=Path("dist"))
    args = parser.parse_args()
    try:
        build(ROOT, args.output_dir.resolve())
    except (OSError, ValueError, KeyError, configparser.Error, zipfile.BadZipFile) as error:
        print(f"Release build failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
