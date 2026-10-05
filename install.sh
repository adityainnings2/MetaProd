#!/usr/bin/env bash
#
# Metabase one-command production setup.
#
#   sudo ./install.sh                 # standard: Metabase + bundled Postgres
#   sudo ./install.sh --mysql-local   # when the labgen MySQL runs on THIS server
#   sudo ./install.sh --firewall      # also apply firewall rules (open 3000, close 5432)
#   ./install.sh --help
#
set -euo pipefail

# ---- facts verified against the published artifact -------------------------
DUMP_SRC="promotion_db_20260312_051445.dump"
DUMP_FIXED="repaired.dump"
SHA_CORRUPT="89d41b16135ac9c6080b4f7c248305e55741c3e8d225552a5799f7c49b1ca2b9"
SHA_REPAIRED="e0c084e752043b82090b2c0c920046bf8e9f466690fd29d328855bd7c8f1246e"
EXPECT_CARDS=186
IMAGE_DEFAULT="chandu8686/metabase:v1.15"

MYSQL_LOCAL=0; DO_FIREWALL=0; FORCE_RESTORE=0
for a in "$@"; do case "$a" in
  --mysql-local)   MYSQL_LOCAL=1 ;;
  --firewall)      DO_FIREWALL=1 ;;
  --force-restore) FORCE_RESTORE=1 ;;
  -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $a (try --help)" >&2; exit 2 ;;
esac; done

C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_B=$'\033[1m'; C_0=$'\033[0m'
step()  { printf '\n%s==> %s%s\n' "$C_B" "$*" "$C_0"; }
ok()    { printf '    %s[ ok ]%s %s\n'   "$C_OK"   "$C_0" "$*"; }
warn()  { printf '    %s[warn]%s %s\n'   "$C_WARN" "$C_0" "$*"; }
die()   { printf '\n    %s[fail]%s %s\n\n' "$C_ERR" "$C_0" "$*"; exit 1; }

cd "$(dirname "$(readlink -f "$0")")"
COMPOSE_FILE="docker-compose.yaml"
[ "$MYSQL_LOCAL" = 1 ] && COMPOSE_FILE="docker-compose.host.yaml"
# COMPOSE_EXTRA lets a site layer an override file (resource limits, extra
# services) without editing the tracked compose file.
dc() { docker compose -f "$COMPOSE_FILE" ${COMPOSE_EXTRA:+-f "$COMPOSE_EXTRA"} "$@"; }

# ---------------------------------------------------------------- preflight
step "Preflight"

ARCH="$(uname -m)"
if [ "$ARCH" != "x86_64" ]; then
  if [ "${FORCE_ARCH:-0}" = 1 ]; then
    warn "arch is $ARCH, not x86_64 — continuing because FORCE_ARCH=1 (emulated, slow)"
  else
    die "$IMAGE_DEFAULT publishes linux/amd64 only; this host is $ARCH.
         Deploy on an x86_64 server, or re-run with FORCE_ARCH=1 to use emulation."
  fi
else
  ok "architecture x86_64"
fi

command -v docker >/dev/null || die "docker not installed. Install it with:
         curl -fsSL https://get.docker.com | sudo sh && sudo systemctl enable --now docker"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is missing (need Compose v2)"
docker info >/dev/null 2>&1 || die "cannot talk to the docker daemon. Is it running, and is your user in the 'docker' group?"
ok "docker $(docker version --format '{{.Server.Version}}') with compose v2"

MEM_GB=$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null || echo 0)
[ "$MEM_GB" -ge 8 ] 2>/dev/null && ok "memory ${MEM_GB} GB" || warn "memory ${MEM_GB} GB — 8 GB is the minimum, 16 GB recommended"

DISK_TARGET=/var/lib/docker; [ -d "$DISK_TARGET" ] || DISK_TARGET=/
DISK_GB=$(df -BG --output=avail "$DISK_TARGET" 2>/dev/null | tail -1 | tr -dc '0-9' || echo 0)
[ "${DISK_GB:-0}" -ge 20 ] 2>/dev/null && ok "disk ${DISK_GB} GB free on $DISK_TARGET" || warn "only ${DISK_GB:-?} GB free on $DISK_TARGET — 20 GB recommended"

for p in 3000 5432; do
  if ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$p\$"; then
    docker ps --format '{{.Names}} {{.Ports}}' | grep -q "metabase" \
      && warn "port $p in use by an existing metabase container (will be reused)" \
      || die "port $p is already in use by something else. Free it and re-run."
  else
    ok "port $p free"
  fi
done

# ----------------------------------------------------------- repair the dump
step "Preparing the database dump"
# The published dump was passed through CRLF conversion, which inserted 42,855
# stray \r bytes into binary content and makes pg_restore segfault (rc=139).
# Collapsing \r\n back to \n restores the original archive exactly.
[ -f "$DUMP_SRC" ] || die "$DUMP_SRC not found. Run this script from inside the cloned repo."

if [ -f "$DUMP_FIXED" ] && [ "$(sha256sum "$DUMP_FIXED" | cut -d' ' -f1)" = "$SHA_REPAIRED" ]; then
  ok "$DUMP_FIXED already present and verified"
else
  GOT_SRC="$(sha256sum "$DUMP_SRC" | cut -d' ' -f1)"
  if [ "$GOT_SRC" = "$SHA_CORRUPT" ]; then
    ok "source dump matches the known published checksum"
  elif [ "$GOT_SRC" = "$SHA_REPAIRED" ]; then
    ok "source dump is already repaired"; cp -f "$DUMP_SRC" "$DUMP_FIXED"
  else
    warn "source dump checksum is unrecognised ($GOT_SRC) — attempting repair anyway"
  fi
  if [ ! -f "$DUMP_FIXED" ]; then
    command -v python3 >/dev/null || die "python3 is required to repair the dump"
    python3 -c "
import sys
src,dst=sys.argv[1],sys.argv[2]
d=open(src,'rb').read()
f=d.replace(b'\r\n',b'\n')
open(dst,'wb').write(f)
print('    stripped %d inserted byte(s)' % (len(d)-len(f)))" "$DUMP_SRC" "$DUMP_FIXED"
  fi
  GOT="$(sha256sum "$DUMP_FIXED" | cut -d' ' -f1)"
  [ "$GOT" = "$SHA_REPAIRED" ] && ok "repaired dump checksum verified" \
    || warn "repaired checksum $GOT differs from the reference — continuing, the parse check below is authoritative"
fi

# authoritative gate: can pg_restore actually read it?
if ! docker run --rm -v "$PWD/$DUMP_FIXED:/d.dump:ro" postgres:15 \
       pg_restore -l /d.dump >/tmp/mb_toc.txt 2>&1; then
  die "pg_restore cannot read $DUMP_FIXED (it segfaults on the corrupt original).
         The dump in this repo is damaged beyond this repair — obtain a clean copy."
fi
ok "pg_restore parses the archive ($(grep -vc '^;' /tmp/mb_toc.txt) objects)"

# ------------------------------------------------------------------ env file
step "Configuration"
if [ -f .env ]; then
  ok ".env already exists — leaving it untouched"
else
  command -v openssl >/dev/null || die "openssl is required to generate a password"
  HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"; : "${HOST_IP:=127.0.0.1}"
  DBHOST="db"; [ "$MYSQL_LOCAL" = 1 ] && DBHOST="127.0.0.1"
  umask 077
  cat > .env <<ENV_EOF
POSTGRES_USER=search_sandbox
POSTGRES_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)
POSTGRES_DB=promotion_db

MB_DB_TYPE=postgres
MB_DB_HOST=${DBHOST}
MB_DB_PORT=5432

METABASE_IMAGE=${IMAGE_DEFAULT}
MB_SITE_URL=http://${HOST_IP}:3000
JAVA_TIMEZONE=Asia/Kolkata
ENV_EOF
  ok ".env generated with a random 24-char Postgres password (mode 600)"
fi
# shellcheck disable=SC1091
set -a; . ./.env; set +a

step "Fetching the Metabase image"
if docker image inspect "$METABASE_IMAGE" >/dev/null 2>&1; then
  ok "$METABASE_IMAGE already present locally"
elif docker pull "$METABASE_IMAGE" >/dev/null 2>&1; then
  ok "pulled $METABASE_IMAGE"
else
  die "could not pull $METABASE_IMAGE.
         This image is private — run 'docker login' with an account that has access, then re-run."
fi

# ------------------------------------------------------- database first, alone
step "Starting PostgreSQL (alone — Metabase must not touch an empty database)"
dc up -d db >/dev/null
for i in $(seq 1 60); do
  docker exec metabase-postgres pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1 && break
  [ "$i" = 60 ] && die "Postgres did not become ready in 120s. Check: docker logs metabase-postgres"
  sleep 2
done
ok "Postgres accepting connections"

psql_q() { docker exec metabase-postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -c "$1" 2>/dev/null; }

step "Restoring the Metabase application database"
EXISTING="$(psql_q "select count(*) from report_card" || echo 0)"
if [ "${EXISTING:-0}" -gt 0 ] && [ "$FORCE_RESTORE" = 0 ]; then
  ok "database already holds ${EXISTING} saved questions — skipping restore (use --force-restore to redo)"
else
  [ "$FORCE_RESTORE" = 1 ] && warn "--force-restore: dropping and reloading existing objects"
  docker cp "$DUMP_FIXED" metabase-postgres:/tmp/mb.dump
  docker exec metabase-postgres pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
      --no-owner --no-privileges $([ "$FORCE_RESTORE" = 1 ] && echo "--clean --if-exists") \
      /tmp/mb.dump 2>/tmp/mb_restore.err || {
        grep -qiE 'error|fatal' /tmp/mb_restore.err && { sed 's/^/      /' /tmp/mb_restore.err | head -20; die "pg_restore reported errors"; }; }
  docker exec metabase-postgres rm -f /tmp/mb.dump
  ok "restore completed"
fi

CARDS="$(psql_q "select count(*) from report_card")"
TABLES="$(psql_q "select count(*) from information_schema.tables where table_schema='public' and table_type='BASE TABLE'")"
USERS="$(psql_q "select count(*) from core_user")"
DASH="$(psql_q "select count(*) from report_dashboard")"
DS="$(psql_q "select count(*) from metabase_database")"
[ "${CARDS:-0}" -ge "$EXPECT_CARDS" ] || die "expected >= $EXPECT_CARDS saved questions, found ${CARDS:-0}. The restore did not land correctly."
ok "verified: tables=$TABLES users=$USERS questions=$CARDS dashboards=$DASH data-sources=$DS"

# --------------------------------------------------------------- app last
step "Starting Metabase"
dc up -d >/dev/null
printf '    waiting for health'
READY=0
for i in $(seq 1 90); do
  # Prefer the container's own healthcheck: it works no matter where this
  # script runs, unlike probing a published port from this host's netns.
  HS="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' metabase-app 2>/dev/null || echo gone)"
  case "$HS" in
    healthy) READY=1; break ;;
    none)    curl -sf http://localhost:3000/api/health >/dev/null 2>&1 && { READY=1; break; } ;;
    gone)    die "the metabase-app container disappeared. Check: docker logs metabase-app" ;;
  esac
  docker ps -q -f name=metabase-app -f status=running | grep -q . \
    || die "the metabase-app container exited. Check: docker logs metabase-app"
  printf '.'; sleep 5
done
printf '\n'
[ "$READY" = 1 ] || die "Metabase did not pass its health check in 450s. Check: docker logs metabase-app"
ok "Metabase healthy at http://localhost:3000"

# ------------------------------------------------------------------ firewall
if [ "$DO_FIREWALL" = 1 ]; then
  step "Firewall"
  if command -v ufw >/dev/null; then
    ufw allow 3000/tcp >/dev/null && ufw deny 5432/tcp >/dev/null && ok "ufw: 3000 open, 5432 denied"
  elif command -v firewall-cmd >/dev/null; then
    firewall-cmd --permanent --add-port=3000/tcp >/dev/null
    firewall-cmd --permanent --remove-port=5432/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null && ok "firewalld: 3000 open, 5432 removed"
  else
    warn "no ufw or firewalld found — restrict port 5432 manually"
  fi
fi

# ------------------------------------------------------------------- summary
cat <<SUMMARY

$(printf '%s' "$C_B")Metabase is up.$(printf '%s' "$C_0")

  URL         ${MB_SITE_URL}
  Sign in     with an existing account from the restored metadata
              (setup is already complete — there is no onboarding wizard)
  App DB      ${POSTGRES_DB} on the bundled postgres:15, credentials in ./.env

$(printf '%s' "$C_WARN")Do these now:$(printf '%s' "$C_0")
  1. Rotate the 'labgen' MySQL password. It is stored unencrypted in the dump,
     which was published in a public repo. Then update it in
     Admin -> Databases -> labgen.
  2. Reset the admin passwords restored from core_user, and revoke rows in api_key.
  3. Restrict port 5432 if you did not pass --firewall.
  4. Schedule backups:  ./backup.sh  (see README for the cron line)
$([ "$MYSQL_LOCAL" = 0 ] && echo "  5. The 'labgen' data source points at 127.0.0.1:3306. If MySQL is not on this
     host, repoint it in Admin -> Databases -> labgen, or re-run with --mysql-local.")

  Logs        docker compose -f ${COMPOSE_FILE} logs -f metabase
  Stop        docker compose -f ${COMPOSE_FILE} down        (NEVER use -v: it deletes all dashboards)

SUMMARY
