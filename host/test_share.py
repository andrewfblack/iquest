import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from iquest_share import create_server, private_address, snapshot


class ShareTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "Game Folder"
        self.root.mkdir()
        (self.root / "eqgame.exe").write_bytes(b"test game binary")

    def serve(self):
        server, fingerprint = create_server("127.0.0.1", 0, self.root, "test-token")
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.base = f"http://127.0.0.1:{server.server_port}"
        return fingerprint

    def get(self, suffix, token="test-token"):
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        with urlopen(Request(self.base + suffix, headers=headers), timeout=3) as response:
            return response.read()

    def test_manifest_and_incremental_content(self):
        (self.root / "nested folder").mkdir()
        (self.root / "nested folder" / "zone.s3d").write_bytes(b"test asset")
        (self.root / "eqclient.ini").write_text("personal settings")
        (self.root / "UI_me_server.ini").write_text("personal layout")
        fingerprint = self.serve()
        payload = self.get("/v1/manifest")
        self.assertEqual(hashlib.sha256(payload).hexdigest(), fingerprint)
        files = json.loads(payload)["files"]
        self.assertEqual({entry["path"] for entry in files}, {"eqgame.exe", "nested folder/zone.s3d"})
        for entry in files:
            data = self.get(f"/v1/files/{entry['id']}")
            self.assertEqual(len(data), entry["size"])
            self.assertEqual(hashlib.sha256(data).hexdigest(), entry["sha256"])

    def test_rejects_unpaired_clients_and_unknown_paths(self):
        self.serve()
        for suffix, token, status in (("/v1/manifest", "", 401), ("/v1/files/0", "wrong", 401),
                                      ("/v1/files/999", "test-token", 404),
                                      ("/v1/files/../../secret", "test-token", 404)):
            with self.assertRaises(HTTPError) as error:
                self.get(suffix, token)
            self.assertEqual(error.exception.code, status)

    def test_changed_host_file_requires_restart(self):
        self.serve()
        (self.root / "eqgame.exe").write_bytes(b"new version of test game binary")
        with self.assertRaises(HTTPError) as error:
            self.get("/v1/files/0")
        self.assertEqual(error.exception.code, 409)

    def test_symlink_is_not_shared(self):
        outside = self.root.parent / "secret.txt"
        outside.write_text("outside the game")
        try:
            (self.root / "link.txt").symlink_to(outside)
        except OSError as error:
            self.skipTest(f"Symlinks unavailable: {error}")
        _, payload, _ = snapshot(self.root)
        self.assertEqual([entry["path"] for entry in json.loads(payload)["files"]], ["eqgame.exe"])

    def test_case_conflicts_are_detected_on_case_sensitive_disks(self):
        (self.root / "Assets").mkdir()
        if (self.root / "assets").exists():
            self.skipTest("Case-insensitive test filesystem")
        (self.root / "assets").mkdir()
        with self.assertRaisesRegex(ValueError, "case-conflicting"):
            snapshot(self.root)

    def test_private_addresses_only(self):
        for address in ("192.168.1.5", "10.1.2.3", "172.22.1.9"):
            self.assertTrue(private_address(address))
        for address in ("0.0.0.0", "8.8.8.8", "172.32.1.9"):
            self.assertFalse(private_address(address))


if __name__ == "__main__":
    unittest.main()
