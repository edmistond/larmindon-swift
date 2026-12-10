"""Tests for scripts/larmindon, the replay-link driver (issue #30)."""

import importlib.machinery
import importlib.util
import json
import pathlib
import sys
import tempfile
import unittest
import urllib.parse

sys.dont_write_bytecode = True  # the script has no .py name; keep scripts/ free of __pycache__
SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "larmindon"
_loader = importlib.machinery.SourceFileLoader("larmindon_cli", str(SCRIPT))
_spec = importlib.util.spec_from_loader("larmindon_cli", _loader)
cli = importlib.util.module_from_spec(_spec)
_loader.exec_module(cli)


class ReplayURLTests(unittest.TestCase):
    def test_url_carries_source_request_and_only_given_overrides(self):
        url = cli.replay_url(
            pathlib.Path("/tmp/A no-gain"), "abc",
            {"provider": "soniox", "noise": "localvqe_small", "chunk": None},
        )
        parsed = urllib.parse.urlsplit(url)
        self.assertEqual((parsed.scheme, parsed.netloc), ("larmindon", "replay"))
        query = dict(urllib.parse.parse_qsl(parsed.query))
        self.assertEqual(query, {
            "source": "/tmp/A no-gain", "request": "abc",
            "provider": "soniox", "noise": "localvqe_small",
        })
        self.assertNotIn("+", url, "spaces are %20, which the app's URLComponents reads back")

    def test_zip_runs_land_in_the_unzipped_folder(self):
        self.assertEqual(cli.recording_folder(pathlib.Path("/r/rec.zip")), pathlib.Path("/r/rec"))
        self.assertEqual(cli.recording_folder(pathlib.Path("/r/rec")), pathlib.Path("/r/rec"))


class FindRunTests(unittest.TestCase):
    def test_matches_only_its_own_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            replays = pathlib.Path(tmp)
            for name, request in [("a soniox", "other"), ("b soniox", "mine"), ("c soniox", None)]:
                (replays / name).mkdir()
                meta = {"recording": "x"} | ({"requestID": request} if request else {})
                (replays / name / "replay.json").write_text(json.dumps(meta))
            (replays / "d soniox").mkdir()
            (replays / "d soniox" / "replay.json").write_text("{trunc")
            self.assertEqual(cli.find_run(replays, "mine"), replays / "b soniox")
            self.assertIsNone(cli.find_run(replays, "absent"))
            self.assertIsNone(cli.find_run(replays / "missing", "mine"))


if __name__ == "__main__":
    unittest.main()
