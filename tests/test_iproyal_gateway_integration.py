"""Real GOST against local authenticated upstreams; opt in with GOST_TEST_BINARY."""
import http.client
import http.server
import json
import os
from pathlib import Path
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from tests.test_iproyal_gateway import gateway, ROOT

BINARY = os.environ.get("GOST_TEST_BINARY")


def receive(stream, count):
    result = b""
    while len(result) < count:
        part = stream.recv(count - len(result))
        if not part:
            raise ConnectionError("proxy closed the connection")
        result += part
    return result


class Upstream(socketserver.BaseRequestHandler):
    """Only a protocol fixture: the production server is always GOST."""
    def handle(self):
        stream = self.request
        stream.settimeout(3)
        try:
            version, count = receive(stream, 2)
            methods = receive(stream, count)
            if version != 5 or 2 not in methods:
                stream.sendall(b"\x05\xff")
                return
            stream.sendall(b"\x05\x02")
            version, length = receive(stream, 2)
            username = receive(stream, length).decode()
            password = receive(stream, receive(stream, 1)[0]).decode()
            if version != 1 or (username, password) != self.server.auth:
                stream.sendall(b"\x01\x01")
                return
            self.server.authenticated += 1
            stream.sendall(b"\x01\x00")
            version, command, _, kind = receive(stream, 4)
            if kind == 3:
                target = receive(stream, receive(stream, 1)[0]).decode()
            elif kind == 1:
                target = socket.inet_ntoa(receive(stream, 4))
            else:
                target = socket.inet_ntop(socket.AF_INET6, receive(stream, 16))
            port = int.from_bytes(receive(stream, 2), "big")
            self.server.targets.append((command, target, port))
            stream.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
            data = b""
            while b"\r\n\r\n" not in data:
                data += receive(stream, 1)
            body = self.server.marker.encode()
            stream.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: "
                           + str(len(body)).encode() + b"\r\n\r\n" + body)
        except (OSError, ConnectionError):
            return


class MockServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@unittest.skipUnless(BINARY, "set GOST_TEST_BINARY to the verified GOST binary")
class GatewayIntegration(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.auth = ("fixture-user", "punctuation:p@ss%$'word")
        self.servers, self.ports = {}, {}
        self.processes = []
        self.addCleanup(self.stop_processes)
        credentials = self.root / "credentials.json"
        credentials.write_text(json.dumps(dict(zip(("username", "password"), self.auth))))
        credentials.chmod(0o600)
        routes = {}
        for route in ("us", "jp"):
            server = MockServer(("127.0.0.1", 0), Upstream)
            server.auth, server.marker, server.targets = self.auth, route.upper(), []
            server.authenticated = 0
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
            self.servers[route] = server
            ports = (free_port(), free_port())
            self.ports[route] = ports
            routes[route] = {"enabled": True, "http_port": ports[0], "socks_port": ports[1],
                             "upstream": {"host": "127.0.0.1", "port": server.server_address[1]}}
        self.settings = {"version": 1, "default_credentials_file": str(credentials), "routes": routes}
        for route in routes:
            self.start_route(route)

    def stop_processes(self):
        for process in self.processes:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()

    def start_route(self, route):
        routes_path = self.root / "routes.json"
        gateway.write_private_config(routes_path, self.settings)
        gateway.configure_service(routes_path, route, self.root / "systemd")
        credentials_dir = self.root / (route + "-credentials")
        credentials_dir.mkdir(mode=0o700, exist_ok=True)
        copied = credentials_dir / "upstream"
        if copied.exists():
            copied.chmod(0o600)
        copied.write_bytes(gateway.credential_reference(self.settings, route).read_bytes())
        copied.chmod(0o440)
        env = dict(os.environ, CREDENTIALS_DIRECTORY=str(credentials_dir))
        process = subprocess.Popen([
            sys.executable, str(ROOT / "scripts/gateway/iproyal_gateway.py"), "run",
            "--routes", str(routes_path), "--route", route, "--credentials", str(copied),
            "--runtime", str(self.root / route), "--binary", BINARY], env=env,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.processes.append(process)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if process.poll() is not None:
                self.fail("GOST exited before its listeners were ready")
            try:
                with socket.create_connection(("127.0.0.1", self.ports[route][1]), timeout=.2):
                    return
            except OSError:
                time.sleep(.03)
        self.fail("GOST listener did not become ready")

    def http(self, route, target="http://remote-dns-fixture.invalid/resource"):
        connection = http.client.HTTPConnection("127.0.0.1", self.ports[route][0], timeout=4)
        try:
            connection.request("GET", target)
            response = connection.getresponse()
            return response.status, response.read().decode()
        finally:
            connection.close()

    def socks(self, route, target="remote-dns-fixture.invalid", port=80, command=1):
        with socket.create_connection(("127.0.0.1", self.ports[route][1]), timeout=4) as stream:
            stream.sendall(b"\x05\x01\x00")
            self.assertEqual(receive(stream, 2), b"\x05\x00", "local SOCKS must not need vendor auth")
            encoded = target.encode()
            stream.sendall(bytes([5, command, 0, 3, len(encoded)]) + encoded + port.to_bytes(2, "big"))
            reply = receive(stream, 4)
            if reply[1] != 0:
                raise ConnectionError("gateway rejected SOCKS request")
            count = {1: 4, 4: 16}.get(reply[3])
            if count is None:
                count = receive(stream, 1)[0]
            receive(stream, count + 2)
            stream.sendall(b"GET / HTTP/1.1\r\nHost: fixture.invalid\r\nConnection: close\r\n\r\n")
            data = b""
            while True:
                part = stream.recv(4096)
                if not part:
                    break
                data += part
            return data.split(b"\r\n\r\n", 1)[1].decode()

    def test_both_http_and_socks_routes_inject_auth_and_preserve_remote_dns(self):
        for route in ("us", "jp"):
            self.assertEqual(self.http(route), (200, route.upper()))
            self.assertEqual(self.socks(route), route.upper())
            self.assertGreaterEqual(self.servers[route].authenticated, 2)
            self.assertTrue(all(t[1] == "remote-dns-fixture.invalid"
                                for t in self.servers[route].targets))

    def test_http_connect_uses_the_route_upstream(self):
        for route in ("us", "jp"):
            connection = http.client.HTTPConnection("127.0.0.1", self.ports[route][0], timeout=4)
            connection.set_tunnel("connect-fixture.invalid", 443)
            try:
                connection.request("GET", "/")
                response = connection.getresponse()
                self.assertEqual(response.read().decode(), route.upper())
                self.assertIn((1, "connect-fixture.invalid", 443), self.servers[route].targets)
            finally:
                connection.close()

    def test_service_entrypoint_uses_distinct_route_credentials(self):
        self.stop_processes()
        for route in ("us", "jp"):
            credentials = self.root / (route + "-login.json")
            auth = (route + "-user", route + ":private-password")
            self.servers[route].auth = auth
            credentials.write_text(json.dumps(dict(zip(("username", "password"), auth))))
            credentials.chmod(0o600)
            self.settings["routes"][route]["credentials_file"] = str(credentials)
            self.start_route(route)
        for route in ("us", "jp"):
            self.assertEqual(self.http(route), (200, route.upper()))
            self.assertEqual(self.socks(route), route.upper())

    def test_rejected_credentials_do_not_fall_back_to_second_route(self):
        self.servers["us"].auth = ("reject", "reject")
        self.assertGreaterEqual(self.http("us")[0], 400)
        with self.assertRaises((ConnectionError, OSError)):
            self.socks("us")
        self.assertEqual(self.http("jp"), (200, "JP"))
        self.assertEqual(self.socks("jp"), "JP")

    def test_outage_fails_closed_even_for_a_directly_reachable_target(self):
        hits = []
        class Target(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                hits.append(True)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"DIRECT-ESCAPE")
            def log_message(self, *args):
                pass
        direct = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Target)
        threading.Thread(target=direct.serve_forever, daemon=True).start()
        self.addCleanup(direct.server_close)
        self.addCleanup(direct.shutdown)
        self.servers["us"].shutdown()
        self.servers["us"].server_close()
        port = direct.server_address[1]
        self.assertGreaterEqual(self.http("us", "http://127.0.0.1:%d/" % port)[0], 400)
        with self.assertRaises((ConnectionError, OSError)):
            self.socks("us", "127.0.0.1", port)
        self.assertEqual(hits, [])
        self.assertEqual(self.http("jp"), (200, "JP"))

    def test_socks_bind_and_udp_are_rejected(self):
        for command in (2, 3):
            with self.subTest(command=command):
                with self.assertRaises((ConnectionError, OSError)):
                    self.socks("us", command=command)
        self.assertEqual(self.servers["us"].targets, [])


if __name__ == "__main__":
    unittest.main()
