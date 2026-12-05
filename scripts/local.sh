#!/usr/bin/env bash
# Runs the whole local stack from the workspace root (see LOCAL.md for what each part does and for the
# manual steps): Postgres + Redis + schema (docker), identity, gatekeeper, dictionary and its worker, workspace and finance (money), courier (its worker writes the mails to .local/mails), and the
# web apps. Processes run in the background; pid files and logs live in .local/run.
#
#   scripts/local.sh up [backend|web]   start (default: everything), idempotent
#   scripts/local.sh down [web|backend|all]   stop all processes (default), only the web apps, only the
#                                       backend processes, or everything including the containers
#   scripts/local.sh status             what runs, with the URLs
#   scripts/local.sh logs [name]        follow a log (identity, gatekeeper, dictionary, dictionary-worker, courier, courier-worker, dict, bill, admin, money, evn)
#   scripts/local.sh setup              (re)run identity-setup: first admin and the gateway client
#   scripts/local.sh reset              wipe Postgres/Redis volumes (asks first), the local keys and the card files
#
# Variables: SETUP_ADMIN_PASSWORD (default below), WITH_COURIER=0 to skip courier and its worker (it is on by default: the mails of identity are
# written to .local/mails as HTML and text files, nothing is sent), WITH_DICTIONARY=0 to skip the dictionary service (it is on by default), WITH_INTEGRATION=0 to skip the integration service (provider connections; billing then has no integration address; on by default), WITH_BILLING=0 to skip the billing service (bills; the bill app is web/apps/bill on :3001; on by default), WITH_FINANCE=0 to skip workspace and finance (on by default; the money app is web/apps/money on :3005). The card files of the dictionary
# are files in .local/files (images/ and audio/); DICTIONARY_IMAGE_MAX_BYTES, _MAX_DIM, _MAX_PIXELS and _USER_QUOTA (and DICTIONARY_AUDIO_MAX_BYTES, _USER_QUOTA) exported before
# `up` reach the service (the defaults apply otherwise). So do DICTIONARY_EXPORT_SYNC_MAX (words of a synchronous export,
# above it the export is a job), DICTIONARY_EXPORT_MAX_BYTES (size of a deck, at least 65536), DICTIONARY_EXPORT_MAX_BYTES_CEILING,
# DICTIONARY_EXPORT_PART_MAX_BYTES (size of a part of an export job), DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING,
# TLS=1 runs every gRPC hop over TLS (throwaway CA in .local/tls; TLS_WRONG_CA=1 breaks the trust on purpose).
# DICTIONARY_EXPORT_JOB_BATCH_MAX and DICTIONARY_EXPORT_JOB_TTL (at least 1h); the export jobs and the cleanup run in
# dictionary-worker (health :8083), which gets the DICTIONARY_EXPORT_* and the file limits too. Without it an export job stays queued. GATEKEEPER_UPSTREAM_MAX_RECV_BYTES reaches gatekeeper.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LOCAL=$ROOT/.local
RUN=$LOCAL/run
BIN=$LOCAL/bin
mkdir -p "$RUN" "$BIN"

ADMIN_EMAIL=${ADMIN_EMAIL:-admin@example.com}
ADMIN_PASSWORD=${SETUP_ADMIN_PASSWORD:-Correct-Horse-Battery-9}
CLIENT_ID=gatekeeper-dev

# the variables every Go service reads (LOCAL.md step 1)
export ENV=local POSTGRES_HOST=localhost POSTGRES_DB=app POSTGRES_USER=postgres POSTGRES_PASSWORD=postgres \
       POSTGRES_SSLMODE=disable REDIS_HOST=localhost

# TLS=1: every gRPC hop runs over TLS (server-side only) with a throwaway CA and one certificate for localhost under
# .local/tls, so the TLS path of the services can be smoke-tested. Default: plaintext. The certificate is made once;
# delete .local/tls to make a new one. TLS_WRONG_CA=1 gives the clients another CA: every gRPC hop must then fail.
tls_env() {
  [ "${TLS:-0}" = 1 ] || return 0
  need openssl
  local d=$LOCAL/tls
  if [ ! -f "$d/server.crt" ]; then
    mkdir -p "$d"
    openssl ecparam -name prime256v1 -genkey -noout -out "$d/ca.key" 2>/dev/null
    openssl req -x509 -new -key "$d/ca.key" -days 30 -subj "/CN=local-dev-ca" -out "$d/ca.crt" 2>/dev/null
    openssl ecparam -name prime256v1 -genkey -noout -out "$d/server.key" 2>/dev/null
    openssl req -new -key "$d/server.key" -subj "/CN=localhost" -out "$d/server.csr" 2>/dev/null
    printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' >"$d/ext.cnf"
    openssl x509 -req -in "$d/server.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -days 30 -extfile "$d/ext.cnf" -out "$d/server.crt" 2>/dev/null
    echo "  TLS: new CA and certificate in .local/tls"
  fi
  if [ "${TLS_WRONG_CA:-0}" = 1 ] && [ ! -f "$d/wrong-ca.crt" ]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$d/wrong-ca.key" 2>/dev/null
    openssl req -x509 -new -key "$d/wrong-ca.key" -days 30 -subj "/CN=wrong-ca" -out "$d/wrong-ca.crt" 2>/dev/null
  fi
  export GRPC_TLS_CERT_FILE=$d/server.crt GRPC_TLS_KEY_FILE=$d/server.key
  if [ "${TLS_WRONG_CA:-0}" = 1 ]; then export GRPC_TLS_CA_FILE=$d/wrong-ca.crt; else export GRPC_TLS_CA_FILE=$d/ca.crt; fi
  # the per-hop switches of the clients
  export GATEKEEPER_UPSTREAM_INSECURE=false IDENTITY_INSECURE=false DICTIONARY_IDENTITY_INSECURE=false COURIER_INSECURE=false WORKSPACE_IDENTITY_INSECURE=false FINANCE_IDENTITY_INSECURE=false FINANCE_WORKSPACE_INSECURE=false WORKSPACE_COURIER_INSECURE=false FINANCE_COURIER_INSECURE=false
}

say() { printf '\033[1m%s\033[0m\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required"; }

compose() { (cd "$ROOT" && docker compose "$@"); }

alive() { [ -f "$RUN/$1.pid" ] && kill -0 "$(cat "$RUN/$1.pid")" 2>/dev/null; }

tls_env

# start_proc name dir command...: background process in its own process group, log in .local/run/<name>.log
start_proc() {
  local name=$1 dir=$2; shift 2
  if alive "$name"; then echo "  $name already running (pid $(cat "$RUN/$name.pid"))"; return; fi
  (
    cd "$dir"
    set -m
    nohup "$@" >"$RUN/$name.log" 2>&1 &
    echo $! >"$RUN/$name.pid"
  )
  echo "  $name started (pid $(cat "$RUN/$name.pid")), log .local/run/$name.log"
}

stop_proc() {
  local name=$1 pid
  alive "$name" || { rm -f "$RUN/$name.pid"; return 0; }
  pid=$(cat "$RUN/$name.pid")
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
  kill -KILL -- "-$pid" 2>/dev/null || true
  rm -f "$RUN/$name.pid"
  echo "  $name stopped"
}

wait_http() { # url name seconds
  local url=$1 name=$2 secs=${3:-60}
  for _ in $(seq 1 $((secs * 5))); do
    curl -fs "$url" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  echo "--- last lines of .local/run/$name.log" >&2
  tail -15 "$RUN/$name.log" >&2 2>/dev/null || true
  die "$name did not become ready ($url)"
}

port_free() { ! lsof -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

check_port() { # port name
  if port_free "$1"; then return 0; fi
  alive "$2" && return 0
  die "port $1 is in use by another process (needed by $2): lsof -i :$1"
}

# ---------------------------------------------------------------- pieces

keys() {
  [ -f "$LOCAL/k1.pem" ] || { need openssl; openssl ecparam -name prime256v1 -genkey -noout -out "$LOCAL/k1.pem" 2>/dev/null; }
  [ -f "$LOCAL/mfa.key" ] || echo "k1:$(openssl rand -base64 32)" >"$LOCAL/mfa.key"
  [ -f "$LOCAL/session.key" ] || echo "k1:$(openssl rand -base64 32)" >"$LOCAL/session.key"
  [ -f "$LOCAL/gatekeeper.secret" ] || openssl rand -hex 16 >"$LOCAL/gatekeeper.secret"
  [ -f "$LOCAL/dictionary.secret" ] || openssl rand -hex 16 >"$LOCAL/dictionary.secret"
  [ -f "$LOCAL/courier.secret" ] || openssl rand -hex 16 >"$LOCAL/courier.secret"
  [ -f "$LOCAL/workspace.secret" ] || openssl rand -hex 16 >"$LOCAL/workspace.secret"
  [ -f "$LOCAL/finance.secret" ] || openssl rand -hex 16 >"$LOCAL/finance.secret"
  [ -f "$LOCAL/calendar.secret" ] || openssl rand -hex 16 >"$LOCAL/calendar.secret"
  [ -f "$LOCAL/billing.secret" ] || openssl rand -hex 16 >"$LOCAL/billing.secret"
  [ -f "$LOCAL/integration.secret" ] || openssl rand -hex 16 >"$LOCAL/integration.secret"
  [ -f "$LOCAL/audit.secret" ] || openssl rand -hex 16 >"$LOCAL/audit.secret"
  # AUDIT_PSEUDONYM_KEY: the HMAC key of the pseudonym of an actor (never changes: it would split the history of a user)
  [ -f "$LOCAL/audit-pseudonym.key" ] || openssl rand -hex 32 >"$LOCAL/audit-pseudonym.key"
  # INTEGRATION_CREDENTIAL_KEYS: id:base64 (32 bytes), like the MFA key of identity
  [ -f "$LOCAL/integration-credential.key" ] || echo "k1:$(openssl rand -base64 32)" >"$LOCAL/integration-credential.key"
}

db() {
  need docker
  say "Postgres, Redis and the schema"
  compose up --build -d
  local i
  for i in $(seq 1 120); do
    if compose exec -T postgres psql -U postgres -d app -tAc "select 1 from identity_users limit 1" >/dev/null 2>&1; then
      echo "  schema ready"; return 0
    fi
    sleep 1
  done
  die "the schema is not ready after 120s: docker compose logs flyway"
}

build() { # name dir pkg
  echo "  building $1"
  (cd "$2" && go build -o "$BIN/$1" "$3")
}

identity_env() {
  export IDENTITY_ISSUER=http://localhost:8080
  export IDENTITY_SIGNING_KEY_FILE=$LOCAL/k1.pem IDENTITY_SIGNING_KEY_ID=k1
  IDENTITY_MFA_KEY=$(cat "$LOCAL/mfa.key"); export IDENTITY_MFA_KEY
  if [ "${WITH_COURIER:-1}" = 1 ]; then export COURIER_TARGET=localhost:9091; fi
  if [ "${AUDIT_FOR_SERVICES:-}" = 1 ]; then export AUDIT_ADDR=localhost:9098 AUDIT_INSECURE=true; fi
  export IDENTITY_MFA_ISSUER_NAME=MoMoFamily # also the name at the top of every mail
  export IDENTITY_RATE_LIMIT_FACTOR=${IDENTITY_RATE_LIMIT_FACTOR:-100} # local tests repeat sign ins, registrations and resets
  export IDENTITY_ADMIN_URL=http://localhost:3002 # linked in the mail to the users who approve registrations
  export IDENTITY_SESSION_IDLE_TTL=48h
  # passkeys: the RP ID is the host without the port, so the sign in pages (8080), the portal (3004) and the admin app (3002) share it
  export IDENTITY_WEBAUTHN_RP_ID=localhost
  export IDENTITY_WEBAUTHN_ORIGINS=http://localhost:8080,http://localhost:3004,http://localhost:3002
}

setup() {
  need go
  keys
  identity_env
  say "identity-setup (first admin, gateway client, exchange policy)"
  build identity-setup "$ROOT/identity" ./cmd/identity-setup
  GATEKEEPER_CLIENT_SECRET=$(cat "$LOCAL/gatekeeper.secret") \
  DICTIONARY_CLIENT_SECRET=$(cat "$LOCAL/dictionary.secret") \
  COURIER_CLIENT_SECRET=$(cat "$LOCAL/courier.secret") \
  WORKSPACE_CLIENT_SECRET=$(cat "$LOCAL/workspace.secret") \
  FINANCE_CLIENT_SECRET=$(cat "$LOCAL/finance.secret") \
  CALENDAR_CLIENT_SECRET=$(cat "$LOCAL/calendar.secret") \
  BILLING_CLIENT_SECRET=$(cat "$LOCAL/billing.secret") \
  INTEGRATION_CLIENT_SECRET=$(cat "$LOCAL/integration.secret") \
  AUDIT_CLIENT_SECRET=$(cat "$LOCAL/audit.secret") \
  SETUP_ADMIN_PASSWORD=$ADMIN_PASSWORD \
  SETUP_CONFIG='{"admin":{"email":"'"$ADMIN_EMAIL"'","keep_password":true},
    "clients":[{"id":"'"$CLIENT_ID"'","type":"confidential","resource":"gatekeeper","secret_env":"GATEKEEPER_CLIENT_SECRET",
      "redirect_uris":["http://localhost:8081/auth/callback"],
      "backchannel_logout_uri":"http://localhost:8081/auth/backchannel-logout",
      "post_logout_uris":["http://localhost:3000/","http://localhost:3001/","http://localhost:3002/","http://localhost:3004/","http://localhost:3005/","http://localhost:3006/"],
      "grants":["authorization_code","refresh_token","client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]},
      {"id":"dictionary-dev","type":"confidential","resource":"dictionary","secret_env":"DICTIONARY_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar"],
      "grants":["client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]},
      {"id":"workspace-dev","type":"confidential","resource":"workspace","secret_env":"WORKSPACE_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar","billing_member_reader","finance_workspace_resetter","billing_workspace_resetter","integration_workspace_resetter"],"grants":["client_credentials"]},
      {"id":"finance-dev","type":"confidential","resource":"finance","secret_env":"FINANCE_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar"],"grants":["client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]},
      {"id":"calendar-dev","type":"confidential","resource":"calendar","secret_env":"CALENDAR_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar"],"grants":["client_credentials"]},
      {"id":"billing-dev","type":"confidential","resource":"billing","secret_env":"BILLING_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar","finance_event_reader","integration_record_reader"],"grants":["client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]},
      {"id":"integration-dev","type":"confidential","resource":"integration","secret_env":"INTEGRATION_CLIENT_SECRET",
      "roles":["audit_recorder","service_registrar"],"grants":["client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]},
      {"id":"courier-dev","type":"confidential","resource":"courier","secret_env":"COURIER_CLIENT_SECRET",
      "roles":["service_registrar","user_directory","audit_recorder"],"grants":["client_credentials"]},
      {"id":"audit-dev","type":"confidential","resource":"audit","secret_env":"AUDIT_CLIENT_SECRET",
      "roles":["service_registrar"],"grants":["client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]}],
    "exchange_policies":[{"client":"'"$CLIENT_ID"'","audience":"identity","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"dictionary","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"courier","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"workspace","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"finance","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"calendar","max_depth":1},
      {"client":"finance-dev","audience":"calendar","max_depth":2},
      {"client":"calendar-dev","audience":"identity","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"billing","max_depth":1},
      {"client":"billing-dev","audience":"workspace","max_depth":2},
      {"client":"billing-dev","audience":"finance","max_depth":2},
      {"client":"billing-dev","audience":"identity","max_depth":1},
      {"client":"workspace-dev","audience":"billing","max_depth":1},
      {"client":"workspace-dev","audience":"finance","max_depth":1},
      {"client":"workspace-dev","audience":"integration","max_depth":1},
      {"client":"'"$CLIENT_ID"'","audience":"integration","max_depth":1},
      {"client":"integration-dev","audience":"workspace","max_depth":2},
      {"client":"integration-dev","audience":"identity","max_depth":1},
      {"client":"billing-dev","audience":"integration","max_depth":2},
      {"client":"finance-dev","audience":"workspace","max_depth":3},
      {"client":"workspace-dev","audience":"identity","max_depth":1},
      {"client":"finance-dev","audience":"identity","max_depth":1},
      {"client":"courier-dev","audience":"identity","max_depth":1},
      {"client":"dictionary-dev","audience":"identity","max_depth":2},
      {"client":"'"$CLIENT_ID"'","audience":"audit","max_depth":1},
      {"client":"audit-dev","audience":"workspace","max_depth":3},
      {"client":"audit-dev","audience":"identity","max_depth":1},
      {"client":"audit-dev","audience":"courier","max_depth":1},
      {"client":"workspace-dev","audience":"audit","max_depth":1},
      {"client":"finance-dev","audience":"audit","max_depth":1},
      {"client":"billing-dev","audience":"audit","max_depth":1},
      {"client":"dictionary-dev","audience":"audit","max_depth":1},
      {"client":"integration-dev","audience":"audit","max_depth":1},
      {"client":"calendar-dev","audience":"audit","max_depth":1},
      {"client":"courier-dev","audience":"audit","max_depth":1}]}' \
  "$BIN/identity-setup"
}

identity() {
  keys; identity_env
  check_port 8080 identity
  say "identity (http://localhost:8080, gRPC 9090)"
  # the sign in pages are the app web/apps/auth; identity serves its build (in the image: the auth-ui image)
  need pnpm
  echo "  building the sign in app (web/apps/auth)"
  if [ ! -d "$ROOT/web/node_modules" ]; then
    (cd "$ROOT/web" && { corepack enable >/dev/null 2>&1 || true; } && pnpm install >/dev/null)
  fi
  (cd "$ROOT/web" && pnpm --filter @huponx/auth build >/dev/null) || die "the sign in app did not build: (cd web && pnpm --filter @huponx/auth build)"
  export IDENTITY_UI_DIR="$ROOT/web/apps/auth/dist"
  # the "Create an account" link of the sign in page; a new account gets the role member (migration V36)
  export IDENTITY_REGISTRATION_ENABLED=true
  # where a sign in at identity itself (no application sent the user) ends
  export IDENTITY_PORTAL_URL="http://localhost:3004"
  build identity "$ROOT/identity" ./cmd/identity
  start_proc identity "$ROOT/identity" env METRICS_ADDR=:9103 "$BIN/identity"
  wait_http http://localhost:8080/healthz identity
}

gatekeeper() {
  keys
  check_port 8081 gatekeeper
  say "gatekeeper (http://localhost:8081)"
  build gatekeeper "$ROOT/gatekeeper" ./cmd/gatekeeper
  "$ROOT/gatekeeper/scripts/routes.sh" localhost:9090 localhost:9092 localhost:9091 localhost:9094 localhost:9093 localhost:9095 localhost:9096 localhost:9097 localhost:9098 >"$RUN/routes.yaml"
  start_proc gatekeeper "$ROOT/gatekeeper" env \
    PORT=8081 METRICS_ADDR=:9104 \
    GATEKEEPER_PUBLIC_URL=http://localhost:8081 \
    GATEKEEPER_PORTAL_URL=http://localhost:3004 \
    GATEKEEPER_UI_ORIGINS="http://localhost:3000,http://localhost:3001,http://localhost:3002,http://localhost:3004,http://localhost:3005,http://localhost:3006" \
    GATEKEEPER_ROUTES_FILE="$RUN/routes.yaml" \
    GATEKEEPER_IDENTITY_ISSUER=http://localhost:8080 \
    GATEKEEPER_CLIENT_ID=$CLIENT_ID GATEKEEPER_CLIENT_SECRET="$(cat "$LOCAL/gatekeeper.secret")" \
    GATEKEEPER_AUDIENCE=gatekeeper \
    ${GATEKEEPER_UPSTREAM_MAX_RECV_BYTES:+GATEKEEPER_UPSTREAM_MAX_RECV_BYTES=$GATEKEEPER_UPSTREAM_MAX_RECV_BYTES} \
    GATEKEEPER_SESSION_KEY="$(cat "$LOCAL/session.key")" \
    "$BIN/gatekeeper"
  wait_http http://localhost:8081/healthz gatekeeper
}

dictionary() {
  check_port 9092 dictionary
  say "dictionary (gRPC 9092) and worker (health 8083)"
  build dictionary "$ROOT/dictionary" ./cmd/dictionary
  build dictionary-worker "$ROOT/dictionary" ./cmd/dictionary-worker
  mkdir -p "$LOCAL/files"
  start_proc dictionary "$ROOT/dictionary" env PORT=9092 METRICS_ADDR=:9105 DICTIONARY_FILES_DIR="$LOCAL/files" \
    DICTIONARY_ISSUER=http://localhost:8080 DICTIONARY_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    DICTIONARY_IDENTITY_ADDR=localhost:9090 DICTIONARY_TOKEN_URL=http://localhost:8080/oauth2/token \
    DICTIONARY_CLIENT_ID=dictionary-dev DICTIONARY_CLIENT_SECRET="$(cat "$LOCAL/dictionary.secret")" \
    ${DICTIONARY_EXPORT_SYNC_MAX:+DICTIONARY_EXPORT_SYNC_MAX=$DICTIONARY_EXPORT_SYNC_MAX} \
    ${DICTIONARY_EXPORT_MAX_BYTES:+DICTIONARY_EXPORT_MAX_BYTES=$DICTIONARY_EXPORT_MAX_BYTES} \
    ${DICTIONARY_EXPORT_MAX_BYTES_CEILING:+DICTIONARY_EXPORT_MAX_BYTES_CEILING=$DICTIONARY_EXPORT_MAX_BYTES_CEILING} \
    ${DICTIONARY_EXPORT_PART_MAX_BYTES:+DICTIONARY_EXPORT_PART_MAX_BYTES=$DICTIONARY_EXPORT_PART_MAX_BYTES} \
    ${DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING:+DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING=$DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING} \
    ${DICTIONARY_EXPORT_JOB_BATCH_MAX:+DICTIONARY_EXPORT_JOB_BATCH_MAX=$DICTIONARY_EXPORT_JOB_BATCH_MAX} \
    ${DICTIONARY_EXPORT_JOB_TTL:+DICTIONARY_EXPORT_JOB_TTL=$DICTIONARY_EXPORT_JOB_TTL} \
    ${AUDIT_FOR_SERVICES:+AUDIT_ADDR=localhost:9098 AUDIT_INSECURE=true} \
    "$BIN/dictionary"
  # the export jobs and the cleanup: the limits are the ones of the API (the same variables)
  start_proc dictionary-worker "$ROOT/dictionary" env HEALTH_ADDR=:8083 METRICS_ADDR=:9106 DICTIONARY_FILES_DIR="$LOCAL/files" \
    ${DICTIONARY_EXPORT_MAX_BYTES:+DICTIONARY_EXPORT_MAX_BYTES=$DICTIONARY_EXPORT_MAX_BYTES} \
    ${DICTIONARY_EXPORT_MAX_BYTES_CEILING:+DICTIONARY_EXPORT_MAX_BYTES_CEILING=$DICTIONARY_EXPORT_MAX_BYTES_CEILING} \
    ${DICTIONARY_EXPORT_PART_MAX_BYTES:+DICTIONARY_EXPORT_PART_MAX_BYTES=$DICTIONARY_EXPORT_PART_MAX_BYTES} \
    ${DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING:+DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING=$DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING} \
    ${DICTIONARY_EXPORT_JOB_BATCH_MAX:+DICTIONARY_EXPORT_JOB_BATCH_MAX=$DICTIONARY_EXPORT_JOB_BATCH_MAX} \
    ${DICTIONARY_EXPORT_JOB_TTL:+DICTIONARY_EXPORT_JOB_TTL=$DICTIONARY_EXPORT_JOB_TTL} \
    "$BIN/dictionary-worker"
  local i
  for i in $(seq 1 50); do
    port_free 9092 || return 0
    alive dictionary || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/dictionary.log" >&2
  tail -15 "$RUN/dictionary.log" >&2 2>/dev/null || true
  die "dictionary did not start listening on :9092"
}

workspace() {
  check_port 9094 workspace
  say "workspace (gRPC 9094, with its periodic jobs)"
  build workspace "$ROOT/workspace" ./cmd/workspace
  start_proc workspace "$ROOT/workspace" env PORT=9094 METRICS_ADDR=:9108 \
    WORKSPACE_ISSUER=http://localhost:8080 WORKSPACE_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    WORKSPACE_IDENTITY_ADDR=localhost:9090 WORKSPACE_TOKEN_URL=http://localhost:8080/oauth2/token \
    WORKSPACE_CLIENT_ID=workspace-dev WORKSPACE_CLIENT_SECRET="$(cat "$LOCAL/workspace.secret")" \
    WORKSPACE_WEB_ORIGIN=http://localhost:3005 \
    ${WITH_COURIER_FOR_WORKSPACE:+WORKSPACE_COURIER_TARGET=localhost:9091} \
    ${BILLING_FOR_WORKSPACE:+WORKSPACE_BILLING_ADDR=localhost:9096} \
    WORKSPACE_FINANCE_ADDR=localhost:9093 \
    ${INTEGRATION_FOR_WORKSPACE:+WORKSPACE_INTEGRATION_ADDR=localhost:9097} \
    ${AUDIT_FOR_SERVICES:+AUDIT_ADDR=localhost:9098 AUDIT_INSECURE=true} \
    "$BIN/workspace"
  local i
  for i in $(seq 1 50); do
    port_free 9094 || return 0
    alive workspace || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/workspace.log" >&2
  tail -15 "$RUN/workspace.log" >&2 2>/dev/null || true
  die "workspace did not start listening on :9094"
}

calendar() {
  check_port 9095 calendar
  say "calendar (gRPC 9095)"
  build calendar "$ROOT/calendar" ./cmd/calendar
  start_proc calendar "$ROOT/calendar" env PORT=9095 METRICS_ADDR=:9110 \
    CALENDAR_ISSUER=http://localhost:8080 CALENDAR_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    CALENDAR_IDENTITY_ADDR=localhost:9090 CALENDAR_TOKEN_URL=http://localhost:8080/oauth2/token \
    CALENDAR_CLIENT_ID=calendar-dev CALENDAR_CLIENT_SECRET="$(cat "$LOCAL/calendar.secret")" \
    "$BIN/calendar"
  local i
  for i in $(seq 1 50); do
    port_free 9095 || return 0
    alive calendar || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/calendar.log" >&2
  tail -15 "$RUN/calendar.log" >&2 2>/dev/null || true
  die "calendar did not start listening on :9095"
}

finance() {
  check_port 9093 finance
  say "finance (gRPC 9093)"
  build finance "$ROOT/finance" ./cmd/finance
  start_proc finance "$ROOT/finance" env PORT=9093 METRICS_ADDR=:9107 \
    FINANCE_ISSUER=http://localhost:8080 FINANCE_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    FINANCE_WORKSPACE_ADDR=localhost:9094 \
    ${CALENDAR_FOR_FINANCE:+FINANCE_CALENDAR_ADDR=localhost:9095} \
    FINANCE_WEB_ORIGIN=http://localhost:3005 \
    ${WITH_COURIER_FOR_WORKSPACE:+FINANCE_COURIER_TARGET=localhost:9091} \
    FINANCE_IDENTITY_ADDR=localhost:9090 FINANCE_TOKEN_URL=http://localhost:8080/oauth2/token \
    FINANCE_CLIENT_ID=finance-dev FINANCE_CLIENT_SECRET="$(cat "$LOCAL/finance.secret")" \
    ${AUDIT_FOR_SERVICES:+AUDIT_ADDR=localhost:9098 AUDIT_INSECURE=true} \
    "$BIN/finance"
  local i
  for i in $(seq 1 50); do
    port_free 9093 || return 0
    alive finance || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/finance.log" >&2
  tail -15 "$RUN/finance.log" >&2 2>/dev/null || true
  die "finance did not start listening on :9093"
}

billing() {
  check_port 9096 billing
  say "billing (gRPC 9096, with its worker)"
  build billing "$ROOT/billing" ./cmd/billing
  start_proc billing "$ROOT/billing" env PORT=9096 METRICS_ADDR=:9111 \
    BILLING_ISSUER=http://localhost:8080 BILLING_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    BILLING_IDENTITY_ADDR=localhost:9090 BILLING_TOKEN_URL=http://localhost:8080/oauth2/token \
    BILLING_CLIENT_ID=billing-dev BILLING_CLIENT_SECRET="$(cat "$LOCAL/billing.secret")" \
    BILLING_WORKSPACE_ADDR=localhost:9094 BILLING_FINANCE_ADDR=localhost:9093 \
    BILLING_WEB_ORIGIN=http://localhost:3001 \
    ${INTEGRATION_FOR_BILLING:+BILLING_INTEGRATION_ADDR=localhost:9097} \
    ${WITH_COURIER_FOR_WORKSPACE:+BILLING_COURIER_TARGET=localhost:9091} \
    ${AUDIT_FOR_SERVICES:+AUDIT_ADDR=localhost:9098 AUDIT_INSECURE=true} \
    "$BIN/billing"
  local i
  for i in $(seq 1 50); do
    port_free 9096 || return 0
    alive billing || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/billing.log" >&2
  tail -15 "$RUN/billing.log" >&2 2>/dev/null || true
  die "billing did not start listening on :9096"
}

integration() {
  check_port 9097 integration
  say "integration (gRPC 9097, with its worker)"
  build integration "$ROOT/integration" ./cmd/integration
  start_proc integration "$ROOT/integration" env PORT=9097 METRICS_ADDR=:9112 \
    INTEGRATION_ISSUER=http://localhost:8080 INTEGRATION_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    INTEGRATION_AUTH_AUDIENCE=integration \
    INTEGRATION_IDENTITY_ADDR=localhost:9090 INTEGRATION_TOKEN_URL=http://localhost:8080/oauth2/token \
    INTEGRATION_CLIENT_ID=integration-dev INTEGRATION_CLIENT_SECRET="$(cat "$LOCAL/integration.secret")" \
    INTEGRATION_WORKSPACE_ADDR=localhost:9094 \
    INTEGRATION_CREDENTIAL_KEYS="$(cat "$LOCAL/integration-credential.key")" \
    INTEGRATION_ALLOW_PRIVATE_HOSTS="${INTEGRATION_ALLOW_PRIVATE_HOSTS:-false}" \
    INTEGRATION_WEB_ORIGIN=http://localhost:3001 \
    INTEGRATION_USAGE_WEB_ORIGIN=http://localhost:3006 \
    ${WITH_COURIER_FOR_WORKSPACE:+INTEGRATION_COURIER_TARGET=localhost:9091} \
    "$BIN/integration"
  local i
  for i in $(seq 1 50); do
    port_free 9097 || return 0
    alive integration || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/integration.log" >&2
  tail -15 "$RUN/integration.log" >&2 2>/dev/null || true
  die "integration did not start listening on :9097"
}

audit() {
  check_port 9098 audit
  say "audit (gRPC 9098) and worker (health 8084)"
  build audit "$ROOT/audit" ./cmd/audit
  build audit-worker "$ROOT/audit" ./cmd/audit-worker
  local common
  common="AUDIT_ISSUER=http://localhost:8080 AUDIT_JWKS_URL=http://localhost:8080/.well-known/jwks.json AUDIT_AUTH_AUDIENCE=audit"
  start_proc audit "$ROOT/audit" env PORT=9098 METRICS_ADDR=:9113 $common \
    AUDIT_IDENTITY_ADDR=localhost:9090 AUDIT_IDENTITY_INSECURE=true AUDIT_TOKEN_URL=http://localhost:8080/oauth2/token \
    AUDIT_CLIENT_ID=audit-dev AUDIT_CLIENT_SECRET="$(cat "$LOCAL/audit.secret")" \
    AUDIT_WORKSPACE_ADDR=localhost:9094 AUDIT_WORKSPACE_INSECURE=true \
    AUDIT_PSEUDONYM_KEY="$(cat "$LOCAL/audit-pseudonym.key")" \
    "$BIN/audit"
  start_proc audit-worker "$ROOT/audit" env HEALTH_ADDR=:8084 METRICS_ADDR=:9114 $common \
    AUDIT_TOKEN_URL=http://localhost:8080/oauth2/token AUDIT_CLIENT_ID=audit-dev AUDIT_CLIENT_SECRET="$(cat "$LOCAL/audit.secret")" \
    AUDIT_PSEUDONYM_KEY="$(cat "$LOCAL/audit-pseudonym.key")" \
    $([ "${WITH_COURIER:-1}" = 1 ] && echo "AUDIT_COURIER_TARGET=localhost:9091 AUDIT_COURIER_INSECURE=true") \
    "$BIN/audit-worker"
  local i
  for i in $(seq 1 50); do
    port_free 9098 || return 0
    alive audit || break
    sleep 0.2
  done
  echo "--- last lines of .local/run/audit.log" >&2
  tail -15 "$RUN/audit.log" >&2 2>/dev/null || true
  die "audit did not start listening on :9098"
}

# A fixed VAPID pair for local Web Push, so `up` needs no setup. It is public (it is in the repo): never use it
# outside this machine. Set VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY in the environment to use your own pair.
LOCAL_VAPID_PUBLIC=BC2GKhGHk_XaLFuz1kYNu1uuJqNu5vZmWN3s9azbIklwq735q9yIaGuR4dlt84enLCRRmL39t9EhR4NW2SZtT8g
LOCAL_VAPID_PRIVATE=bkcGlOVpTXzPlbsdLuAPvxV6CcZNyLm6fFaJdi1oR3I

courier() {
  check_port 9091 courier
  say "courier (gRPC 9091) and worker (health 8082, mails written to $LOCAL/mails)"
  build courier "$ROOT/courier" ./cmd/courier
  build courier-worker "$ROOT/courier" ./cmd/worker
  start_proc courier "$ROOT/courier" env PORT=9091 METRICS_ADDR=:9101 WEBHOOK_ALLOW_PRIVATE=true IDENTITY_TARGET=localhost:9090 \
    IDENTITY_TOKEN_URL=http://localhost:8080/oauth2/token IDENTITY_CLIENT_ID=courier-dev IDENTITY_CLIENT_SECRET="$(cat "$LOCAL/courier.secret")" \
    COURIER_ISSUER=http://localhost:8080 COURIER_JWKS_URL=http://localhost:8080/.well-known/jwks.json \
    VAPID_PUBLIC_KEY="${VAPID_PUBLIC_KEY:-$LOCAL_VAPID_PUBLIC}" "$BIN/courier"
  start_proc courier-worker "$ROOT/courier" env HEALTH_ADDR=:8082 METRICS_ADDR=:9102 WEBHOOK_ALLOW_PRIVATE=true MAIL_DIR="$LOCAL/mails" \
    MAIL_BRAND=MoMoFamily MAIL_LOGO_URL=http://localhost:8080/logo-mail.png \
    VAPID_PUBLIC_KEY="${VAPID_PUBLIC_KEY:-$LOCAL_VAPID_PUBLIC}" VAPID_PRIVATE_KEY="${VAPID_PRIVATE_KEY:-$LOCAL_VAPID_PRIVATE}" \
    VAPID_SUBJECT="${VAPID_SUBJECT:-mailto:dev@localhost}" "$BIN/courier-worker"
}

web() {
  need pnpm
  say "web apps (dict :3000, bill :3001, admin :3002, portal :3004, money :3005, evn :3006)"
  if [ ! -d "$ROOT/web/node_modules" ]; then
    (cd "$ROOT/web" && corepack enable >/dev/null 2>&1 || true; cd "$ROOT/web" && pnpm install)
  fi
  local app port
  for pair in dict:3000 bill:3001 admin:3002 portal:3004 money:3005 evn:3006; do
    app=${pair%%:*}; port=${pair##*:}
    check_port "$port" "$app"
    start_proc "$app" "$ROOT/web" pnpm "dev:$app"
  done
  for pair in dict:3000 bill:3001 admin:3002 portal:3004 money:3005 evn:3006; do
    wait_http "http://localhost:${pair##*:}/" "${pair%%:*}" 90
  done
}

# ---------------------------------------------------------------- commands

cmd_up() {
  local what=${1:-all}
  case "$what" in
    all|backend)
      need go
      keys
      # the services dial audit (AUDIT_ADDR) from the start; they drop events until it is there
      if [ "${WITH_AUDIT:-1}" = 1 ]; then AUDIT_FOR_SERVICES=1; fi
      db
      setup
      identity
      if [ "${WITH_AUDIT:-1}" = 1 ]; then audit; fi
      gatekeeper
      if [ "${WITH_DICTIONARY:-1}" = 1 ]; then dictionary; fi
      if [ "${WITH_COURIER:-1}" = 1 ]; then courier; fi
      if [ "${WITH_CALENDAR:-1}" = 1 ]; then calendar; CALENDAR_FOR_FINANCE=1; fi
      if [ "${WITH_BILLING:-1}" = 1 ]; then BILLING_FOR_WORKSPACE=1; fi
      if [ "${WITH_INTEGRATION:-1}" = 1 ]; then INTEGRATION_FOR_WORKSPACE=1; fi
      if [ "${WITH_FINANCE:-1}" = 1 ]; then
        if [ "${WITH_COURIER:-1}" = 1 ]; then WITH_COURIER_FOR_WORKSPACE=1; fi
        workspace; finance
      fi
      # integration needs workspace (membership); billing reads its records
      if [ "${WITH_INTEGRATION:-1}" = 1 ]; then integration; INTEGRATION_FOR_BILLING=1; fi
      # billing needs workspace and finance (and courier for its reminders); workspace asks it before a member leaves
      if [ "${WITH_BILLING:-1}" = 1 ]; then billing; fi
      ;;
  esac
  case "$what" in
    all|web) web ;;
    backend) ;;
    *) die "usage: up [backend|web]" ;;
  esac
  echo
  cmd_status
  echo
  echo "Open http://localhost:3004 (the portal: your apps, profile, password) or http://localhost:3002 (admin) and sign in as $ADMIN_EMAIL (password: SETUP_ADMIN_PASSWORD, default in scripts/local.sh)."
}

cmd_down() {
  local what=${1:-processes} names
  case "$what" in
    processes|all) names="evn money portal admin bill dict audit-worker audit billing integration courier-worker courier finance workspace calendar dictionary-worker dictionary gatekeeper identity" ;;
    web)           names="evn money portal admin bill dict" ;;
    backend)       names="audit-worker audit billing integration courier-worker courier finance workspace calendar dictionary-worker dictionary gatekeeper identity" ;;
    *) die "usage: down [web|backend|all]" ;;
  esac
  say "stopping"
  for n in $names; do stop_proc "$n"; done
  if [ "$what" = all ]; then compose down; fi
}

cmd_status() {
  printf '%-16s %-8s %s\n' NAME STATE URL
  local n url
  for e in identity:http://localhost:8080 gatekeeper:http://localhost:8081 dictionary:http://localhost:9092 dictionary-worker:http://localhost:8083 courier:http://localhost:9091 \
           courier-worker:http://localhost:8082 workspace:http://localhost:9094 calendar:http://localhost:9095 billing:http://localhost:9096 integration:http://localhost:9097 audit:http://localhost:9098 audit-worker:http://localhost:8084 finance:http://localhost:9093 money:http://localhost:3005 evn:http://localhost:3006 dict:http://localhost:3000 bill:http://localhost:3001 admin:http://localhost:3002 portal:http://localhost:3004; do
    n=${e%%:*}; url=${e#*:}
    if alive "$n"; then printf '%-16s %-8s %s\n' "$n" running "$url"; else printf '%-16s %-8s\n' "$n" stopped; fi
  done
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -q postgres; then echo "postgres/redis    running  (docker, docker-compose.yml)"; else echo "postgres/redis    stopped  (scripts/local.sh up)"; fi
}

cmd_logs() {
  if [ $# -eq 0 ]; then tail -n 20 -f "$RUN"/*.log; else tail -n 50 -f "$RUN/$1.log"; fi
}

cmd_reset() {
  read -r -p "Delete Postgres and Redis data, the local keys and the card files and audio (.local/files) in .local? [y/N] " a
  [ "$a" = y ] || exit 0
  cmd_down
  compose down -v
  rm -rf "$LOCAL/files"
  rm -f "$LOCAL"/k1.pem "$LOCAL"/mfa.key "$LOCAL"/session.key "$LOCAL"/gatekeeper.secret "$LOCAL"/workspace.secret "$LOCAL"/finance.secret "$LOCAL"/calendar.secret "$LOCAL"/billing.secret "$LOCAL"/integration.secret "$LOCAL"/integration-credential.key "$LOCAL"/audit.secret "$LOCAL"/audit-pseudonym.key
  echo "reset done; run: scripts/local.sh up"
}

case "${1:-}" in
  up)     shift; cmd_up "$@" ;;
  down)   shift; cmd_down "$@" ;;
  status) cmd_status ;;
  logs)   shift; cmd_logs "$@" ;;
  setup)  db; setup ;;
  db)     db ;;
  reset)  cmd_reset ;;
  *) sed -n '2,14p' "$0"; exit 1 ;;
esac
