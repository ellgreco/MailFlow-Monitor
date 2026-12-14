import importlib.util
from pathlib import Path
import unittest
from unittest.mock import call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "publish-release.py"
SPEC = importlib.util.spec_from_file_location("mailflow_publish_release", SCRIPT)
publisher = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(publisher)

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


if __name__ == "__main__":
    unittest.main()
