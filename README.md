# Open WebUI HA on Docker

A highly available [Open WebUI](https://github.com/open-webui/open-webui) deployment for five plain Docker hosts:
one database host, two web hosts and two load balancers sharing a floating IP. **Everything runs in containers.** The
hosts need Docker and nothing else, and this project changes nothing on them outside Docker: no packages, firewall
rules, systemd units, mounts or kernel settings.

You fill in **two files** (`owui.env` for settings, `owui.secrets` for passwords) and put **up to three certificate
files** in `files/`. Then you run one command per host.

```
                 users
                   |
          VIP  (floating IP)              keepalived moves it between the two LBs
           /                 \
      lb a                    lb b        owui-haproxy     TLS on 443, 80 -> 443, security headers, sticky sessions
     (preferred)             (standby)    owui-keepalived  VRRP, holds the VIP
           \                 /
      web a :8080      web b :8080        open-webui       (web a also runs the database migrations)
           \                 /
                   db                     owui-postgres    Postgres 16 + pgvector   :5432
                                          owui-redis       Redis 7                  :6379
                                          owui-garage      S3 storage for uploads   :3900
```

Sign-in is through **Keycloak (OpenID Connect)**, plus one local break-glass admin account. LDAP is not used.

---

## Contents

1. [What you need](#1-what-you-need)
2. [Files to complete before you run anything](#2-files-to-complete-before-you-run-anything)
3. [Step by step](#3-step-by-step)
4. [Check that it works](#4-check-that-it-works)
5. [If something fails](#5-if-something-fails)
6. [Optional: what your tools reach](#6-optional-what-your-tools-reach)
7. [Operations, upgrades, copying settings](docs/OPERATIONS.md)

---

## 1. What you need

| | Requirement |
|---|---|
| **5 hosts** | Linux (amd64 or arm64) with **Docker Engine** and the **compose plugin 2.30 or newer**. The two LB hosts also need the **buildx** plugin. All five on the same network/VLAN, each with a static IP. On Ubuntu 24.04: `apt install docker.io docker-compose-v2 docker-buildx` |
| **Sizes** (suggested) | db: 4 vCPU / 16 GB / 60 GB. web: 4 vCPU / 8 GB / 60 GB each. lb: 1 vCPU / 1 GB / 12 GB each |
| **1 more free IP** | The VIP, on the LBs' network. That network must allow an extra IP on the LB hosts (an ordinary VLAN or bridge does; some cloud/overlay networks drop it) |
| **DNS** | One name for users (for example `chat.example.com`) pointing at the VIP |
| **TLS certificate** | For that name: certificate (with chain) + private key, PEM |
| **Keycloak** | A realm you can add a client to (section 2.4) |
| **Internet access** | ghcr.io, Docker Hub and Alpine packages (image pulls, LB build), and Hugging Face (Open WebUI downloads its embedding model on first start) |
| **A workstation** | With bash, to generate secrets and copy files to the hosts |

Firewalling is left to your platform. Recommended:

| Host | Allow in |
|---|---|
| db | 5432, 6379, 3900 from web a and web b |
| web | 8080 from lb a and lb b |
| lb | 80 and 443 from users; VRRP (IP protocol 112) between lb a and lb b; 8405 (metrics) from your Prometheus |

Postgres already refuses logins from anything but the two web hosts.

---

## 2. Files to complete before you run anything

Do this once, on your workstation, in a clone of this repository.

| File | What goes in it | Which hosts get it |
|---|---|---|
| `owui.env` | Every setting: names, IPs, VIP, sizing, Open WebUI and Keycloak settings | **All five**, identical |
| `owui.secrets` | All passwords and keys (generated for you) + the Keycloak client secret | Each host gets **only its role's part** |
| `files/ca.crt` | Your internal CA certificate (PEM). **An empty file** if Keycloak and everything Open WebUI calls use public certificates | web a, web b |
| `files/tls.crt` | The certificate for your user-facing name, with its chain (PEM) | lb a, lb b |
| `files/tls.key` | Its private key (PEM) | lb a, lb b **only** |

`owui.env`, `owui.secrets*` and everything in `files/` are git-ignored, so they never get committed.

### 2.1 `owui.env`

```bash
cp owui.env.example owui.env
```

Open it and change at least these (each line is commented in the file):

| Setting | Example | Notes |
|---|---|---|
| `DEPLOY_NAME` | `owui-prod` | Short name, used in logs |
| `PUBLIC_HOST` | `chat.example.com` | The name users type. `files/tls.crt` must cover it |
| `WEBUI_URL` | `https://chat.example.com` | Usually `https://` + `PUBLIC_HOST` |
| `DB_IP`, `WEB_A_IP`, `WEB_B_IP`, `LB_A_IP`, `LB_B_IP` | `10.0.0.10` ... | Each host's own IP. Every command checks the host really has it |
| `VIP`, `VIP_CIDR` | `10.0.0.15`, `24` | The floating IP and its prefix length |
| `VRRP_ROUTER_ID` | `56` | 1-255, **unique on that network** (ask your network team which ids are in use) |
| `CSP_FRAME_ANCESTORS` | `'self'` | Sites allowed to embed the chat in an iframe. Keep the quotes around `'self'` |
| `PG_*`, `REDIS_MAXMEMORY` | (as given) | Sized for a 16 GB db host. For an 8 GB host, halve `PG_SHARED_BUFFERS` / `PG_EFFECTIVE_CACHE_SIZE` |
| `OWUI_ENV_WEBUI_ADMIN_EMAIL` | `owui-admin@example.com` | The break-glass local admin |
| `OWUI_ENV_OLLAMA_BASE_URLS` | `http://ollama.example.com:11434` | Your model servers (`;` between several) |
| `OWUI_ENV_OPENID_PROVIDER_URL` | `https://sso.example.com/realms/main/.well-known/openid-configuration` | Your Keycloak realm |
| `OWUI_ENV_OAUTH_CLIENT_ID` | `openwebui` | The client from 2.4 |
| `OWUI_ENV_OPENID_REDIRECT_URI` | `https://chat.example.com/oauth/oidc/callback` | `WEBUI_URL` + `/oauth/oidc/callback` |
| `OWUI_ENV_OAUTH_ADMIN_ROLES`, `OWUI_ENV_OAUTH_ALLOWED_ROLES` | `OpenWebUI-Admins` ... | Keycloak group names (from the `groups` claim) that may sign in / become admin |

How the file works:

- **One setting per line, `NAME=value`.** No quotes are needed. Everything after the first `=` is the value, taken
  literally, so spaces, `$`, `;` and quotes are safe.
- **Any line `OWUI_ENV_<NAME>=value` reaches Open WebUI as `<NAME>=value`.** So you can use any
  [Open WebUI environment setting](https://docs.openwebui.com/getting-started/env-configuration) by adding a line
  here, with no other change.
- Do not set these yourself; the containers compute them: `DATABASE_URL`, `REDIS_URL`, the `S3_*` storage settings,
  `HOST`, `PORT`, `FORWARDED_ALLOW_IPS`, `ENABLE_DB_MIGRATIONS`, `SSL_CERT_FILE`. The web container refuses to start
  if one of them appears as an `OWUI_ENV_` line.

### 2.2 `owui.secrets`

```bash
bash tools/gen-secrets.sh owui.secrets     # random values for everything; file is created 0600
```

Then edit `owui.secrets` and paste one value: **`OAUTH_CLIENT_SECRET`**, the client secret from Keycloak (2.4).
Store the whole file in your password vault. You need it again to rebuild a host.

Split it per role, so each host holds only what it needs:

```bash
umask 077
for r in db web lb; do bash tools/role-secrets.sh owui.secrets $r > owui.secrets.$r; done
```

| File | Contains |
|---|---|
| `owui.secrets.db` | Postgres superuser, Open WebUI DB password, Redis password, Garage secrets, the S3 key pair |
| `owui.secrets.web` | Open WebUI DB password, Redis password, the S3 key pair, session key, admin password, Keycloak client secret |
| `owui.secrets.lb` | The VRRP password |

Do not change generated values after the first start. The database and storage keep the first ones; section 5
explains how to recover.

### 2.3 `files/`

```bash
cp /path/to/your-internal-ca.pem   files/ca.crt   # or: : > files/ca.crt   (empty = public CAs only)
cp /path/to/chat.example.com.pem   files/tls.crt  # certificate + intermediate chain
cp /path/to/chat.example.com.key   files/tls.key
```

The LB step checks that `tls.crt` covers `PUBLIC_HOST` and that `tls.key` belongs to it.

### 2.4 The Keycloak client

In your realm, create a client:

| Field | Value |
|---|---|
| Client ID | the value of `OWUI_ENV_OAUTH_CLIENT_ID` |
| Client authentication | On (confidential). Copy its secret into `OAUTH_CLIENT_SECRET` |
| Standard flow | On. Direct access grants and implicit flow: Off |
| PKCE method | S256 |
| Valid redirect URIs | `https://chat.example.com/oauth/oidc/callback` |
| Web origins / root URL | `https://chat.example.com` |
| Mappers | `upn` (user principal / email-style login) and `groups` (group membership, full path off) |

The defaults in `owui.env.example` expect the email in the `upn` claim and the groups in `groups`. Change
`OWUI_ENV_OAUTH_EMAIL_CLAIM` / `OWUI_ENV_OAUTH_ROLES_CLAIM` if yours differ.

### Checklist before step 3

- [ ] `owui.env` filled in: names, all six IPs, `VRRP_ROUTER_ID`, Keycloak URL, client id, redirect URI, groups
- [ ] `owui.secrets` generated, `OAUTH_CLIENT_SECRET` pasted, a copy stored in your vault
- [ ] `owui.secrets.db`, `owui.secrets.web`, `owui.secrets.lb` created
- [ ] `files/ca.crt` present (may be empty), `files/tls.crt` + `files/tls.key` present
- [ ] DNS name points at the VIP; Keycloak client created
- [ ] Docker + compose 2.30+ on all five hosts, buildx on the two LBs

---

## 3. Step by step

### 3.1 Copy the files to each host

Every host gets this directory **with `owui.env` and `files/`**, plus **its own** secrets file saved as
`owui.secrets`. From your workstation (`/opt/owui` is only an example location):

```bash
tar --exclude='./.git' --exclude='./owui.secrets*' -czf ../owui.tgz .

# for each host: pick its role's secrets file
scp ../owui.tgz owui.secrets.db admin@db-host:/tmp/
ssh admin@db-host 'sudo mkdir -p -m 700 /opt/owui &&
  sudo tar --no-same-owner -C /opt/owui -xzf /tmp/owui.tgz &&
  sudo install -m 0600 /tmp/owui.secrets.db /opt/owui/owui.secrets &&
  shred -u /tmp/owui.secrets.db; rm -f /tmp/owui.tgz'
```

Repeat for web a and web b (`owui.secrets.web`) and lb a and lb b (`owui.secrets.lb`). For tidiness, delete
`files/tls.key` from the db and web hosts afterwards; only the LBs need it.

`owui.secrets` must be mode 0600 and owned by the user who runs `owui.sh`, or `owui.sh` refuses to start.
Keep `/opt/owui` at mode 0700: it holds `owui.secrets` and, on the LBs, `files/tls.key`.

### 3.2 Check the inputs (optional, changes nothing)

On each host (run it by its full path: `/opt/owui` is root-only on purpose, so you cannot `cd` into it without root):

```bash
sudo /opt/owui/owui.sh check db      # or: web / lb
```

### 3.3 Start the hosts, in this order

| # | On host | Run | Done when you see |
|---|---|---|---|
| 1 | db | `sudo /opt/owui/owui.sh up db` | `db done: bucket owui-uploads writable` |
| 2 | web a | `sudo /opt/owui/owui.sh up web a` | `web a done: /ready 200` |
| 3 | web b | `sudo /opt/owui/owui.sh up web b` | `web b done: /ready 200` |
| 4 | lb a | `sudo /opt/owui/owui.sh up lb a` | `this host HOLDS the VIP` |
| 5 | lb b | `sudo /opt/owui/owui.sh up lb b` | `this host is BACKUP` |

- **Web a first.** It creates the database tables and the local admin. Web b refuses to start until web a is ready.
- **The first `up web a` is slow:** about 4 GB of image plus an embedding-model download. Allow 5-20 minutes; the
  command waits up to 20.
- **Wrong host?** If a command runs on the wrong host (say `up web b` on web a), it stops immediately, because the
  host does not have that IP.
- **Re-running is safe.** Run `up` again after changing `owui.env`; it recreates that host's containers with the
  new values. Data lives in Docker volumes that `up` and `down` never delete.

### 3.4 First sign-in

Browse to `https://chat.example.com`:

- **Continue with Keycloak:** a member of an allowed group signs in. Users in `OAUTH_ADMIN_ROLES` become admins.
- **Local admin:** `OWUI_ENV_WEBUI_ADMIN_EMAIL` with the `WEBUI_ADMIN_PASSWORD` from `owui.secrets`. Keep it for
  emergencies.

Coming from another Open WebUI deployment? You can copy all its admin settings (connections, models, tools,
functions, groups, access grants) in one step; see [docs/OPERATIONS.md](docs/OPERATIONS.md#copy-settings-from-another-deployment).

---

## 4. Check that it works

From any machine:

```bash
curl -sI http://chat.example.com | head -1                                  # 301 (redirect to https)
curl -s -o /dev/null -w '%{http_code}\n' https://chat.example.com/ready     # 200
curl -sI https://chat.example.com | grep -iE 'strict-transport|content-security|x-content-type'
```

On any host, `sudo /opt/owui/owui.sh status` shows that host's containers, whether it holds the VIP, and on an LB both
webs' health (`UP`/`DOWN`).

Failover drills (all safe to run):

| Drill | Expect |
|---|---|
| `sudo /opt/owui/owui.sh down web` on web a | Chats keep working on web b; the LB shows web-a DOWN. `up web a` to restore |
| `sudo docker stop owui-haproxy` on lb a | The VIP moves to lb b within a few seconds. `docker start owui-haproxy` and it moves back |
| Reboot any host | All its containers start again by themselves |
| Upload a file, open it again after a reload | Works whichever web serves you (files live in Garage on the db host) |

---

## 5. If something fails

Every `owui.sh` error names the file or value at fault. The common ones:

| Message | Fix |
|---|---|
| `owui.secrets must be mode 0600` / `must be owned by` | `sudo chown root:root owui.secrets && sudo chmod 600 owui.secrets` (or your docker user) |
| `missing value X` | Add `X` to `owui.env` (or to that role's secrets file) |
| `this host does not have 10.0.0.x - wrong host?` | You ran another host's role here, or an IP in `owui.env` is wrong |
| `files/ca.crt missing` | Put your CA there, or create an empty file (`: > files/ca.crt`) |
| `tls.crt does not cover chat.example.com` / `tls.key does not belong` | Wrong certificate or key in `files/` |
| `docker compose ... < 2.30` / `buildx plugin missing` | Update Docker / install `docker-buildx` (LBs) |
| `web a ... is not ready` (on web b) | Finish `up web a` first; check `sudo /opt/owui/owui.sh logs web` on web a |
| `pgvector extension missing` | The first database start was interrupted. See [docs/OPERATIONS.md](docs/OPERATIONS.md#troubleshooting) |
| `garage key 'owui' exists with a different access key id` | `owui.secrets` changed after the first start. Restore the original values from your vault |
| `owui-keepalived is not running cleanly` | It prints keepalived's reason: usually `VRRP_PASS` format or the wrong node letter |
| Keycloak button errors | Check the redirect URI, client secret and `files/ca.crt` (Keycloak's certificate must be trusted); `sudo /opt/owui/owui.sh logs web` |

Logs: `sudo /opt/owui/owui.sh logs db|web|lb`.

---

## 6. Optional: what your tools reach

Open WebUI tools and tool servers run **from the web hosts**. Anything they call sees web a's and web b's IP
addresses. None of this is needed for chat; set it up when your tools need it.

### 6.1 Remote services that allowlist callers

If a tool server, MCP endpoint or API only accepts known source addresses, add **both** `WEB_A_IP` and `WEB_B_IP`
there. Otherwise the tool works on one web and fails on the other, depending on which web serves the chat. A refusal
usually shows as HTTP 403 in `sudo /opt/owui/owui.sh logs web`.

### 6.2 Ops relay: an SSH-backed admin tool

Some admin tools talk to a local Unix socket (`/app/backend/data/ops-socket/broker.sock` inside open-webui) instead of
holding SSH keys themselves. Set `OPS_RELAY_TARGET=user@host` in `owui.env` and every web runs a small extra container,
`owui-ops-relay`. It turns each socket connection into one `ssh -T user@host`, with no forwarding, a pinned host key
and a 90-second limit. The tool only reaches **what the target account's forced command allows**.

On **each web host** (its own key; the private key never leaves the host):

```bash
sudo ssh-keygen -t ecdsa -b 384 -N '' -C owui-ops-relay@web-a -f /opt/owui/files/ops-relay.key
sudo cat /opt/owui/files/ops-relay.key.pub          # goes to the target, below
sudo rm /opt/owui/files/ops-relay.key.pub
ssh-keyscan -t ecdsa,ed25519 ops.example.internal | sudo tee /opt/owui/files/ops-relay.known_hosts
# compare those host keys with the target's real keys (ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub there)
```

On the **target**, give the account one line per web in its `authorized_keys`, locked to that web's address and to the
program that answers requests:

```
restrict,from="WEB_A_IP",command="/path/to/your-broker-program" ecdsa-sha2-nistp384 AAAA... owui-ops-relay@web-a
```

Then `sudo /opt/owui/owui.sh up web a` and `up web b`. They finish with
`ops relay running: /app/backend/data/ops-socket/broker.sock -> user@host`. To turn it off, remove `OPS_RELAY_TARGET`
and run `up` again; the relay container is removed.

### 6.3 Read-only reference files

Tools that read local files (for example sample JARs to inspect) can use `files/samples/` on each web. It is mounted
**read-only** at `SAMPLES_PATH` (default `/app/backend/data/samples`). Set `SAMPLES_PATH` to the path your tools expect,
copy the same files to both webs, and run `up web a`, `up web b`.

---

## Repository layout

```
owui.sh                 the only command you run
owui.env.example        settings template      -> owui.env
owui.secrets.example    secrets reference      -> owui.secrets (made by tools/gen-secrets.sh)
images.lock             container images, pinned by digest
files/                  ca.crt, tls.crt, tls.key, optional ops-relay.* + samples/ (yours; git-ignored)
db/  web/  lb/          the compose file + container startup scripts for each role (web/ops-relay: optional relay)
tools/                  gen-secrets.sh, role-secrets.sh
docs/OPERATIONS.md      settings copy, upgrades, rotation, backups, troubleshooting
```

## License

MIT, see [LICENSE](LICENSE). This project only deploys the components; Open WebUI, Postgres, Redis, Garage,
HAProxy and keepalived keep their own licences (Garage is AGPL-3.0, used unmodified as a container image).
