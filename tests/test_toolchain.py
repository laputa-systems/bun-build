from __future__ import annotations

import hashlib
import unittest
from unittest.mock import patch

from buildsys.toolchain import vendored_source_identity
from buildsys.webkit import WebKitError, webkit_revision


class VendoredSourceIdentityTest(unittest.TestCase):
    def test_matches_upstream_identity_algorithm(self):
        commit = "ed81866f163f0c7026aa6fd8388adf37242eb32a"
        patches = ["first\r\npatch", "second\npatch"]
        digest = hashlib.sha256()
        digest.update(commit.encode())
        for content in patches:
            digest.update(b"\0")
            digest.update(content.replace("\r\n", "\n").encode())
        self.assertEqual(vendored_source_identity(commit, patches), digest.hexdigest()[:16])

    def test_patch_content_changes_identity(self):
        commit = "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"
        self.assertNotEqual(vendored_source_identity(commit, ["a"]), vendored_source_identity(commit, ["b"]))

class WebKitRevisionContractTest(unittest.TestCase):
    def test_rejects_invalid_revision_shape(self):
        with (
            patch("pathlib.Path.read_text", return_value='{"upstream":{"webkit_revision":"not-a-commit"}}'),
            self.assertRaises(WebKitError),
        ):
            webkit_revision(__import__("pathlib").Path("/unused"))


if __name__ == "__main__":
    unittest.main()
