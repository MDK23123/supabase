#!/bin/bash
set -euo pipefail
umask 077

ROOT=/home/container
PGDATA=$ROOT/postgres
SOCK=/tmp
PORT=${SERVER_PORT:-8000}
DB_PORT=${DB_PORT:-5432}
ENABLE_REALTIME=${ENABLE_REALTIME:-1}
ENABLE_FUNCTIONS=${ENABLE_FUNCTIONS:-1}
mkdir -p "$ROOT"/{logs,storage,snippets,functions,.cache/deno} /tmp/envoy /tmp/realtime

log() { echo "[supabase] $*"; }
die() { echo "[supabase] ERROR: $*" >&2; exit 1; }

for p in 3000 3002 4000 5000 8080 9000 9901 9999; do
  [[ $PORT != "$p" && $DB_PORT != "$p" ]] || die "port $p is used internally; pick another allocation"
done

# ---------- secrets (generated once, kept in /home/container/.env) ----------
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
jwt() {
  local h p s iat
  iat=$(date +%s)
  h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
  p=$(printf '{"role":"%s","iss":"supabase","iat":%d,"exp":%d}' "$1" "$iat" $((iat + 157680000)) | b64url)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -binary -sha256 -hmac "$JWT_SECRET" | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
if [[ ! -f $ROOT/.env ]]; then
  log "First boot: generating secrets"
  JWT_SECRET=$(openssl rand -hex 32)
  {
    echo "POSTGRES_PASSWORD=$(openssl rand -hex 24)"
    echo "JWT_SECRET=$JWT_SECRET"
    echo "ANON_KEY=$(jwt anon)"
    echo "SERVICE_ROLE_KEY=$(jwt service_role)"
    echo "GENERATED_DASHBOARD_PASSWORD=$(openssl rand -hex 16)"
    echo "SECRET_KEY_BASE=$(openssl rand -hex 48)"
    echo "REALTIME_DB_ENC_KEY=$(openssl rand -hex 8)"
    echo "PG_META_CRYPTO_KEY=$(openssl rand -hex 24)"
    echo "S3_KEY_ID=$(openssl rand -hex 16)"
    echo "S3_KEY_SECRET=$(openssl rand -hex 32)"
  } > "$ROOT/.env.tmp"
  mv "$ROOT/.env.tmp" "$ROOT/.env"
fi
set -a; . "$ROOT/.env"; set +a

PUBLIC_URL=${PUBLIC_URL:-http://${SERVER_IP:-localhost}:$PORT}
PUBLIC_URL=${PUBLIC_URL%/}
SITE_URL=${SITE_URL:-$PUBLIC_URL}
DASHBOARD_USERNAME=${DASHBOARD_USERNAME:-supabase}
DASHBOARD_PASSWORD=${DASHBOARD_PASSWORD:-$GENERATED_DASHBOARD_PASSWORD}

# ---------- process management ----------
declare -A PIDS
PG_PID=""
STOPPING=0

start() { # name, command...
  local name=$1; shift
  log "Starting $name (log: logs/$name.log)"
  "$@" > "$ROOT/logs/$name.log" 2>&1 &
  PIDS[$name]=$!
}
stop_all() {
  [[ $STOPPING == 1 ]] && return
  STOPPING=1
  log "Stopping services"
  for pid in "${PIDS[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
  sleep 3
  for pid in "${PIDS[@]}"; do kill -KILL "$pid" 2>/dev/null || true; done
  if [[ -n $PG_PID ]]; then
    kill -INT "$PG_PID" 2>/dev/null || true   # fast, clean shutdown
    wait "$PG_PID" 2>/dev/null || true
  fi
}
trap 'stop_all; exit 0' INT TERM
trap stop_all EXIT

wait_http() { # name, url
  for _ in $(seq 1 90); do
    curl -s -o /dev/null "$2" && return 0
    kill -0 "${PIDS[$1]}" 2>/dev/null || break
    sleep 1
  done
  tail -n 30 "$ROOT/logs/$1.log"
  die "$1 did not start"
}

# ---------- Postgres ----------
start_pg() { # listen_addresses, port
  postgres -D "$PGDATA" \
    -c config_file=/etc/postgresql/postgresql.conf \
    -c data_directory="$PGDATA" \
    -c hba_file=/opt/supabase/pg_hba.conf \
    -c listen_addresses="$1" -c port="$2" \
    -c unix_socket_directories="$SOCK" \
    -c pgsodium.getkey_script=/opt/supabase/pgsodium_getkey.sh \
    -c vault.getkey_script=/opt/supabase/pgsodium_getkey.sh \
    -c log_min_messages=fatal >> "$ROOT/logs/postgres.log" 2>&1 &
  PG_PID=$!
  for _ in $(seq 1 120); do
    pg_isready -q -h "$SOCK" -p "$2" && return 0
    kill -0 "$PG_PID" 2>/dev/null || break
    sleep 1
  done
  tail -n 30 "$ROOT/logs/postgres.log"
  die "Postgres did not start"
}

if [[ ! -f $ROOT/.db-initialized ]]; then
  [[ ! -e $PGDATA/PG_VERSION ]] || die "an earlier database setup was interrupted. Delete the 'postgres' folder and start again."
  log "Initialising database (this takes a minute or two)"
  initdb -D "$PGDATA" -U supabase_admin --allow-group-access --locale-provider=icu \
    --encoding=UTF-8 --icu-locale=en_US.UTF-8 --pwfile=<(printf '%s' "$POSTGRES_PASSWORD") \
    > "$ROOT/logs/postgres.log" 2>&1
  start_pg "" "$DB_PORT"    # socket only while migrating
  POSTGRES_HOST=$SOCK POSTGRES_PORT=$DB_PORT POSTGRES_DB=postgres POSTGRES_USER=supabase_admin \
    JWT_EXP=3600 sh /opt/supabase/initdb/migrate.sh > "$ROOT/logs/migrate.log" 2>&1 \
    || { tail -n 30 "$ROOT/logs/migrate.log"; die "database migrations failed"; }
  kill -INT "$PG_PID"; wait "$PG_PID" || true
  touch "$ROOT/.db-initialized"
fi

LISTEN=127.0.0.1
[[ ${EXPOSE_DB:-0} == 1 ]] && LISTEN='*'
start_pg "$LISTEN" "$DB_PORT"
log "Postgres is up"

DBHOST=127.0.0.1:$DB_PORT/postgres

# ---------- Auth ----------
start auth env \
  GOTRUE_API_HOST=127.0.0.1 GOTRUE_API_PORT=9999 \
  API_EXTERNAL_URL="$PUBLIC_URL/auth/v1" \
  GOTRUE_DB_DRIVER=postgres \
  GOTRUE_DB_DATABASE_URL="postgres://supabase_auth_admin:$POSTGRES_PASSWORD@$DBHOST" \
  GOTRUE_DB_MIGRATIONS_PATH=/usr/local/etc/auth/migrations \
  GOTRUE_DB_MAX_POOL_SIZE=10 \
  GOTRUE_SITE_URL="$SITE_URL" GOTRUE_URI_ALLOW_LIST="${REDIRECT_URLS:-}" \
  GOTRUE_DISABLE_SIGNUP="${DISABLE_SIGNUP:-false}" \
  GOTRUE_JWT_ADMIN_ROLES=service_role GOTRUE_JWT_AUD=authenticated \
  GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated GOTRUE_JWT_EXP=3600 \
  GOTRUE_JWT_SECRET="$JWT_SECRET" GOTRUE_JWT_ISSUER="$PUBLIC_URL/auth/v1" \
  GOTRUE_EXTERNAL_EMAIL_ENABLED=true \
  GOTRUE_MAILER_AUTOCONFIRM="${EMAIL_AUTOCONFIRM:-false}" \
  GOTRUE_SMTP_HOST="${SMTP_HOST:-}" GOTRUE_SMTP_PORT="${SMTP_PORT:-587}" \
  GOTRUE_SMTP_USER="${SMTP_USER:-}" GOTRUE_SMTP_PASS="${SMTP_PASS:-}" \
  GOTRUE_SMTP_ADMIN_EMAIL="${SMTP_FROM:-admin@example.com}" \
  GOTRUE_SMTP_SENDER_NAME=Supabase \
  GOTRUE_MAILER_URLPATHS_INVITE=/auth/v1/verify \
  GOTRUE_MAILER_URLPATHS_CONFIRMATION=/auth/v1/verify \
  GOTRUE_MAILER_URLPATHS_RECOVERY=/auth/v1/verify \
  GOTRUE_MAILER_URLPATHS_EMAIL_CHANGE=/auth/v1/verify \
  auth
wait_http auth http://127.0.0.1:9999/health

# ---------- REST ----------
start rest env \
  PGRST_DB_URI="postgres://authenticator:$POSTGRES_PASSWORD@$DBHOST" \
  PGRST_DB_SCHEMAS="public,storage,graphql_public" PGRST_DB_MAX_ROWS=1000 \
  PGRST_DB_EXTRA_SEARCH_PATH=public PGRST_DB_ANON_ROLE=anon \
  PGRST_SERVER_HOST=127.0.0.1 PGRST_SERVER_PORT=3002 \
  PGRST_JWT_SECRET="$JWT_SECRET" PGRST_APP_SETTINGS_JWT_EXP=3600 \
  postgrest

# ---------- Storage ----------
start storage env -C /opt/storage \
  SERVER_HOST=127.0.0.1 SERVER_PORT=5000 \
  ANON_KEY="$ANON_KEY" SERVICE_KEY="$SERVICE_ROLE_KEY" AUTH_JWT_SECRET="$JWT_SECRET" \
  DATABASE_URL="postgres://supabase_storage_admin:$POSTGRES_PASSWORD@$DBHOST" \
  STORAGE_PUBLIC_URL="$PUBLIC_URL" REQUEST_ALLOW_X_FORWARDED_PATH=true \
  FILE_SIZE_LIMIT=52428800 STORAGE_BACKEND=file FILE_STORAGE_BACKEND_PATH="$ROOT/storage" \
  GLOBAL_S3_BUCKET=stub TENANT_ID=stub REGION=local ENABLE_IMAGE_TRANSFORMATION=false \
  S3_PROTOCOL_ACCESS_KEY_ID="$S3_KEY_ID" S3_PROTOCOL_ACCESS_KEY_SECRET="$S3_KEY_SECRET" \
  /opt/musl/ld-musl-x86_64.so.1 --library-path /opt/musl/lib /opt/musl/node dist/start/server.js
wait_http storage http://127.0.0.1:5000/status

# ---------- postgres-meta + Studio ----------
start meta env -C /opt/meta/app \
  PG_META_HOST=127.0.0.1 PG_META_PORT=8080 PG_META_DB_HOST=127.0.0.1 PG_META_DB_PORT="$DB_PORT" \
  PG_META_DB_NAME=postgres PG_META_DB_USER=postgres PG_META_DB_PASSWORD="$POSTGRES_PASSWORD" \
  CRYPTO_KEY="$PG_META_CRYPTO_KEY" \
  /opt/meta/node dist/server/server.js

start studio env -C /opt/studio/app \
  HOSTNAME=127.0.0.1 HOST=127.0.0.1 NITRO_HOST=127.0.0.1 PORT=3000 \
  STUDIO_PG_META_URL=http://127.0.0.1:8080 POSTGRES_HOST=127.0.0.1 POSTGRES_PORT="$DB_PORT" \
  POSTGRES_DB=postgres POSTGRES_PASSWORD="$POSTGRES_PASSWORD" POSTGRES_USER_READ_WRITE=postgres \
  PG_META_CRYPTO_KEY="$PG_META_CRYPTO_KEY" PGRST_DB_SCHEMAS="public,storage,graphql_public" \
  PGRST_DB_MAX_ROWS=1000 PGRST_DB_EXTRA_SEARCH_PATH=public \
  DEFAULT_ORGANIZATION_NAME="Default Organization" DEFAULT_PROJECT_NAME="Default Project" \
  SUPABASE_URL="http://127.0.0.1:$PORT" SUPABASE_PUBLIC_URL="$PUBLIC_URL" \
  SUPABASE_ANON_KEY="$ANON_KEY" SUPABASE_SERVICE_KEY="$SERVICE_ROLE_KEY" \
  AUTH_JWT_SECRET="$JWT_SECRET" ENABLED_FEATURES_LOGS_ALL=false \
  SNIPPETS_MANAGEMENT_FOLDER="$ROOT/snippets" EDGE_FUNCTIONS_MANAGEMENT_FOLDER="$ROOT/functions" \
  /opt/studio/node apps/studio/server.js

# ---------- Realtime ----------
if [[ $ENABLE_REALTIME == 1 ]]; then
  RT=(env PORT=4000 DB_HOST=127.0.0.1 DB_PORT="$DB_PORT" DB_USER=supabase_admin
    DB_PASSWORD="$POSTGRES_PASSWORD" DB_NAME=postgres
    DB_AFTER_CONNECT_QUERY="SET search_path TO _realtime" DB_ENC_KEY="$REALTIME_DB_ENC_KEY"
    API_JWT_SECRET="$JWT_SECRET" METRICS_JWT_SECRET="$JWT_SECRET" SECRET_KEY_BASE="$SECRET_KEY_BASE"
    RELEASE_COOKIE="$(openssl rand -hex 28)" RELEASE_TMP=/tmp/realtime
    ERL_AFLAGS="-proto_dist inet_tcp" ERL_EPMD_ADDRESS=127.0.0.1 GEN_RPC_SOCKET_IP=127.0.0.1
    CLUSTER_STRATEGIES= APP_NAME=realtime SEED_SELF_HOST=true RUN_JANITOR=true
    ECTO_IPV6=false DISABLE_HEALTHCHECK_LOGGING=true MIX_ENV=prod)
  log "Migrating Realtime"
  { "${RT[@]}" /opt/realtime/bin/migrate &&
    "${RT[@]}" /opt/realtime/bin/realtime eval 'Realtime.Release.seeds(Realtime.Repo)'; } \
    > "$ROOT/logs/realtime-migrate.log" 2>&1 \
    || { tail -n 30 "$ROOT/logs/realtime-migrate.log"; die "Realtime setup failed"; }
  start realtime "${RT[@]}" /opt/realtime/bin/server
fi

# ---------- Edge Functions ----------
if [[ $ENABLE_FUNCTIONS == 1 ]]; then
  [[ -d $ROOT/functions/main ]] || cp -r /opt/supabase/functions/main "$ROOT/functions/main"
  start functions env \
    DENO_DIR="$ROOT/.cache/deno" JWT_SECRET="$JWT_SECRET" \
    SUPABASE_URL="http://127.0.0.1:$PORT" SUPABASE_PUBLIC_URL="$PUBLIC_URL" \
    SUPABASE_ANON_KEY="$ANON_KEY" SUPABASE_SERVICE_ROLE_KEY="$SERVICE_ROLE_KEY" \
    SUPABASE_DB_URL="postgresql://postgres:$POSTGRES_PASSWORD@$DBHOST" \
    VERIFY_JWT="${VERIFY_JWT:-true}" \
    edge-runtime start --ip 127.0.0.1 --port 9000 \
      --main-service "$ROOT/functions/main" --event-worker "$ROOT/functions/main/events"
fi

# ---------- API gateway (Envoy, Supabase's own config) ----------
cp /opt/supabase/envoy/cds.yaml /tmp/envoy/cds.yaml
sed -i -E 's/address: (auth|rest|realtime|storage|functions|meta|studio)$/address: 127.0.0.1/' /tmp/envoy/cds.yaml
sed -i 's/port_value: 3000$/port_value: REST_OR_STUDIO/' /tmp/envoy/cds.yaml
awk '/^    name: /{n=$2} /REST_OR_STUDIO/{sub("REST_OR_STUDIO", n=="rest" ? 3002 : 3000)} 1' \
  /tmp/envoy/cds.yaml > /tmp/envoy/cds.tmp && mv /tmp/envoy/cds.tmp /tmp/envoy/cds.yaml
sed 's|/etc/envoy/|/tmp/envoy/|' /opt/supabase/envoy/envoy.yaml > /tmp/envoy/envoy.yaml

esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
HASH=$(printf '%s' "$DASHBOARD_PASSWORD" | openssl sha1 -binary | openssl base64)
sed -e "s|\${ANON_KEY}|$ANON_KEY|g" -e "s|\${SERVICE_ROLE_KEY}|$SERVICE_ROLE_KEY|g" \
    -e 's|\${ANON_KEY_ASYMMETRIC}||g' -e 's|\${SERVICE_ROLE_KEY_ASYMMETRIC}||g' \
    -e 's|\${SUPABASE_PUBLISHABLE_KEY}||g' -e 's|\${SUPABASE_SECRET_KEY}||g' \
    -e "s|\${SUPABASE_PUBLIC_URL}|$(esc "$PUBLIC_URL")|g" \
    -e "s|\${DASHBOARD_BASIC_AUTH}|$(esc "$DASHBOARD_USERNAME:{SHA}$HASH")|g" \
    -e "s|port_value: 8000$|port_value: $PORT|" \
    /opt/supabase/envoy/lds.template.yaml > /tmp/envoy/lds.yaml
start gateway envoy -c /tmp/envoy/envoy.yaml --disable-hot-restart

wait_http studio http://127.0.0.1:3000/api/platform/profile
wait_http gateway "http://127.0.0.1:$PORT/"

log "Dashboard:        $PUBLIC_URL"
log "Dashboard login:  $DASHBOARD_USERNAME (password: see .env, or your egg variable)"
log "API keys:         ANON_KEY and SERVICE_ROLE_KEY in .env"
log "Supabase is ready"

# If anything dies, exit non-zero so Pterodactyl sees a crash.
set +e
wait -n "$PG_PID" "${PIDS[@]}"
for name in "${!PIDS[@]}"; do
  kill -0 "${PIDS[$name]}" 2>/dev/null || { log "$name exited:"; tail -n 30 "$ROOT/logs/$name.log"; }
done
kill -0 "$PG_PID" 2>/dev/null || { log "postgres exited:"; tail -n 30 "$ROOT/logs/postgres.log"; }
exit 1
