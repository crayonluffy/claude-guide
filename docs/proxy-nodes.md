# Several servers (nodes)

JP / SG / US, several VMs for each region, and several Chrome profiles.

From **2.1**, the profile can use more than one VM. The list of VMs is the **node list**. It comes from one of three sources:

| Source | Who can read the list | Command to select it |
|---|---|---|
| 🔒 **One of your VMs, over SSH** (2.3+, **recommended**) | Only persons who can log in to that VM | `proxy-nodes --from jpvpn` (Windows: `-from jpvpn`) |
| 🌐 The **public DNS** of your company (2.2+) | All persons who know the name | `proxy-nodes --domain example.com` (Windows: `-domain`) |
| The `nodes.json` of this guide (default) | All persons. Thus it is **empty**. | `proxy-nodes --from ''` |

**Why SSH is recommended:** DNS is public. A public list of your proxy VMs makes them easy to find and to block. Over SSH, your key gives access to the list, the list goes through the encrypted connection, and **you select the VM that gives the list**. If that VM is removed, type `proxy-nodes --from sgvpn` to use a different VM. If your VM does not answer, `proxy-nodes --refresh` asks the other VMs in your list (your setting does not change). For the admin part, refer to [For admins](admin-nodes.md#the-private-list-over-ssh-recommended) and [forge `proxynodes-manager`](https://github.com/crayonluffy/forge/tree/main/proxynodes-manager).

The commands are the same for all sources:

| To do this | Type |
|-----------|---------|
| See the nodes, and the node that you use | `proxy-nodes` |
| Send **Claude or Codex in this terminal** through a different VM | `cc --node sg` / `cx --node sg` (other terminals do not change) |
| Make a different VM the **default** for all new terminals | `proxy-nodes use sg` |
| Stop the tunnel of **one node** (the other nodes continue) | `cc-stop sg` |
| Use a VM that is **only an alias** in `~/.ssh/config` (not in the node list) | `cc --node devbox` (any command above works with the alias) |
| Open a **Chrome window** through a specific VM, without a change to `cc`, and with more VMs open at the same time | `chrome-proxy sg` |
| Open a **different Chrome profile** (different logins) through the **same** VM | `chrome-proxy jp --profile work` (Windows: `-profile work`) |
| See the Chrome profiles | `chrome-proxy --list` |
| Get the node list (privately) from one of your VMs | `proxy-nodes --from jpvpn` (Windows: `-from jpvpn`). Use a VM that gives the list. |

If you use only one node, nothing changes: `cc`, `cx` and `chrome-proxy` work as before.

> **Your profile is older than 2.3?** Type `proxy-update` (your settings stay). Then type `proxy-nodes --from <your VM alias>` one time. The setup wizard does this for you when it installs the profile and your VM gives the list.

---

## How it works

![How nodes work: cc, cx and a plain chrome-proxy share the main tunnel (-L 8080 + -D 1080) to the active node jpvpn; chrome-proxy jp2 uses the own tunnel of jpvpn2 (SOCKS :1183), a second VM in Japan, and its Chrome profiles Default and work share that tunnel; chrome-proxy us opens :1182 to usvpn. The node list comes from DNS TXT _claude-proxy.example.com or the guide nodes.json.](assets/nodes-flow.svg)

- A **node** is one VM. The profile connects to it through an alias in `~/.ssh/config` (`jpvpn`, `jpvpn2`, `sgvpn`, …). This is the same type of alias that the setup wizard made for your first server. All nodes use the **same SSH key and username**. When `proxy-nodes --refresh` writes a new alias, it copies `IdentityFile` and `User` from your current alias.
- **More VMs in one region** are more nodes: `jp`, `jp2`, `jp3` (aliases `jpvpn`, `jpvpn2`, `jpvpn3`). Each one has its own IP address. `proxy-nodes` shows them in groups by region.
- The **active node** (the default node) is the node that `cc`, `cx` and a plain `chrome-proxy` use. It is `SSH_HOST` in your settings file. `proxy-nodes use <name>` changes it. If the tunnel is up, `proxy-nodes use` restarts the tunnel on the new node. If a `cc` or `cx` session uses the default node, `proxy-nodes use` refuses, because the session would move to the new node. Use `cc --node <name>` for one terminal, or `proxy-nodes use <name> --force`.
- Each node you **name** has its **own tunnel** (2.10+; since 2.13.0 also when that node is the default, so `cc --node jp` and `chrome-proxy jp` keep the same ports when you change the default node). Only a plain `cc`, `cx` or `chrome-proxy` uses the main tunnel. The node tunnel has two fixed ports: an HTTP port for Claude and Codex (`NODE_HTTP_BASE` + the **slot** of the node: `8180`, `8181`, …) and a SOCKS port for Chrome (`NODE_SOCKS_BASE` + slot: `1180`, `1181`, …). The admin gives each node a fixed slot; `NODE_PORTS` can override the ports of one node (below). This tunnel repairs itself, the same as the main tunnel. `cc --node sg`, `cx --node sg` and `chrome-proxy sg` all use the tunnel of `sg`. The main tunnel does not change.
- `cc --node sg` changes only **this terminal**. Claude gets the proxy of `sg` through `--settings` (Claude reads its `settings.json` first, and the kill switch keeps the default node there). Codex gets it in its environment. Your shell, the default node and the other terminals do not change.
- Chrome opens with **its own data folder** for each node (`…-jp`, `…-jp2`, …). Thus a JP window and an SG window can be open at the same time. (Chrome ignores a different `--proxy-server` for a data folder that is already open. Thus each node needs its own folder.)
- **Chrome profiles** are *in* the data folder of a node. `chrome-proxy jp --profile work` opens the profile `work` in `…-jp` (and makes it if necessary). All profiles of `jp` use the tunnel and the IP address of `jp`, but each profile has its own logins, cookies, history and extensions. Profiles that you add from the profile menu of Chrome (*Profile 1*, …) work the same way. `chrome-proxy --list` shows all of them. For a profile on a **different IP address**, put it on a different VM: `chrome-proxy jp2 --profile work`.
- `cc-stop` stops all tunnels: the main tunnel **and** the Chrome tunnel of each node. `proxy-status` shows all of them.

---

## Commands

```bash
proxy-nodes                        # the list: * shows the active node, and which tunnels are up
proxy-nodes --refresh              # get the list again + make the missing ssh aliases              (Windows: -refresh)
proxy-nodes --from jpvpn           # from now on, get the list privately from VM jpvpn over SSH      (Windows: -from jpvpn)
proxy-nodes --from sgvpn           # ...or from a different VM that gives the list (for example, the old VM is removed)
proxy-nodes --domain example.com   # ...or from the PUBLIC DNS of example.com                       (Windows: -domain)
proxy-nodes --from ''              # use the (empty) list of this guide again
# The profile saves a new source only when it answers; --force (-force) saves it anyway. Only one source at a time:
# --from removes --domain, and --domain removes --from. The two spellings work on all systems (--from / -from, ...).

proxy-nodes use                         # show the active node
proxy-nodes use jp2                     # make jp2 the default (saved; restarts the tunnel; refuses while sessions use it - --force)
cc --node jp2                      # Claude through jp2 in THIS terminal only   (also cx --node, proxy-up --node)
tunnel-start jp2                   # start only the tunnel of jp2; tunnel-stop jp2 / proxy-restart jp2 work the same way
cc-stop jp2                        # stop only the tunnel of jp2; refuses while a session uses it - --force
cc --node devbox                   # a plain ssh alias, not in the node list, works too (its own fixed ports)

chrome-proxy                       # Chrome through the ACTIVE node (main tunnel; the profile starts it if necessary)
chrome-proxy jp2                   # Chrome through the tunnel of jp2, with its own data folder (no change to the main tunnel)
chrome-proxy jp --profile work     # ...as the Chrome profile 'work' (made at the first use)   (Windows: -profile work, or -p work)
chrome-proxy us -p shop https://x  # ...and open a URL there (all other arguments go to Chrome)
chrome-proxy --list                    # the profiles of all nodes (chrome-proxy --list jp: only the profiles of jp)
```

The output of `proxy-nodes` looks like this:

```
=== Proxy nodes (catalogue: ~/.claude-proxy.nodes.json, from ssh:jpvpn, updated 2026-09-17) ===

  * jp    jpvpn    Japan       jpvpn.example.com              ACTIVE - cc/cx tunnel UP (127.0.0.1:8080 / :1080)
    jp2   jpvpn2   Japan       jpvpn2.example.com             Chrome tunnel UP (:1183)
    sg    sgvpn    Singapore   sgvpn.example.com
    us    usvpn    US          <not provisioned>
```

The output of `chrome-proxy --list` looks like this:

```
=== Chrome profiles per node (data dirs: ~/.chrome-proxy-profile-<node>) ===

  jp (jpvpn)  (Chrome open)
      Default              "Person 1"
      work                 "Work"

  jp2 (jpvpn2)
      Default              "Person 1"
```

`<not provisioned>` means that the admin added the node to the list, but did not give it an address. You cannot use the node until the admin adds the address. If you have an `ssh` alias for that node, the list shows its address, with `(your alias)`.

**Use more nodes at the same time:** type `cc --node sg` in one terminal and `cc` in a different terminal. Each node has its own tunnel. If one tunnel stops, the other tunnels continue. To stop one node, type `cc-stop sg`. `cc-stop` without a node stops all tunnels.

**Plain ssh aliases (2.11+):** a VM that is only an alias in `~/.ssh/config` (for example `devbox`) can also be a node. Type `cc --node devbox`. The profile gives the alias a fixed slot from 100 up (ports `8280` / `1280`, then `8281` / `1281` …). It saves the slot in `~/.claude-proxy.local-nodes`, so the ports stay the same. The profile assumes that the VM runs tinyproxy on the same port as the default node. If the node list contains the same name, the node list wins.

**Change the default node:** `proxy-nodes use sg` restarts the main tunnel on the *same* local port. It refuses while a `cc` or `cx` session uses the default node. (`--force` changes it anyway. Then a `claude` that runs sees a short interruption and continues on the new node.) Other terminals use the old node until they load the profile again (`source ~/.claude-proxy.sh`, or a new window).

**Profile names:** use letters, digits, spaces, `.`, `_` and `-`. `default` is the first profile of Chrome (`Default`). To delete a profile, use the profile menu of Chrome. Or close Chrome and delete the profile folder in the data folder of the node.

---

## Gateway nodes (a paid proxy behind your own server)

From **2.14**, a node can be a **gateway**. A gateway is a proxy that the administrator runs on a server that you already reach with SSH. It sends the traffic on through a paid proxy address (for example from IPRoyal). The websites see that address, not the address of the server.

- The login for the paid proxy stays on the server. Your computer needs only the SSH alias and the key that you have.
- One server can have several gateways, for example one US address and one Japan address. Each gateway is a node with its own name, its own local ports and its own tunnel.
- If the gateway or the paid proxy does not answer, the requests fail. They do not go out a different way.

The administrator gives you four values: a name, the SSH alias of the server, and the two ports of the gateway on the server (HTTP, then SOCKS). Register the gateway one time:

```bash
proxy-nodes gateway add iproyal-us usvpn 13128 13129
```

Then use it as any node:

| To do this | Type |
|-----------|---------|
| Send Claude or Codex in this terminal through the gateway | `cc --node iproyal-us` / `cx --node iproyal-us` |
| Open a Chrome window through the gateway | `chrome-proxy iproyal-us` |
| Start only its tunnel (for a different program, for example Clash) | `tunnel-start iproyal-us` |
| Make the gateway the default for all new terminals | `proxy-nodes use iproyal-us` |
| See your gateways | `proxy-nodes gateway list` |
| Remove a gateway | `proxy-nodes gateway remove iproyal-us` |

The commands are the same on Windows, macOS, Linux and WSL.

- **The name** is yours to select. It cannot be `main`, the name of a node, or an alias in `~/.ssh/config`. The SSH alias must be in `~/.ssh/config` already: the profile does not make it and does not change it.
- **Registration is local.** It writes one line to `~/.claude-proxy.gateways` and makes no SSH connection. The file contains the name, the alias and the two ports. It does not contain the address or the login of the paid proxy.
- **The local ports** are different from the ports on the server. `proxy-status` shows them when the tunnel is up, and `proxy-config` shows the plan. To give a gateway a specific pair, use `NODE_PORTS` in `proxy-config edit`.
- **A different program** (Clash, a browser extension) can use the local SOCKS port of the gateway without a user name or a password. Start the tunnel first with `tunnel-start iproyal-us`. The tunnel does not start when you log in to the computer.
- **You cannot remove** a gateway while its tunnel runs or while it is the default. Stop it with `tunnel-stop iproyal-us`, or select a different default with `proxy-nodes use <node>`.
- The ordinary node of the same server (`us`, alias `usvpn`) continues to work as before. `cc --node us` goes out from the address of the server.

For the administrator: [`scripts/gateway`](https://github.com/crayonluffy/claude-guide/blob/main/scripts/gateway) contains the server part and its instructions.

## Settings for nodes

| macOS / Linux key | Windows key | Default | Meaning |
|---|---|---|---|
| `CLAUDE_SSH_HOST` | `SSH_HOST` | `jpvpn` | The alias of the active node. `proxy-nodes use` changes it. |
| `CLAUDE_NODES_FROM` | `NODES_FROM` | *(empty)* | The VM (ssh alias) that gives the node list over SSH. `proxy-nodes --from` sets it. |
| `CLAUDE_PROXY_DOMAIN` | `PROXY_DOMAIN` | *(empty)* | Get the list from the public DNS of this domain. `proxy-nodes --domain` sets it. |
| `CLAUDE_NODE_HTTP_BASE` | `NODE_HTTP_BASE` | `8180` | The first HTTP port for the node tunnels (Claude and Codex with `--node`). A node uses this number + its slot. Change it if a different program uses ports `8180`–`8199`. |
| `CLAUDE_NODE_SOCKS_BASE` | `NODE_SOCKS_BASE` | `1180` | The first SOCKS port for the node tunnels (Chrome). A node uses this number + its slot. Change it if a different program uses ports `1180`–`1199`. |
| `CLAUDE_NODE_PORTS` | `NODE_PORTS` | *(base + slot)* | Ports for single nodes, when base + slot does not suit you. macOS / Linux: one line per node, `node HTTP SOCKS` (`CLAUDE_NODE_PORTS='sg 9181 9281'`). Windows: `NODE_PORTS = @{ 'sg' = @{ HTTP_PORT = 9181; SOCKS_PORT = 9281 } }`. `proxy-config edit` lists every known node with its saved and running ports and marks ports that another program or account uses. A running node tunnel keeps its ports until `proxy-restart <node>`. |
| `CLAUDE_CHROME_BIN` | `CHROME_EXE` | *(auto)* | Set it only if Chrome is not in the usual location (Windows also looks in `%LOCALAPPDATA%`). |
| `CLAUDE_PROXY_NODES` *(environment only)* | — | `~/.claude-proxy.nodes.json` | The location of the saved catalogue. |

Chrome data folders: `~/.chrome-proxy-profile-<node>` (macOS), `~/.config/google-chrome-vpn-<node>` (Linux), `C:\ChromeVPNProfile-<node>` (Windows), `C:\wsl-proxy-profile-<node>` (WSL). After an upgrade from 2.0, the first `chrome-proxy` renames the old folder to the folder of the active node. Thus your logins stay.

### Chrome opens `http://sg/` or reports `ERR_SOCKS_CONNECTION_FAILED`

`sg` is a node name, not a website. If Chrome opens `http://sg/`, the `chrome-proxy` command gave the name to Chrome as a URL. It did not select the SG node. Two causes are possible: an old version of the command is still loaded in that PowerShell window, or the catalogue in that window does not contain the node. `proxy-nodes -refresh` updates the catalogue. It does not update the command.

On Windows, update and load the profile again in the window that has the problem:

```powershell
proxy-update
. "$HOME\.claude-proxy.ps1"
proxy-nodes -from jpvpn    # use your JP SSH alias
chrome-proxy sg -profile sg https://www.google.com/
```

Make sure that the `[Launch]` line shows `sg`, uses `C:\ChromeVPNProfile-sg`, and usually shows the SOCKS port `1181` (base `1180` + SG slot `1`). If SG is the active node, it can use the main tunnel on port `1080`. Before you try again, close the Chrome windows of that node. A Chrome data folder that is already open keeps its old proxy settings.

If the problem continues, examine the SSH target and the forward from the computer:

```powershell
ssh -G sgvpn | Select-String '^(hostname|user|port|identityfile) '
ssh -N -D 127.0.0.1:1281 -o ExitOnForwardFailure=yes sgvpn
# Keep that terminal open. In a different terminal:
curl.exe --socks5-hostname 127.0.0.1:1281 https://www.cloudflare.com/cdn-cgi/trace
```

The trace must show the IP address of SG.

- `Permission denied`: the SSH username or the key is incorrect.
- A timeout: the network or a firewall blocks the access.
- A good trace, but the browser fails: the problem is the local command, the port, or a Chrome process that is already open.

The commands refuse unknown node names. They do not open them as websites. If a single word is a website, use a full URL, for example `http://localhost/`.

---

## No profile? The manual equivalent

Start one more `ssh` for each VM, with SOCKS only, each on its own port. Then start Chrome with a *different* `--user-data-dir` for each VM. For a different profile in it, add `--profile-directory=<name>`:

```bash
ssh sgvpn  -N -C -D 1181        # terminal A (keep it open)
ssh jpvpn2 -N -C -D 1183        # terminal B (keep it open)

# macOS - one Chrome for each VM, each with its own data folder
open -n -a "Google Chrome" --args --proxy-server="socks5://127.0.0.1:1181" \
    --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1" --user-data-dir="$HOME/.chrome-proxy-profile-sg" --no-first-run
open -n -a "Google Chrome" --args --proxy-server="socks5://127.0.0.1:1183" \
    --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1" --user-data-dir="$HOME/.chrome-proxy-profile-jp2" \
    --profile-directory=work --no-first-run
```

To move **Claude and Codex** to a different VM without the profile, open the [manual step 1 tunnel](proxy-manual.md) to the other alias (`ssh jpvpn2 -N -C -L 8080:127.0.0.1:8888 -D 1080`). The settings of step 2 stay the same.

---

For admins: how to publish the node list is on [Node lists (for admins)](admin-nodes.md).
