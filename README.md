# MetaProd — Metabase deployment

One command on a fresh x86_64 Linux server:

```bash
git clone -b deploy/one-command-setup https://github.com/shaker-innings2/MetaProd.git
cd MetaProd
docker login                 # the Metabase image is private
sudo ./install.sh --firewall
```

That's it. The script prints the URL when Metabase is healthy.

## Options

| | |
|---|---|
| `./install.sh` | Metabase + bundled PostgreSQL (Postgres on loopback only) |
| `./install.sh --mysql-local` | use when the `labgen` MySQL runs on **this** server, so Metabase can reach it on `127.0.0.1:3306` (switches to host networking) |
| `./install.sh --firewall` | also open 3000 and close 5432 |
| `./install.sh --force-restore` | drop and reload the app database from the dump |
| `./install.sh --help` | usage |

The script is idempotent — re-running it will not overwrite `.env` and will not
re-restore a database that already has data.

## What it does

1. **Preflight** — x86_64, Docker + Compose v2, memory, disk, free ports.
2. **Repairs the dump.** The published `promotion_db_*.dump` was passed through
   CRLF conversion, which inserted 42,855 stray `\r` bytes into binary content.
   `pg_restore` **segfaults** on it (`rc=139`) on every PostgreSQL version. The
   script collapses `\r\n` back to `\n`, checks the result against a known
   SHA-256, and refuses to continue unless `pg_restore -l` can parse it.
3. **Generates `.env`** with a random 24-character Postgres password (mode 600).
4. **Pulls** `chandu8686/metabase:v1.15`.
5. **Starts PostgreSQL alone**, waits for `pg_isready`, then restores with
   `pg_restore` — not `psql -f`, since this is a custom-format `PGDMP` archive.
   Metabase must not boot first, or it migrates the empty database and the
   restore collides.
6. **Verifies** the restore (expects 138 tables, 10 users, 186 saved questions,
   10 dashboards, 2 data sources) and aborts if the data did not land.
7. **Starts Metabase**, gated on the database healthcheck, and waits for
   `/api/health`. First boot applies ~5 forward migrations
   (`v59.2026-02-17` → `v59.2026-06-01`); this is expected.

## After installing

- **Rotate the `labgen` MySQL password.** The dump stores data-source
  credentials unencrypted and was published in a public repository, so that
  password is compromised. Change it in MySQL, then update it in
  Admin → Databases → labgen.
- Reset the admin passwords restored from `core_user`; revoke rows in `api_key`.
- If MySQL is not on this server, repoint the `labgen` data source off
  `127.0.0.1`.
- Put TLS in front: `certbot --nginx -d metabase.example.com` proxying to
  `127.0.0.1:3000`, then set `MB_SITE_URL` to the HTTPS URL and
  `docker compose up -d`.

## Backups

```bash
./backup.sh                  # writes /backup/promotion_<date>.dump, keeps 14 days
```

Cron needs an explicit `PATH` or it cannot find `docker`:

```
PATH=/usr/bin:/bin:/usr/local/bin
0 2 * * * cd /opt/metabase && ./backup.sh >> /backup/backup.log 2>&1
```

Restore: `pg_restore -U search_sandbox -d promotion_db --clean --if-exists <file>`

## Upgrades

Metabase's schema migrations are **not reversible**, so an image downgrade alone
will not start against a migrated database. Always snapshot first:

```bash
./backup.sh
docker compose pull && docker compose up -d
```

Rollback = restore that backup **and** pin the old image tag, together.

## Operations

```bash
docker compose logs -f metabase
docker compose ps
docker compose down            # NEVER use -v — it deletes the volume and every dashboard
```
