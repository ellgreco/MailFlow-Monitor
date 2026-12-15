import importlib.util
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from unittest.mock import call, patch
from urllib.parse import parse_qs, urlsplit

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "publish-release.py"
SPEC = importlib.util.spec_from_file_location("mailflow_publish_release", SCRIPT)
publisher = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(publisher)
BUILD_SPEC = importlib.util.spec_from_file_location("mailflow_build_release", SCRIPT.with_name("build-release.py"))
builder = importlib.util.module_from_spec(BUILD_SPEC)
BUILD_SPEC.loader.exec_module(builder)

ENDPOINT = "repos/example/MailFlow-Monitor"
TAG = "v4.4.5"
TAG_URL = f"{ENDPOINT}/releases/tags/{TAG}"
PAGE_ONE = f"{ENDPOINT}/releases?per_page=100&page=1"
PAGE_TWO = f"{ENDPOINT}/releases?per_page=100&page=2"
DRAFT = {"id": 42, "tag_name": TAG, "draft": True}
PUBLISHED = {"id": 42, "tag_name": TAG, "draft": False}
FULL_PAGE = [
    {"id": number, "tag_name": f"v0.0.{number}", "draft": False}
    for number in range(100)
]


class ReleaseLookupTests(unittest.TestCase):
    def lookup(self, responses):
        with patch.object(publisher, "api", side_effect=responses) as mocked:
            result = publisher.find_release(ENDPOINT, TAG)
        return result, mocked.call_args_list

    def test_published_release_uses_tag_endpoint(self):
        result, calls = self.lookup([PUBLISHED])
        self.assertIs(result, PUBLISHED)
        self.assertEqual(calls, [call(TAG_URL, missing_ok=True)])

    def test_draft_is_found_when_tag_endpoint_returns_not_found(self):
        result, calls = self.lookup([None, [DRAFT]])
        self.assertIs(result, DRAFT)
        self.assertEqual(calls, [call(TAG_URL, missing_ok=True), call(PAGE_ONE)])

    def test_draft_is_found_on_later_page(self):
        result, calls = self.lookup([None, FULL_PAGE, [DRAFT]])
        self.assertIs(result, DRAFT)
        self.assertEqual(calls, [call(TAG_URL, missing_ok=True), call(PAGE_ONE), call(PAGE_TWO)])

    def test_no_matching_release_returns_none(self):
        result, calls = self.lookup([None, FULL_PAGE, []])
        self.assertIsNone(result)
        self.assertEqual(calls[-1], call(PAGE_TWO))

    def test_empty_repository_returns_none(self):
        result, calls = self.lookup([None, []])
        self.assertIsNone(result)
        self.assertEqual(len(calls), 2)

    def test_api_errors_propagate(self):
        sequences = (
            [RuntimeError("tag request failed")],
            [None, RuntimeError("release listing failed")],
            [None, FULL_PAGE, RuntimeError("second page failed")],
        )
        for responses in sequences:
            with self.subTest(responses=responses):
                with self.assertRaises(RuntimeError):
                    self.lookup(responses)

    def test_invalid_list_response_is_rejected(self):
        with self.assertRaisesRegex(RuntimeError, "invalid release list"):
            self.lookup([None, {"message": "unexpected response"}])


COMMIT = "a" * 40
RELEASE_ID = 12345


class FakeGitHub:
    """REST contract fixture: draft tag lookup stays 404, IDs remain available."""

    def __init__(self):
        self.tag_commit = None
        self.release = None
        self.calls = []
        self.contents = {}
        self.latest_tag = None
        self.fail_upload = None
        self.deny_tag_creation = False
        self.created = False

    def draft(self):
        return {
            "id": RELEASE_ID, "tag_name": TAG, "target_commitish": COMMIT,
            "draft": True, "assets": [],
            "upload_url": f"https://uploads.github.com/{ENDPOINT}/releases/{RELEASE_ID}/assets{{?name,label}}",
        }

    def asset(self, path, *, digest=None):
        content = path.read_bytes()
        asset = {
            "id": 1000 + len(self.contents), "name": path.name, "size": len(content),
            "state": "uploaded", "digest": digest or "sha256:" + hashlib.sha256(content).hexdigest(),
        }
        self.contents[asset["id"]] = content
        return asset

    def run(self, arguments, **kwargs):
        if arguments[:2] != ["gh", "api"]:
            raise AssertionError(f"Publication must use REST APIs: {arguments}")
        endpoint = arguments[2]
        method = arguments[arguments.index("--method") + 1] if "--method" in arguments else "GET"
        payload = json.loads(kwargs["input"]) if kwargs.get("input") is not None else None
        self.calls.append((method, endpoint, copy.deepcopy(payload)))

        def response(data=None, *, status=200, binary=False):
            output = data if binary else json.dumps(data) if data is not None else ""
            error = "" if status < 400 else f"gh: fixture failure (HTTP {status})"
            return subprocess.CompletedProcess(arguments, 0 if status < 400 else 1, output, error)

        if endpoint == TAG_URL:
            # Drafts are deliberately never available through this endpoint.
            if self.created:
                raise AssertionError("A newly created release must not be rediscovered by tag.")
            return response(self.release) if self.release and not self.release["draft"] else response(status=404)
        if endpoint == PAGE_ONE:
            if self.created:
                raise AssertionError("A newly created release must not be rediscovered through a list.")
            return response([self.release] if self.release else [])
        if endpoint == f"{ENDPOINT}/git/ref/tags/{TAG}":
            return response({"ref": f"refs/tags/{TAG}", "object": {"type": "commit", "sha": self.tag_commit}}) if self.tag_commit else response(status=404)
        if endpoint == f"{ENDPOINT}/commits/{TAG}":
            return response({"sha": self.tag_commit})
        if method == "POST" and endpoint == f"{ENDPOINT}/git/refs":
            if self.deny_tag_creation:
                return response(status=403)
            if payload != {"ref": f"refs/tags/{TAG}", "sha": COMMIT}:
                raise AssertionError("The exact tested commit must be tagged.")
            self.tag_commit = COMMIT
            return response({"ref": f"refs/tags/{TAG}", "object": {"type": "commit", "sha": COMMIT}})
        if method == "POST" and endpoint == f"{ENDPOINT}/releases":
            if self.release is not None or self.tag_commit != COMMIT:
                raise AssertionError("Create one release, after creating its exact Git tag.")
            if payload["tag_name"] != TAG or payload["target_commitish"] != COMMIT or payload["draft"] is not True:
                raise AssertionError("Draft creation must use explicit tag, commit and JSON boolean.")
            self.release = self.draft()
            self.created = True
            return response(copy.deepcopy(self.release), status=201)
        if endpoint == f"{ENDPOINT}/releases/{RELEASE_ID}":
            if self.release is None:
                return response(status=404)
            if method == "PATCH":
                if payload["tag_name"] != TAG or payload["target_commitish"] != COMMIT or payload["draft"] is not False:
                    raise AssertionError("Final publication must preserve tag and commit explicitly.")
                self.release.update(payload)
            return response(copy.deepcopy(self.release))
        if endpoint == f"{ENDPOINT}/releases/latest":
            return response({"tag_name": self.latest_tag}) if self.latest_tag else response(status=404)
        upload = urlsplit(endpoint)
        if upload.hostname == "uploads.github.com":
            if upload.path != f"/{ENDPOINT}/releases/{RELEASE_ID}/assets" or method != "POST":
                raise AssertionError("Upload must target the known release ID.")
            path = Path(arguments[arguments.index("--input") + 1])
            if parse_qs(upload.query) != {"name": [path.name]}:
                raise AssertionError("Upload filename must be encoded in the URL.")
            headers = [arguments[i + 1] for i, arg in enumerate(arguments) if arg == "-H"]
            if f"Content-Length: {path.stat().st_size}" not in headers:
                raise AssertionError("Binary upload must specify its exact Content-Length.")
            if path.name == self.fail_upload:
                self.fail_upload = None
                return response(status=502)
            asset = self.asset(path)
            self.release["assets"].append(asset)
            return response(asset, status=201)
        if endpoint.startswith(f"{ENDPOINT}/releases/assets/"):
            asset_id = int(endpoint.rsplit("/", 1)[1])
            return response(self.contents[asset_id], binary=True)
        raise AssertionError(f"Unexpected REST request: {method} {endpoint}")


class ReleasePublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="release-test-", dir=SCRIPT.parents[1])
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.archive = self.directory / "MailFlow-Monitor-v4.4.5.zip"
        self.archive.write_bytes(b"reviewed archive fixture")
        self.checksum = self.archive.with_suffix(".zip.sha256")
        self.checksum.write_text(f"{hashlib.sha256(self.archive.read_bytes()).hexdigest()}  {self.archive.name}\n")
        self.env = {"GITHUB_REPOSITORY": "example/MailFlow-Monitor", "GITHUB_SHA": COMMIT,
                    "GITHUB_REF": "refs/heads/main"}
        self.server = FakeGitHub()

    def invoke(self, **kwargs):
        with patch.dict(os.environ, self.env), patch.object(publisher.subprocess, "run", side_effect=self.server.run), redirect_stdout(io.StringIO()):
            publisher.publish(self.directory, version="4.4.5", **kwargs)

    def mutations(self):
        return [call for call in self.server.calls if call[0] != "GET"]

    def test_create_uses_returned_id_without_immediate_tag_lookup(self):
        self.invoke()
        self.assertFalse(self.server.release["draft"])
        self.assertEqual(len(self.server.release["assets"]), 2)
        calls = self.mutations()
        self.assertEqual(calls[0][1], f"{ENDPOINT}/git/refs")
        self.assertEqual(calls[1][1], f"{ENDPOINT}/releases")
        self.assertEqual(calls[-1][1], f"{ENDPOINT}/releases/{RELEASE_ID}")
        self.assertEqual(calls[-1][2]["make_latest"], "true")

    def test_resume_by_exact_id_bypasses_tag_and_list_lookup(self):
        self.server.release = self.server.draft()
        self.server.tag_commit = COMMIT
        self.server.created = True  # Any tag/list release lookup now raises.
        self.invoke(release_id=RELEASE_ID, make_latest=False)
        self.assertEqual(self.server.release["make_latest"], "false")
        self.assertFalse(any(endpoint == f"{ENDPOINT}/releases" for _, endpoint, _ in self.mutations()))

    def test_partial_upload_resumes_same_id_and_preserves_existing_asset(self):
        self.server.fail_upload = self.checksum.name
        with self.assertRaisesRegex(RuntimeError, "HTTP 502"):
            self.invoke()
        original = copy.deepcopy(self.server.release["assets"][0])
        self.server.calls.clear()
        self.server.created = False
        self.invoke()
        self.assertEqual(self.server.release["assets"][0], original)
        uploads = [endpoint for _, endpoint, _ in self.mutations() if endpoint.startswith("https://uploads.")]
        self.assertEqual(len(uploads), 1)
        self.assertIn(self.checksum.name, uploads[0])

    def test_published_same_tag_is_immutable_even_for_a_later_commit(self):
        self.server.release = self.server.draft()
        self.server.release.update(draft=False, target_commitish="b" * 40)
        self.invoke(release_id=RELEASE_ID)
        self.assertEqual(self.mutations(), [])

    def test_explicit_id_with_wrong_tag_is_rejected_even_if_published(self):
        self.server.release = self.server.draft()
        self.server.release.update(tag_name="untagged-fixture", draft=False)
        with self.assertRaisesRegex(ValueError, "identity"):
            self.invoke(release_id=RELEASE_ID)
        self.assertEqual(self.mutations(), [])

    def test_draft_from_another_commit_is_not_retargeted(self):
        self.server.release = self.server.draft()
        self.server.release["target_commitish"] = "b" * 40
        with self.assertRaisesRegex(ValueError, "another commit"):
            self.invoke(release_id=RELEASE_ID)
        self.assertEqual(self.mutations(), [])

    def test_existing_conflicting_tag_is_not_moved(self):
        self.server.tag_commit = "b" * 40
        with self.assertRaisesRegex(ValueError, "refusing to move"):
            self.invoke()
        self.assertEqual(self.mutations(), [])

    def test_different_existing_asset_is_not_overwritten(self):
        self.server.tag_commit = COMMIT
        self.server.release = self.server.draft()
        self.server.release["assets"] = [self.server.asset(self.archive, digest="sha256:wrong")]
        with self.assertRaisesRegex(ValueError, "refusing to overwrite"):
            self.invoke(release_id=RELEASE_ID)
        self.assertEqual(self.mutations(), [])

    def test_tag_permission_failure_does_not_create_a_release(self):
        self.server.deny_tag_creation = True
        with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
            self.invoke()
        self.assertIsNone(self.server.release)
        self.assertEqual(len(self.mutations()), 1)

    def test_later_latest_release_is_preserved(self):
        self.server.latest_tag = "v4.4.6"
        self.invoke()
        self.assertEqual(self.server.release["make_latest"], "false")

    def test_api_json_body_and_empty_delete_response(self):
        completed = subprocess.CompletedProcess([], 0, "", "")
        with patch.object(publisher.subprocess, "run", return_value=completed) as runner:
            result = publisher.api(f"{ENDPOINT}/releases/{RELEASE_ID}", method="DELETE")
        self.assertIsNone(result)
        self.assertIn("DELETE", runner.call_args.args[0])


class ReleasePackageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="release-package-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "source"
        self.root.mkdir()
        for name in builder.ROOT_FILES:
            self.write(name, "source fixture\n")
        for name in builder.DIRECTORIES:
            (self.root / name).mkdir(exist_ok=True)
        self.write("VERSION", "4.6.0\n")
        self.write("lib/Invoke-MailServices.ps1", "@{Version='4.6.0'}\n")
        self.write("lib/MonitorWatchdog.ps1", "@{Version='4.6.0'}\n")
        self.write("lib/Statistics.ps1", "if ($report.Version -gt [version]'4.6.0') { return }\n")
        self.write("example-status.html", "<span>Version 4.6.0</span>\n")
        self.template = (
            "; MailFlow Monitor 4.6.0\n[SMTP]\nServer=smtp.example.com\n"
            "FromAddress=sender@example.com\nPassword=REPLACE_ME\n"
            "[Mailbox]\nAddress=monitor@example.com\n[DNS]\nEnabled=false\n"
            "Domains=example.com,example.org,alerts.example.net\n"
        )
        self.write("config.example.ini", self.template)
        self.write("config.ini", "operator-private-configuration-must-not-be-packaged\n")
        self.write("docs/OPERATIONS.md", "Installation fixture\n")
        self.write("lib/DnsMonitoring.ps1", "# DNS monitoring fixture\n")
        self.write("lib/DnsResolver.cs", "internal sealed class ResolverFixture {}\n")
        self.write("tests/Test-DnsMonitoring.ps1", "# Offline resolver tests\n")
        self.write("tests/Test-DnsStatus.ps1", "# Offline public DNS status tests\n")

    def write(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def build(self, output):
        with redirect_stdout(io.StringIO()):
            return builder.build(self.root, Path(self.temp.name) / output)

    def test_archive_contains_dns_runtime_and_suites_with_clean_starter_config(self):
        archive, checksum = self.build("first")
        with zipfile.ZipFile(archive) as bundle:
            for name in ("lib/DnsMonitoring.ps1", "lib/DnsResolver.cs",
                         "tests/Test-DnsMonitoring.ps1", "tests/Test-DnsStatus.ps1"):
                self.assertEqual(bundle.read(name), (self.root / name).read_bytes())
            self.assertEqual(bundle.read("config.ini"), (self.root / "config.example.ini").read_bytes())
            self.assertNotEqual(bundle.read("config.ini"), (self.root / "config.ini").read_bytes())
            self.assertEqual(bundle.getinfo("config.ini").external_attr >> 16 & 0o777, 0o600)
            self.assertEqual(bundle.getinfo("lib/DnsResolver.cs").external_attr >> 16 & 0o777, 0o644)
        self.assertEqual(checksum.read_text().strip(), f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}")
        # Source modification times must not change the published artifact digest.
        os.utime(self.root / "lib/DnsResolver.cs", (1700000000, 1700000000))
        rebuilt, _ = self.build("second")
        self.assertEqual(rebuilt.read_bytes(), archive.read_bytes())

    def test_missing_dns_runtime_or_suite_stops_packaging(self):
        for name in ("lib/DnsMonitoring.ps1", "lib/DnsResolver.cs",
                     "tests/Test-DnsMonitoring.ps1", "tests/Test-DnsStatus.ps1"):
            with self.subTest(name=name):
                path = self.root / name
                content = path.read_bytes()
                path.unlink()
                try:
                    with self.assertRaisesRegex(ValueError, "required in every release"):
                        builder.source_files(self.root)
                finally:
                    path.write_bytes(content)

    def test_release_template_rejects_non_example_dns_domains(self):
        for domain in ("operator.invalid", "example.com.operator.invalid", "notexample.org"):
            with self.subTest(domain=domain):
                self.write("config.example.ini", self.template.replace("example.com,example.org,alerts.example.net", domain))
                with self.assertRaisesRegex(ValueError, r"\[DNS\] Domains"):
                    builder.validate_source(self.root, "4.6.0")


if __name__ == "__main__":
    unittest.main()

