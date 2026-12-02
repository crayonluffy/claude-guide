# IPRoyal gateway over existing SSH access

Status: approved by the user on 2026-12-02; implementation in progress.

## Intent and agreed requirements

Users continue using SSH keys to connect through `usvpn`. IPRoyal-facing
connections originate from that VM, so clients do not need the provider's
credentials or direct access to its endpoint. The gateway must support two
independent outgoing proxy IPs, initially US and optionally Japan. Different
users or applications may use both routes concurrently.

The user has confirmed SSH-key access. A Japanese endpoint has not yet been
provided; it must be possible to add it later without rebuilding the client.
The same provider login may be shared between the endpoints when supported by
the purchased proxies, but the configuration must also allow separate
credentials if a later order requires them.

## Current evidence

On 2026-12-02, `usvpn` is a Google Cloud e2-micro: two guest-visible shared
vCPUs, about 965 MiB usable RAM, 555 MiB available, 1 GiB swap and 1.6 GiB free
disk. Load averages were zero. The existing HTTP relay uses about 55 MiB.
Google documents a 0.25-vCPU sustained allocation for e2-micro. Two configured
outgoing IPs are reasonable for light API traffic; this is not a throughput or
user-count guarantee. No VM upgrade is proposed just to add a second IP.

The existing server HTTP bridge on loopback port 13128 already injects the US
IPRoyal credentials and has been verified end-to-end. The raw TCP relay on
11080 does not inject SOCKS authentication, so forwarding it alone would still
require clients to know the provider password. Current client SSH `-D` traffic
exits directly from the VM and therefore is not an IPRoyal route.

## Approaches considered

1. **SSH gateway, selected:** reuse existing SSH identities and tunnel private
   server-side proxy listeners. This matches the current application, avoids
   new public proxy ports, and keeps provider authentication on the server.
2. **Public authenticated proxy:** usable without SSH, but adds a separate
   client-authentication and TLS deployment. This was not selected.
3. **Direct IPRoyal clients:** already possible, but distributes credentials
   and creates different provider-facing source IPs. It does not satisfy this
   gateway requirement.

## Traffic and server configuration

Each route has a private HTTP listener and a private SOCKS5 listener. Both add
the provider credentials on the VM. All listeners bind to loopback; SSH is the
client access mechanism. Existing SSH accounts and keys remain usable. This
change does not create users, change SSH privileges, or provide a new public
proxy endpoint.

The first production verification uses the operator's existing `crayon`
account, whose forwarding policy has already been checked. Other users reuse
their own existing SSH aliases and keys. Registration/connect must detect and
report blocked forwards. If a tunnel-only account needs extra `PermitOpen`
destinations, document the four exact loopback destinations for its administrator;
do not expand allowlists or grant shell access automatically.

| Route | Server HTTP port | Server SOCKS5 port | Initial state |
| --- | --- | --- | --- |
| US | 13128 | 13129 | Configured using the existing US subscription |
| Japan | 13138 | 13139 | Disabled until a Japanese endpoint is supplied |

The old raw 11080 relay may remain for compatibility, but new gateway clients
must not use it. Preserve the currently working HTTP service until its
replacement or companion gateway has passed isolated verification.

A root-protected server configuration holds named upstreams, enabled state,
listener ports, and references to protected credential files. A default shared
credential reference avoids duplicating a common login; per-route overrides
are supported. Updating a purchased IP or its password changes only server
configuration and restarts/reloads the affected route. Client hostnames and
ports remain stable. Credentials must not appear in process arguments, client
catalogues, ordinary logs, tests, or Git.

Use an established proxy engine for server-side SOCKS authentication injection;
do not hand-write a new SOCKS server. The implementer may choose a maintained
engine or reuse existing components after checking their capabilities. Pin and
verify any downloaded dependency, and keep runtime configuration private.

## Client behavior

Extend the existing node configuration with a backward-compatible relay mode
and an optional remote SOCKS port. Keep the existing `proxy_port` meaning for
the remote HTTP listener. Exact field names are left to the implementation.

In relay mode, one SSH connection carries two local forwards: local HTTP to
the selected server HTTP listener, and local SOCKS to the selected server
SOCKS listener. It must not start SSH dynamic forwarding for that route.
Ordinary nodes retain their current behavior.

Create distinct `iproyal-us` and `iproyal-jp` nodes, both referencing the
existing `usvpn` SSH alias and identity. Leave existing direct VM nodes
unchanged. Use the existing port allocator and collision checks, with stable
local ports per gateway node. These new names clearly identify the selected
egress and avoid changing routing beneath legacy users.

Propagate relay mode and remote ports through node parsing, saved settings,
contexts, owner descriptors, process identity checks, recovery, restart,
manual commands, diagnostics and the generated Bash profiles. Windows
PowerShell 5.1, Linux/WSL and macOS remain supported. The client remains a
standalone installed script with no new client-side dependency.

The first release uses explicit, per-user gateway registration in a dedicated
local gateway registry merged by the updated client into its node list. A
record references an existing SSH alias, route name, and the two remote
listener ports. It contains no provider endpoint or credentials. Registration
must also work with SSH identities that permit forwarding but no remote
commands; administrator-supplied non-secret route metadata is sufficient.
The implementer chooses the command spelling and serialisation format.

Do not change the existing production SSH/DNS node catalogue or its separate
`forge` publisher in this release. Do not publish relay records into the old
node cache or create matching new SSH aliases that a legacy client could
mistake for direct nodes. Old clients do not read the new registry, so the
gateway names are unavailable to them rather than falling back to SSH `-D`.
Only upgraded, explicitly registered clients participate. Existing direct
clients can coexist; this release does not force a fleet-wide migration.
Do not register an unconfigured Japan route as usable.

Migrate the operator's current direct IPRoyal Clash entry to the local US
gateway after its tunnel is connected, and remove provider credentials from
the active client configuration. Retain the user's selected country unless
they request a switch. Other machines receive the same documented opt-in
procedure; do not claim or attempt remote fleet-wide credential migration.

Connecting the gateway in the tray or through the normal proxy commands starts
the persistent background owner, including when no Claude/Codex session is
open. Clash requires that owner to be connected. If Clash starts first, this
route fails closed until the user connects it. Automatic tunnel startup at
Windows login is not added by this feature; an explicit initial connection is
part of the operator's deployment verification.

## Failures and boundaries

An unavailable or rejected upstream must fail the selected route. Do not fall
back to tinyproxy, SSH `-D`, another country, or direct internet access. Failure
of one upstream must not disable the other. Preserve operation locking, tunnel
ownership, session accounting, shared tray coordination and confirmation
before disruptive actions.

This provides proxied TCP/HTTP/HTTPS traffic, not an entire-device VPN. Reject
unsupported SOCKS commands/UDP instead of sending them directly. Existing SSH
administrators retain their existing privileges; this is routing behavior for
the updated client, not network policing of all administrator activity.

The Japan exit requires a Japanese proxy endpoint available for the user's
IPRoyal product. Hosting the gateway in the US does not prevent that exit, but
the extra US-Japan hop can add latency.

## Verification and deployment

Add meaningful tests for two simultaneous routes, credential injection,
independent upstream failure, remote DNS, and absence of direct fallback.
Client tests must cover both forwarding styles, descriptor round trips,
restart, ownership detection, port conflicts and normal-node compatibility.
Test public metadata and client configurations for provider-secret leakage.

Use local mock upstreams to exercise both countries without purchasing a
Japanese proxy. Verify the real US route's HTTP and SOCKS exit IP through SSH.
Verify Clash through the local gateway without embedding provider credentials.
Test new client paths on Windows and Bash, and regenerate/check downloadable
shell profiles. Separate previously recorded baseline failures from new ones.

Back up server and local configuration. Stage the gateway on temporary private
ports, verify it, then register and start the new US gateway worker under the
existing operation lock. Keep existing direct workers unchanged.
Keep rollback to the previous configuration ready. No Japanese production route
is enabled until its real endpoint passes authentication and exit verification.
Implementation, production cutover and publication have not yet been performed.

## Sources

- https://help.iproyal.com/en/articles/7222115-how-many-devices-can-i-simultaneously-use-with-isp-proxies
- https://help.iproyal.com/en/articles/7222587-can-i-choose-multiple-locations-in-one-order
- https://docs.cloud.google.com/compute/docs/general-purpose-machines
