"""Server gateway contracts; no real provider credentials are used."""
import copy
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch
import io

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "iproyal_gateway", ROOT / "scripts/gateway/iproyal_gateway.py")
gateway = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gateway)


class GatewayTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.auth = self.root / "shared.txt"
        self.password = "p:a@ss%$'word"
        self.auth.write_text("127.0.0.1:12323:test-user:" + self.password + "\n")
        self.auth.chmod(0o600)
        self.settings = {
            "version": 1, "default_credentials_file": str(self.auth),
            "routes": {
                "us": {"enabled": True, "http_port": 13128, "socks_port": 13129},
                "jp": {"enabled": False, "http_port": 13138, "socks_port": 13139},
            },
        }

    def config(self, name="us", settings=None, **kwargs):
        return gateway.build_config(settings or self.settings, name, **kwargs)

    def test_two_listeners_share_one_authenticated_fixed_chain(self):
        cfg = self.config()
        self.assertEqual([x["addr"] for x in cfg["services"]],
                         ["127.0.0.1:13128", "127.0.0.1:13129"])
        self.assertEqual([x["handler"]["type"] for x in cfg["services"]],
                         ["http", "socks5"])
        self.assertTrue(all(x["handler"]["chain"] == "iproyal-us"
                            for x in cfg["services"]))
        node = cfg["chains"][0]["hops"][0]["nodes"][0]
        self.assertEqual(node["addr"], "127.0.0.1:12323")
        self.assertEqual(node["connector"]["auth"],
                         {"username": "test-user", "password": self.password})
        self.assertFalse(cfg["services"][1]["handler"]["metadata"]["udp"])
        self.assertFalse(cfg["services"][1]["handler"]["metadata"]["bind"])

    def test_disabled_japan_cannot_start_or_load_credentials(self):
        self.settings["routes"]["jp"]["credentials_file"] = str(self.root / "missing")
        with self.assertRaisesRegex(gateway.GatewayError, "disabled"):
            self.config("jp")

    def test_enabling_japan_without_its_endpoint_cannot_inherit_us(self):
        self.settings["routes"]["jp"]["enabled"] = True
        with self.assertRaisesRegex(gateway.GatewayError, "endpoint"):
            self.config("jp")

    def test_explicit_null_upstream_is_a_safe_validation_error(self):
        self.settings["routes"]["us"]["upstream"] = None
        with self.assertRaises(gateway.GatewayError):
            self.config()

    def test_service_setup_selects_each_routes_declared_credential_reference(self):
        other = self.root / "japan.txt"
        other.write_text("jp.invalid:12323:japan-user:japan-password")
        other.chmod(0o600)
        self.settings["routes"]["jp"].update(enabled=True, credentials_file=str(other))
        routes = self.root / "routes.json"
        routes.write_text(json.dumps(self.settings))
        for name, expected in (("us", self.auth), ("jp", other)):
            path = gateway.configure_service(routes, name, self.root / "systemd")
            text = path.read_text()
            # systemd reads LoadCredential=ID:PATH as it stands. With the value in
            # quotes the unit fails at step CREDENTIALS (seen on systemd 257).
            self.assertEqual(text.splitlines(), [
                "[Service]", "LoadCredential=",
                "LoadCredential=routes:" + str(routes).replace("%", "%%"),
                "LoadCredential=upstream:" + str(expected).replace("%", "%%")])
            self.assertNotIn(self.password, text)
            self.assertNotIn("japan-password", text)

    @unittest.skipIf(os.name == "nt", "POSIX systemd credential modes")
    def test_systemd_private_group_read_copy_is_supported_but_ordinary_files_are_not(self):
        credentials_dir = self.root / "credentials"
        credentials_dir.mkdir(mode=0o700)
        copied = credentials_dir / "upstream"
        copied.write_text(self.auth.read_text())
        copied.chmod(0o440)
        with self.assertRaises(gateway.GatewayError):
            self.config(credential_path=copied)
        with patch.dict(os.environ, {"CREDENTIALS_DIRECTORY": str(credentials_dir)}):
            cfg = self.config(credential_path=copied)
            self.assertEqual(cfg["chains"][0]["hops"][0]["nodes"][0]["addr"], "127.0.0.1:12323")
            copied.chmod(0o444)
            with self.assertRaises(gateway.GatewayError):
                self.config(credential_path=copied)

    def test_two_routes_can_share_credentials_but_override_endpoint(self):
        self.settings["routes"]["jp"].update(
            enabled=True, upstream={"host": "japan.invalid", "port": 12324})
        us, jp = self.config(), self.config("jp")
        a, b = (x["chains"][0]["hops"][0]["nodes"][0] for x in (us, jp))
        self.assertEqual(a["connector"]["auth"], b["connector"]["auth"])
        self.assertEqual(b["addr"], "japan.invalid:12324")
        self.assertNotEqual(us["services"][1]["addr"], jp["services"][1]["addr"])

    def test_per_route_auth_override_and_systemd_credential_copy(self):
        other = self.root / "other.json"
        other.write_text(json.dumps({"username": "different", "password": "secret:!"}))
        other.chmod(0o600)
        self.settings["routes"]["jp"].update(
            enabled=True, upstream={"host": "jp.invalid", "port": 12323},
            credentials_file=str(other))
        node = self.config("jp")["chains"][0]["hops"][0]["nodes"][0]
        self.assertEqual(node["connector"]["auth"]["username"], "different")
        self.auth.unlink()
        # Runtime systemd copies supersede the original root-only reference.
        self.settings["routes"]["us"]["upstream"] = {"host": "us.invalid", "port": 12323}
        cfg = self.config(credential_path=other)
        self.assertEqual(cfg["chains"][0]["hops"][0]["nodes"][0]["addr"], "us.invalid:12323")

    def test_rejects_invalid_or_colliding_route_metadata(self):
        for mutate in (
            lambda s: s["routes"]["us"].update(http_port=0),
            lambda s: s["routes"]["us"].update(socks_port=13128),
            lambda s: s["routes"]["jp"].update(socks_port=13129),
            lambda s: s["routes"]["us"].update(enabled="false"),
            lambda s: s["routes"]["us"].update(upstream={"host": "bad\nhost", "port": 12323}),
            lambda s: s["routes"]["us"].update(http_port=True),
            lambda s: s.update(default_credentials_file="relative.txt"),
        ):
            with self.subTest(mutate=mutate):
                settings = copy.deepcopy(self.settings)
                mutate(settings)
                with self.assertRaises(gateway.GatewayError):
                    self.config(settings=settings)

    def test_bad_credentials_errors_never_include_contents(self):
        for value in ("password-secret", "host:0:user:password-secret",
                      "host:12323:user:password-secret\nsecond-line",
                      '{"username":"user","password":"password-secret\\n"}'):
            self.auth.write_text(value)
            with self.subTest(value=value):
                with self.assertRaises(gateway.GatewayError) as ctx:
                    self.config()
                self.assertNotIn("password-secret", str(ctx.exception))

    @unittest.skipIf(os.name == "nt", "POSIX permissions")
    def test_rejects_world_readable_secrets(self):
        self.auth.chmod(0o644)
        with self.assertRaisesRegex(gateway.GatewayError, "private"):
            self.config()

    def test_private_runtime_file_is_atomic_and_preserves_password(self):
        path = self.root / "run" / "gost.json"
        cfg = self.config()
        gateway.write_private_config(path, cfg)
        self.assertEqual(json.loads(path.read_text()), cfg)
        if os.name != "nt":
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(list(path.parent.iterdir()), [path])

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine in ("x86_64", "amd64"), "Linux AMD64 installer")
    def test_bad_download_checksum_preserves_existing_binary(self):
        binary = self.root / "gost"
        binary.write_bytes(b"existing verified binary")
        with patch.object(gateway.urllib.request, "urlopen", return_value=io.BytesIO(b"bad download")):
            with self.assertRaisesRegex(gateway.GatewayError, "checksum"):
                gateway.install_engine(binary)
        self.assertEqual(binary.read_bytes(), b"existing verified binary")


if __name__ == "__main__":
    unittest.main()
