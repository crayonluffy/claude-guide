#!/usr/bin/env python3
"""Private per-route GOST configuration, credentials and pinned installation.

No provider secrets are accepted on the command line or printed by this tool.
The systemd template loads the selected credential reference into its private
credential directory; only its runtime GOST JSON contains the actual password.
"""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import sys
import tarfile
import tempfile
import urllib.request

GOST_VERSION = "3.3.3"
GOST_SHA256 = "f4c1255dc892a7014c0ad6e5f1c3573108f7bea4403f04f21873406ab58aa666"
GOST_URL = ("https://github.com/go-gost/gost/releases/download/v" + GOST_VERSION
            + "/gost_" + GOST_VERSION + "_linux_amd64.tar.gz")
NAME = re.compile(r"[a-z][a-z0-9-]{0,31}\Z")


class GatewayError(ValueError):
    """An operator-safe error that never embeds credential values."""


def port(value):
    if type(value) is not int or not 1 <= value <= 65535:
        raise GatewayError("port must be an integer from 1 to 65535")
    return value


def absolute_path(value):
    if (not isinstance(value, str) or not Path(value).is_absolute()
            or any(ord(c) < 32 for c in value)):
        raise GatewayError("credential/configuration path must be absolute")
    return Path(value)


def host(value):
    if not isinstance(value, str) or not value or len(value) > 253:
        raise GatewayError("invalid upstream host")
    try:
        ipaddress.ip_address(value)
    except ValueError:
        if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?", value):
            raise GatewayError("invalid upstream host") from None
    return value


def validate_settings(settings):
    if not isinstance(settings, dict) or settings.get("version") != 1:
        raise GatewayError("unsupported routes configuration version")
    if settings.get("default_credentials_file") is not None:
        absolute_path(settings["default_credentials_file"])
    routes = settings.get("routes")
    if not isinstance(routes, dict) or not routes:
        raise GatewayError("routes must be a nonempty object")
    used = set()
    for name, route in routes.items():
        if not NAME.fullmatch(name) or not isinstance(route, dict):
            raise GatewayError("invalid route name or record")
        if type(route.get("enabled")) is not bool:
            raise GatewayError("enabled must be a boolean")
        for key in ("http_port", "socks_port"):
            p = port(route.get(key))
            if p in used:
                raise GatewayError("route listener ports must be distinct")
            used.add(p)
        if route.get("credentials_file") is not None:
            absolute_path(route["credentials_file"])
        if "upstream" in route:
            upstream = route["upstream"]
            if not isinstance(upstream, dict):
                raise GatewayError("upstream must contain host and port")
            host(upstream.get("host"))
            port(upstream.get("port"))
        elif route["enabled"] and name != "us" and not route.get("credentials_file"):
            raise GatewayError("enabled route requires its own endpoint or credential export")
    return settings


def read_settings(path):
    try:
        settings = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        raise GatewayError("cannot read valid routes configuration") from None
    return validate_settings(settings)


def credential_reference(settings, name):
    try:
        value = settings["routes"][name].get(
            "credentials_file", settings.get("default_credentials_file"))
    except (KeyError, TypeError):
        raise GatewayError("unknown route") from None
    return absolute_path(value)


def read_credentials(path):
    try:
        path = Path(path)
        if os.name != "nt":
            mode = stat.S_IMODE(path.stat().st_mode)
            directory = os.environ.get("CREDENTIALS_DIRECTORY")
            # systemd credentials can be root:service-group 0440 inside a
            # private, read-only credential mount. Ordinary sources stay 0600.
            systemd_copy = (directory and path.resolve().parent == Path(directory).resolve()
                            and path.name == "upstream")
            if mode & (0o037 if systemd_copy else 0o077):
                raise GatewayError("credential file must be private (mode 0600)")
        text = path.read_text(encoding="utf-8").rstrip("\r\n")
        if text.startswith("{"):
            data = json.loads(text)
        else:
            h, p, username, password = text.split(":", 3)
            data = {"host": h, "port": int(p), "username": username, "password": password}
        if not isinstance(data, dict):
            raise ValueError()
        for field in ("username", "password"):
            value = data.get(field)
            if (not isinstance(value, str) or not 1 <= len(value.encode("utf-8")) <= 255
                    or any(c in value for c in "\r\n\x00")):
                raise ValueError()
        if "host" in data or "port" in data:
            host(data.get("host"))
            port(data.get("port"))
        return data
    except GatewayError:
        raise
    except (OSError, ValueError, TypeError, UnicodeError):
        raise GatewayError("cannot read valid upstream credentials") from None


def build_config(settings, name, credential_path=None):
    validate_settings(settings)
    if name not in settings["routes"]:
        raise GatewayError("unknown route")
    route = settings["routes"][name]
    if not route["enabled"]:
        raise GatewayError("route is disabled; supply and verify an upstream first")
    credentials = read_credentials(credential_path or credential_reference(settings, name))
    upstream = route.get("upstream", credentials)
    h, p = host(upstream.get("host")), port(upstream.get("port"))
    addr = "[{}]:{}".format(h, p) if ":" in h else "{}:{}".format(h, p)
    chain = "iproyal-" + name
    services = []
    for protocol, key in (("http", "http_port"), ("socks5", "socks_port")):
        services.append({
            "name": name + "-" + protocol,
            "addr": "127.0.0.1:" + str(route[key]),
            "handler": {"type": protocol, "chain": chain,
                        "metadata": {"udp": False, "bind": False, "notls": True}},
            "listener": {"type": "tcp"},
        })
    return {
        "log": {"level": "fatal", "format": "json", "output": "stderr"},
        "services": services,
        "chains": [{"name": chain, "hops": [{"name": "upstream", "nodes": [{
            "name": "provider", "addr": addr,
            "connector": {"type": "socks5", "metadata": {"notls": True},
                          "auth": {key: credentials[key] for key in ("username", "password")}},
            "dialer": {"type": "tcp"},
        }]}]}],
    }


def write_private_text(path, text):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink():
        raise GatewayError("runtime configuration must not be a symlink")
    fd, temporary = tempfile.mkstemp(prefix=".gateway-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def write_private_config(path, config):
    write_private_text(path, json.dumps(config, ensure_ascii=True) + "\n")


def configure_service(routes_path, name, unit_dir):
    """Resolve protected credential references into a route-specific drop-in.

    Run this again after changing a credential reference, then daemon-reload
    and restart only that route. Runtime instances never guess a shared login.
    """
    routes_path = absolute_path(str(routes_path))
    settings = read_settings(routes_path)
    build_config(settings, name)  # Validate source files before changing service configuration.
    reference = credential_reference(settings, name)
    def literal(value):
        # systemd takes ID:PATH as it stands; only '%' is special there. Quotes
        # would become part of the value and the unit fails at step CREDENTIALS.
        return value.replace("%", "%%")
    content = ("[Service]\nLoadCredential=\nLoadCredential="
               + literal("routes:" + str(routes_path)) + "\nLoadCredential="
               + literal("upstream:" + str(reference)) + "\n")
    path = Path(unit_dir) / ("iproyal-gateway@" + name + ".service.d") / "20-credentials.conf"
    write_private_text(path, content)
    return path


def install_engine(destination):
    """Install only the checksum-pinned Linux AMD64 artifact, never a latest URL."""
    destination = Path(destination)
    if sys.platform != "linux" or os.uname().machine not in ("x86_64", "amd64"):
        raise GatewayError("pinned installer supports Linux AMD64 only")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryFile() as archive:
        digest = hashlib.sha256()
        with urllib.request.urlopen(GOST_URL, timeout=60) as response:
            while True:
                block = response.read(1024 * 1024)
                if not block:
                    break
                archive.write(block)
                digest.update(block)
        if digest.hexdigest() != GOST_SHA256:
            raise GatewayError("download checksum mismatch")
        archive.seek(0)
        with tarfile.open(fileobj=archive, mode="r:gz") as package:
            member = package.getmember("gost")
            if not member.isfile():
                raise GatewayError("unexpected binary archive")
            fd, temporary = tempfile.mkstemp(prefix=".gost-", dir=destination.parent)
            try:
                with os.fdopen(fd, "wb") as output, package.extractfile(member) as source:
                    while True:
                        block = source.read(1024 * 1024)
                        if not block:
                            break
                        output.write(block)
                os.chmod(temporary, 0o755)
                os.replace(temporary, destination)
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    install = commands.add_parser("install-engine")
    install.add_argument("--destination", required=True)
    configure = commands.add_parser("configure-service")
    configure.add_argument("--routes", required=True)
    configure.add_argument("--route", required=True)
    configure.add_argument("--unit-dir", default="/etc/systemd/system")
    for command in ("validate", "run"):
        p = commands.add_parser(command)
        p.add_argument("--routes", required=True)
        p.add_argument("--route", required=True)
        p.add_argument("--credentials", help="systemd credential copy, never the credential value")
        if command == "run":
            p.add_argument("--runtime", required=True)
            p.add_argument("--binary", required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "install-engine":
            install_engine(args.destination)
            print("installed verified GOST " + GOST_VERSION)
            return 0
        if args.command == "configure-service":
            configure_service(args.routes, args.route, args.unit_dir)
            print("configured route credential references; daemon-reload and restart the affected route")
            return 0
        settings = read_settings(args.routes)
        config = build_config(settings, args.route, args.credentials)
        if args.command == "validate":
            print(json.dumps({"route": args.route, "valid": True,
                              "listeners": [s["addr"] for s in config["services"]]}))
            return 0
        runtime = Path(args.runtime) / "gost.json"
        write_private_config(runtime, config)
        # No credential values in argv or environment. GOST reads private JSON.
        os.execv(args.binary, [args.binary, "-C", str(runtime)])
    except GatewayError as error:
        print("gateway: " + str(error), file=sys.stderr)
    except (OSError, ValueError, tarfile.TarError):
        print("gateway: operation failed; check protected configuration and service status", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
