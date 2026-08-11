# deploy-web — the deploy.sh menu, in a browser

`deploy-web.sh` serves the existing `deploy.sh` tool in a web browser using
[**ttyd**](https://github.com/tsl0922/ttyd) (a terminal-over-HTTP/WebSocket, rendered with xterm.js).

**Nothing in `deploy.sh` changes.** Everything works exactly as in a terminal — menus, colours, hidden
password prompts, the live dashboard, and `docker exec -it` container shells. This is the lowest-effort
way to get remote/browser access to the tool.

---

## 1. Install ttyd (once, on the host that runs deploy.sh)

| Platform | Command |
|---|---|
| Debian / Ubuntu | `sudo apt-get update && sudo apt-get install -y ttyd` |
| RHEL / CentOS | `sudo yum install -y epel-release && sudo yum install -y ttyd` |
| Any Linux (static) | Download a binary from <https://github.com/tsl0922/ttyd/releases> (e.g. `ttyd.x86_64`), `chmod +x`, move to `/usr/local/bin/ttyd` |
| Windows | Run this under **WSL** and install ttyd there. Git Bash has no native ttyd. `deploy.sh` already handles Windows paths via `cygpath`, so a WSL/Git-Bash mix works. |

Verify: `ttyd --version`.

---

## 2. Run it

`deploy-web.sh` lives next to `deploy.sh` and launches it from that directory (so relative paths like
`./connectivity-targets.conf` and compose auto-discovery resolve).

```bash
chmod +x deploy-web.sh      # first time only
./deploy-web.sh
```

Stop the server with **Ctrl+C** in the terminal where you launched it. Selecting **menu option `0`** in
the browser ends the deploy.sh process and closes the session — it never drops you to a raw host shell.

### Configuration (environment variables)

| Var | Default | Purpose |
|---|---|---|
| `WEB_BIND` | `127.0.0.1` | Interface to bind. Loopback = not reachable off-host. |
| `WEB_PORT` | `7681` | Listen port. |
| `WEB_USER` / `WEB_PASS` | *(unset)* | Basic-auth credentials. **Required** when `WEB_BIND` is not loopback. |
| `WEB_TLS_CERT` / `WEB_TLS_KEY` | *(unset)* | Enable built-in TLS (set both). |
| `WEB_TARGET` | `./deploy.sh` | Script to serve (rarely changed). |

---

## 3. Choose an exposure mode

### A. Default — localhost + SSH tunnel (safest; recommended)
Nothing is opened on the network. Run the server, then tunnel from your machine:

```bash
# on the host:
./deploy-web.sh
# on your laptop:
ssh -L 7681:localhost:7681 <user>@<this-host>
# then open:  http://localhost:7681
```

### B. LAN + basic auth
Reachable from the internal network; **credentials are mandatory** (the script refuses to start off-loopback without them). Plain HTTP — use only on a trusted network / VPN.

```bash
WEB_BIND=<this-host-ip> WEB_USER=admin WEB_PASS='StrongPass123' ./deploy-web.sh
# open:  http://<this-host-ip>:7681   (login: admin / StrongPass123)
```

### C. TLS + basic auth
Encrypted, with auth. Either use ttyd's built-in TLS:

```bash
WEB_BIND=<ip> WEB_USER=admin WEB_PASS='...' \
  WEB_TLS_CERT=/etc/ssl/deploy/domain.crt \
  WEB_TLS_KEY=/etc/ssl/deploy/domain.key \
  ./deploy-web.sh
# open:  https://<ip>:7681
```

…or keep ttyd on loopback and terminate TLS at **nginx** in front of it:

```nginx
# /etc/nginx/conf.d/deploy-web.conf  (TLS + auth handled by nginx; ttyd stays on 127.0.0.1)
location /deploy/ {
    auth_basic           "P9 eKYC Deploy";
    auth_basic_user_file /etc/nginx/.htpasswd;   # htpasswd -c /etc/nginx/.htpasswd admin
    proxy_pass           http://127.0.0.1:7681/;
    proxy_http_version   1.1;
    proxy_set_header     Upgrade    $http_upgrade;   # required for the WebSocket
    proxy_set_header     Connection "upgrade";
    proxy_read_timeout   86400s;                     # keep long-lived sessions open
}
```

---

## 4. Security notes (please read)

- A browser terminal grants **full interactive control of docker, ssh, and any secrets this host can
  reach**, running **as the user that launched `deploy-web.sh`**. Treat access to this URL as equivalent
  to shell access on the host.
- The script **fails closed**: binding to anything other than loopback without `WEB_USER`/`WEB_PASS` is
  refused.
- Prefer the SSH-tunnel workflow (mode A). If you must expose it, use auth **and** TLS (mode C) and keep
  it behind a VPN / internal network only.
- Consider running it as a **dedicated, least-privilege user** that only has the docker/ssh access it
  needs.
- Passwords you type into deploy.sh (Docker Hub / registry / SFTP) are still prompted in-terminal and are
  **never written to disk** — unchanged behaviour.
- `-m 1` limits ttyd to a single connected client, so two browsers can't drive the same TTY at once.

---

## 5. Always-on (optional)

To keep the UI up after reboot on a Linux host, see **`deploy-web.service`** (a systemd unit template).
Only enable it with auth + TLS configured — an always-on terminal is a standing exposure.
