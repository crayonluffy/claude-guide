# Private IPRoyal gateway

This optional Linux server component provides a credential-free HTTP/SOCKS
listener pair per purchased upstream. Users reach those listeners through
their existing SSH keys. Two routes can share the same login or use separate
credentials; each route runs as a separate systemd service.

| Route | HTTP on server loopback | SOCKS5 on server loopback |
| --- | --- | --- |
| US | 13128 | 13129 |
| Japan | 13138 | 13139 |

If a different service on the server must keep port 13128 (for example an
existing HTTP relay), give the route another `http_port` in `routes.json`, for
example 13130, and register that port on the clients:
`proxy-nodes gateway add iproyal-us usvpn 13130 13129`. The two ports of a
route only have to be free and different.

Japan is disabled in the example. Supply a real Japanese endpoint and verify
it before enabling or registering it. A US-hosted gateway can use a Japanese
upstream; the additional network hop affects latency.

## Server installation

Run from this repository on the Linux AMD64 server. Back up any existing
services using these ports and test new listeners on temporary loopback ports
before replacing a working relay.

```sh
sudo install -D -m 755 scripts/gateway/iproyal_gateway.py /usr/local/lib/iproyal-gateway/iproyal_gateway.py
sudo python3 /usr/local/lib/iproyal-gateway/iproyal_gateway.py install-engine --destination /opt/iproyal-gateway/gost-3.3.3
sudo install -m 644 scripts/gateway/iproyal-gateway@.service /etc/systemd/system/iproyal-gateway@.service
sudo install -d -m 700 /etc/iproyal-gateway/credentials
sudo install -m 600 scripts/gateway/routes.example.json /etc/iproyal-gateway/routes.json
sudoedit /etc/iproyal-gateway/routes.json /etc/iproyal-gateway/credentials/shared.json
sudo chmod 600 /etc/iproyal-gateway/credentials/shared.json
```

Replace the example US host with the purchased upstream. The shared credential
file is JSON with `username` and `password` fields. Enter secrets in the
protected editor, never in shell arguments. A route's `credentials_file`
overrides `default_credentials_file`. An existing protected export containing
one `host:port:username:password` line can also be referenced; colons in the
password are preserved. The US route can import its endpoint from that export.
Other routes require an explicit `upstream` object or their own credential
export, so enabling Japan alone cannot silently inherit a shared US endpoint.

Configure the selected credential reference into the actual service:

```sh
sudo python3 /usr/local/lib/iproyal-gateway/iproyal_gateway.py configure-service --routes /etc/iproyal-gateway/routes.json --route us
sudo systemctl daemon-reload
sudo systemctl enable --now iproyal-gateway@us.service
sudo systemctl status iproyal-gateway@us.service
curl --proxy http://127.0.0.1:13128 https://api.ipify.org
curl --proxy socks5h://127.0.0.1:13129 https://api.ipify.org
```

Wait for **both listeners** and verify both exit IPs before client cutover.
`systemctl is-active` alone can precede listener readiness. Only enable Japan
after adding and verifying its own endpoint; run the same setup command with
`--route jp` and enable `iproyal-gateway@jp.service`.

After changing a credential **reference**, rerun `configure-service` for that
route, run `systemctl daemon-reload`, then restart that route. Password or
upstream changes in the existing files require restarting the affected route
to load the new private credential copy. The other route stays running.

The installer pins [GOST v3.3.3](https://github.com/go-gost/gost/releases/tag/v3.3.3)
Linux AMD64 and checks SHA-256
`f4c1255dc892a7014c0ad6e5f1c3573108f7bea4403f04f21873406ab58aa666`
before installation. It never compiles on the VM or downloads an unchecked
latest release. Binary installation for other server architectures is outside
this helper; client scripts still support Windows, Linux/WSL and macOS.

## Existing SSH accounts

Use existing aliases and keys. No remote shell command is needed to register a
gateway. An administrator of a forwarding-only account can permit the required
destinations in that account's existing SSH policy:

```text
PermitOpen 127.0.0.1:13128 127.0.0.1:13129 127.0.0.1:13138 127.0.0.1:13139
```

Keep listeners private and allow SSH forwarding according to the account's
existing restrictions. This component does not create users, change SSH
privileges, or open public proxy ports. The legacy raw relay on 11080 still
requires provider authentication and is not the new SOCKS gateway.

## Client registration

Install an updated standalone profile, keep the existing SSH alias, then run:

```sh
proxy-nodes gateway add iproyal-us usvpn 13128 13129
tunnel-start iproyal-us
proxy-status
cc --node iproyal-us
cx --node iproyal-us
```

The commands are the same on Windows. Register Japan with `iproyal-jp`,
`usvpn`, `13138`, `13139` only after server verification. `proxy-nodes gateway
list` lists local registrations; `proxy-nodes gateway remove NAME` removes an
inactive registration. Disconnect a running gateway and change its default
selection before changing/removing its registration.

Use the local SOCKS port shown by `proxy-status` for Clash or other SOCKS5
clients, with no provider username or password. Local ports are allocated
per node; do not assume they equal the server ports. Connecting from the tray
or with `tunnel-start iproyal-us` keeps the worker alive even without a
Claude/Codex session.
This release adds no client startup-at-login task. Connect the gateway before
using it in Clash; until connected, that route fails closed.

Registrations live in `~/.claude-proxy.gateways`, separate from the ordinary
node cache. The four tab-separated fields are name, existing SSH alias, remote
HTTP port, remote SOCKS port. They contain no provider endpoint or credentials.
Registration creates no SSH alias; older clients cannot read these gateway
nodes. Existing direct VM nodes and workers keep their current routing.

## Failure handling and tests

The HTTP and SOCKS listeners use one fixed upstream chain, with no direct or
cross-country fallback. UDP and SOCKS BIND are rejected. This is a proxy for
TCP/HTTP/HTTPS, not a whole-device VPN. Engine output is discarded by the unit
to avoid leaking provider diagnostic details. Use safe validation and service
status instead:

```sh
sudo python3 /usr/local/lib/iproyal-gateway/iproyal_gateway.py validate --routes /etc/iproyal-gateway/routes.json --route us
python3 -m unittest tests.test_iproyal_gateway
GOST_TEST_BINARY=/path/to/verified/gost python3 -m unittest tests.test_iproyal_gateway_integration
```

The integration tests use local authenticated upstream fixtures and the real
GOST binary. They verify independent routes, private credential copies, remote
DNS, HTTP CONNECT, authentication failures, outages and absence of direct
fallback. Real Japan egress still requires a purchased Japanese endpoint.
