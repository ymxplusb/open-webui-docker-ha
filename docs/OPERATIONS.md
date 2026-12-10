# Operations

Commands run on the named host as root, from the deployment directory (`sudo -i`, then `cd /opt/owui`), or by full
path, for example `sudo /opt/owui/owui.sh status`. `owui.sh` always uses the files next to itself.

## Day-to-day

| Task | How |
|---|---|
| Status | `./owui.sh status` (containers, `/ready`, VIP holder, backend health on an LB) |
| Logs | `./owui.sh logs db\|web\|lb` |
| Stop / start a role | `./owui.sh down <role>` / `./owui.sh up <role> [a\|b]`. `down` never deletes data |
| Change a setting | Edit `owui.env` on your workstation, copy it to every host, re-run `up` on the roles that use it (web for `OWUI_ENV_*`, lb for the edge values, db for sizing) |
| Ops relay (README 6.2) | `docker logs owui-ops-relay` on a web. Rotate its key: new key on that web, swap the line on the target, `up web a\|b` |
| New web IP | Add it to every remote allowlist your tools depend on (README 6.1) and, if used, the ops relay target's `from=` |
| Renew the TLS certificate | Replace `files/tls.crt` + `files/tls.key` on both LBs, then `up lb b` and `up lb a` |

### Data

| Volume | Holds |
|---|---|
| `owui-db_pgdata` | Postgres: users, chats, settings, embeddings |
| `owui-db_redisdata` | Redis append-only file (sessions, websocket fan-out) |
| `owui-db_garage-meta`, `owui-db_garage-data` | Uploaded files |
| `owui-web_data` (each web) | Local cache and the embedding model. Rebuildable |

Only `docker compose -f <role>/compose.yaml down -v` deletes volumes. Never run it on a deployment you want to keep.

## Upgrade Open WebUI

Open WebUI does not support two versions running against one database at the same time.

1. In `images.lock`, change `IMG_OPENWEBUI` to the new tag **and its multi-arch index digest**
   (`docker buildx imagetools inspect ghcr.io/open-webui/open-webui:vX.Y.Z` shows it). Copy the file to both webs.
2. Back up Postgres (below).
3. `./owui.sh down web` on **both** webs.
4. `./owui.sh up web a` (runs the migrations). Wait for `done`.
5. `./owui.sh up web b`.

Other images (Postgres minor, Redis, HAProxy, Garage, Alpine) are changed the same way and applied with `up` on their
role.

## Back up

Not automated by this project yet. Minimum:

```bash
# on db: database (users, chats, settings)
docker exec owui-postgres pg_dump -U postgres -Fc openwebui > /backup/openwebui-$(date +%F).dump
# uploads: copy the Garage volumes while owui-garage is stopped, or sync the bucket with any S3 client
```

Store backups off the db host, encrypted.

## Rotate a secret

1. Change the value in `owui.secrets` (and your vault), re-split with `tools/role-secrets.sh`, copy each part to its
   hosts.
2. Apply it:

| Secret | Steps |
|---|---|
| `OPENWEBUI_DB_PASSWORD` | `docker exec -it owui-postgres psql -U postgres -c "\password openwebui"` (type the new value), then `up db`, `up web a`, `up web b` |
| `REDIS_PASSWORD` | `up db`, then `up web a`, `up web b` |
| `POSTGRES_PASSWORD` | Only used when the database is first created; change it with `\password postgres` |
| `WEBUI_SECRET_KEY` | `up web a`, `up web b`. Signs everyone out |
| `OAUTH_CLIENT_SECRET` | Regenerate in Keycloak, then `up web a`, `up web b` |
| `VRRP_PASS` | `up lb b`, then `up lb a` (both LBs must match) |
| S3 key pair | Create the new key in Garage first (`docker exec owui-garage /garage key import ...`, then `bucket allow`), switch the webs (`up web a`, `up web b`), then delete the old key |

## Copy settings from another deployment

Copies the admin-panel state of a running Open WebUI into this one: connections, models (with their settings),
tools, functions, groups (without members), access grants, prompts, skills and every persistent setting. It does
**not** copy users, chats, files or knowledge.

1. On the **source** database host, with `owui.sh` and `images.lock` there and Docker access to a Postgres container
   named `owui-postgres`:
   `./owui.sh settings-export /root/owui-settings.sql`
   This writes the SQL plus `.manifest` (schema version, row counts, sha256). **It contains secrets**: provider API
   keys, tool-server keys, function valves, and an LDAP bind password if the source used LDAP. Keep it 0600, move it
   directly, delete it after the import.
2. Copy both files to the **target** db host.
3. On **both** target webs: `./owui.sh down web`.
4. On the target db host: `./owui.sh settings-import /root/owui-settings.sql`. It refuses unless both sides run the
   same Open WebUI version, the sha256 matches and no web is connected. In one transaction it replaces the settings,
   sets the URL to this deployment's `WEBUI_URL`, **turns LDAP off and blanks any copied LDAP password**, and applies
   `SETTINGS_REPLACE` (`old|new;old|new`) for other values naming the old hostname. Then it checks row counts.
5. `./owui.sh up web a`, then `./owui.sh up web b`.
6. `shred -u /root/owui-settings.sql*` on both hosts.

After an import, **the database wins** for persistent settings; `OWUI_ENV_*` values then only matter for env-only
settings (OAuth, with `ENABLE_OAUTH_PERSISTENT_CONFIG=false`).

**MCP tool servers that sign in with OAuth must be reconnected** after an import (Admin > Settings > External Tools).
Their stored OAuth data is encrypted with the source's `WEBUI_SECRET_KEY`; the web log says `Stored OAuth client data
is invalid; reconnect this tool server`. Tool servers with API keys or bearer tokens work as copied.

## Troubleshooting

- **`pgvector extension missing` on the first `up db`:** the first database start was interrupted before its setup
  script finished (for example because `db/initdb` was not readable by uid 999). Postgres never re-runs setup on a
  non-empty volume. On a **fresh** install only: fix the cause, `docker compose -f db/compose.yaml down -v` (deletes
  the database), `up db` again.
- **`garage key 'owui' exists with a different access key id`:** `owui.secrets` changed after the first `up db`. Put
  the original values back, or `docker exec owui-garage /garage key delete --yes owui` and re-run `up db` (the webs
  must get the same new values).
- **keepalived exits with `wrong node`:** `up lb a` ran on lb b's host, or `LB_INTERFACE` names the wrong NIC.
- **The VIP is on both LBs, or on neither:** VRRP between them is blocked (allow IP protocol 112 both ways), or
  `VRRP_ROUTER_ID` collides with another VRRP group on the network.
- **Keycloak sign-in fails:** check `sudo ./owui.sh logs web` for the reason. Usual causes: redirect URI mismatch, wrong
  client secret, or Keycloak's certificate not trusted (put its CA in `files/ca.crt`, then `up web a`, `up web b`).
- **Upload errors:** on db, `docker exec owui-garage /garage bucket info owui-uploads` must list key `owui` with RW;
  re-running `up db` repairs the grant.

## Design notes

- **Host networking** for every container: Postgres, Redis and Open WebUI bind the host's IP, and HAProxy binds the
  wildcard (so it can serve the VIP without kernel changes). keepalived needs the host interface to move the VIP.
- **Inputs are parsed, never executed.** `owui.sh` reads `KEY=value` lines; the containers get the same files through
  Docker's `env_file` with `format: raw`, so a value is always taken literally.
- **No secret on a command line.** Redis reads its password from a tmpfs file, Postgres from `\getenv`, and the
  Garage key is imported through its admin API with the body on stdin.
- **Restart policies replace systemd.** Every container is `restart: unless-stopped`, and web b never migrates
  (`ENABLE_DB_MIGRATIONS=false`), so the boot order doesn't matter after the first install.
- **keepalived health = HAProxy alive**, not the webs: if the database or both webs are down, both LBs are equally
  broken, and moving the VIP would only flap.
