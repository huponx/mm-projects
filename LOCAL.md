# Run everything locally

Postgres, Redis, identity, gatekeeper, courier (+ worker) and the three web apps on one machine. Every command is
run from this folder (the root of the workspace) unless it says `cd`. Use one terminal per long running process.

Needs: Docker, Go (see `go.mod` of each service), Node 20 with `corepack` (pnpm), `openssl`.

## Quick start (one command)

```sh
make up              # Postgres + Redis + schema, identity-setup, identity, gatekeeper, the three web apps
make status          # what runs and the URLs
make logs            # follow the logs (make logs N=gatekeeper for one; N=dictionary-worker for the export jobs and the cleanup)
make down            # stop all processes; make down-backend / make down-web stop only one side;
                     # make down-all also stops the Postgres/Redis containers
```

Then open http://localhost:3002 and sign in as `admin@example.com` with `Correct-Horse-Battery-9` (override with
`SETUP_ADMIN_PASSWORD=... make up` the first time). Other targets: `make backend` (no web apps), `make web` (only the
web apps), `make setup` (re-run `identity-setup`), `make reset` (wipe database and keys), `make test`, and
`WITH_COURIER=0 make up` to leave courier and its worker out (they run by default; every mail is written to
`.local/mails/`). It is `scripts/local.sh` underneath: it builds
the Go binaries into `.local/bin`, keeps keys in `.local/`, and writes pid files and logs to `.local/run/`. The manual
steps below are what it automates.

To try the export of a long list in parts (an export job) without typing words: `make dict-seed` adds saved words to
a user (`N=60` words of `KB=20` kilobytes each, `EMAIL=admin@example.com`; they are named `seedword1`, ... and go straight
into the database), `make dict-testdata-status` shows them and the export jobs of the user, and `make dict-unseed`
deletes the words, the jobs and the part files in `.local/files/exports`. The service refuses a synchronous export above
`DICTIONARY_EXPORT_SYNC_MAX` words (default 2000; it is the default of the admin setting "Max words of an export at once", which wins once saved) and a part of a job is split above the size of the admin setting "max size of
an export part" (`DICTIONARY_EXPORT_PART_MAX_BYTES` until an admin chooses, 3 MiB), so start the backend with small values to
see several parts with few words: `DICTIONARY_EXPORT_SYNC_MAX=20 DICTIONARY_EXPORT_PART_MAX_BYTES=65536 make backend`. To try
large parts (the file is streamed through gatekeeper), start it with `DICTIONARY_EXPORT_PART_MAX_BYTES_CEILING=52428800`, choose
25 MiB under Dictionary > Export in the admin app and seed with `make dict-seed KB=60`.

## Ports

| What | Port | Notes |
| --- | --- | --- |
| Postgres | 5432 | db `app`, user/password `postgres` |
| Redis | 6379 | |
| identity HTTP (OAuth/OIDC, sign in pages) | 8080 | default; issuer `http://localhost:8080` |
| identity gRPC (admin API) | 9090 | default; called by the gateway |
| gatekeeper (the gateway the web apps call) | 8081 | what `apps/*/public/config.js` points at |
| dictionary gRPC (`make up` starts it; `WITH_DICTIONARY=0` skips it) | 9092 | `PORT` (`DICTIONARY_ISSUER`, `DICTIONARY_JWKS_URL`, `DICTIONARY_FILES_DIR=.local/files`; see `dictionary/.env.example`) |
| dictionary-worker health (export jobs and cleanup; started with dictionary, without it an export job stays queued) | 8083 | `HEALTH_ADDR` (`DICTIONARY_FILES_DIR=.local/files`, the `DICTIONARY_EXPORT_*` of the API) |
| workspace gRPC (personal and family workspaces, members, invitations; `make up` starts it, `WITH_FINANCE=0` skips it) | 9094 | `PORT` (`WORKSPACE_ISSUER`, `WORKSPACE_JWKS_URL`, `WORKSPACE_WEB_ORIGIN`; see `workspace/.env.example`) |
| finance gRPC (accounts, ledger, budgets, debts, reports; started with workspace) | 9093 | `PORT` (`FINANCE_ISSUER`, `FINANCE_JWKS_URL`, `FINANCE_WORKSPACE_ADDR`; see `finance/.env.example`) |
| calendar gRPC (the days off of each country, shared by the apps; `make up` starts it, `WITH_CALENDAR=0` skips it) | 9095 | `PORT` (`CALENDAR_ISSUER`, `CALENDAR_JWKS_URL`; see `calendar/.env.example`) |
| billing gRPC (bills to pay and to collect, recurring templates, payments linked to finance; also runs its worker; `make up` starts it, `WITH_BILLING=0` skips it) | 9096 | `PORT` (`BILLING_ISSUER`, `BILLING_JWKS_URL`, `BILLING_WORKSPACE_ADDR`, `BILLING_FINANCE_ADDR`, `BILLING_IDENTITY_ADDR`, `BILLING_CLIENT_ID=billing-dev`; see `billing/.env.example`). workspace gets `WORKSPACE_BILLING_ADDR=localhost:9096` for the guard that refuses `bills_must_transfer` |
| integration gRPC (provider connections: users link provider accounts, a worker pulls their data into normalized records, apps such as billing read them; also runs its worker; `make up` starts it, `WITH_INTEGRATION=0` skips it; setup and provider definitions: [`integration/docs/SETUP.md`](integration/docs/SETUP.md)) | 9097 | `PORT` (`INTEGRATION_ISSUER`, `INTEGRATION_JWKS_URL`, `INTEGRATION_AUTH_AUDIENCE`, `INTEGRATION_WORKSPACE_ADDR`, `INTEGRATION_IDENTITY_ADDR`, `INTEGRATION_CLIENT_ID=integration-dev`, `INTEGRATION_CREDENTIAL_KEYS` from `.local/integration-credential.key`). billing gets `BILLING_INTEGRATION_ADDR=localhost:9097` |
| audit gRPC (the audit trail: user, workspace, billing, finance and dictionary actions, retention, exports, alerts; `make up` starts it, `WITH_AUDIT=0` skips it) | 9098 | `PORT` (`AUDIT_ISSUER`, `AUDIT_JWKS_URL`; see `audit/.env.example`) |
| audit-worker health (stream consumer, purge by retention, exports, alerts, chain check; started with audit) | 8084 | `HEALTH_ADDR` |
| courier gRPC (notifications, optional) | 9091 | `PORT` (default 9090, see below) |
| courier worker health (optional) | 8082 | `HEALTH_ADDR` (default `:8081`, see below) |
| web `dict` / `bill` / `admin` / `portal` / `money` / `evn` | 3000 / 3001 / 3002 / 3004 / 3005 / 3006 | Vite dev servers |

Every process serves Prometheus metrics on its own `METRICS_ADDR` (the default `:9100` would collide), `curl localhost:<port>/metrics`:

| Process | Metrics port |
| --- | --- |
| courier / courier worker | 9101 / 9102 |
| identity | 9103 |
| gatekeeper | 9104 |
| dictionary / dictionary-worker | 9105 / 9106 |
| finance / workspace | 9107 / 9108 |
| calendar / billing | 9110 / 9111 |
| integration | 9112 |
| audit / audit-worker | 9113 / 9114 |

identity and gatekeeper use their defaults for the other ports. The defaults of courier (gRPC 9090, worker health 8081) collide with
identity and the gateway, so `courier/.env.example` moves them to 9091 and 8082 (this guide sets them explicitly too).
The test scripts use their own ports (identity 18080/19090, gatekeeper 18081, web e2e 18180/19190/18082/13002,
UI 13000) and never touch the ones above, so a tests run and this stack can be up together.

## 1. Postgres, Redis and the schema

```sh
docker compose up --build -d   # at the repo root (or `make db`): Postgres, Redis, then Flyway migrate
```

`make reset` (or `docker compose down -v` at the repo root) resets everything. All services below read the database with these
variables, export them in every terminal that starts a Go service:

```sh
export ENV=local POSTGRES_HOST=localhost POSTGRES_DB=app POSTGRES_USER=postgres POSTGRES_PASSWORD=postgres \
       POSTGRES_SSLMODE=disable REDIS_HOST=localhost
```

## 2. Keys, one time

Kept in `.local/` (do not commit it):

```sh
mkdir -p .local
openssl ecparam -name prime256v1 -genkey -noout -out .local/k1.pem
echo "k1:$(openssl rand -base64 32)" > .local/mfa.key
echo "k1:$(openssl rand -base64 32)" > .local/session.key
```

## 3. identity

Environment shared by the server and `identity-setup` (put it in a file and `source` it if you prefer):

```sh
export IDENTITY_ISSUER=http://localhost:8080
export IDENTITY_SIGNING_KEY_FILE=$PWD/.local/k1.pem IDENTITY_SIGNING_KEY_ID=k1
export IDENTITY_MFA_KEY=$(cat .local/mfa.key)
export SETUP_ADMIN_PASSWORD='Correct-Horse-Battery-9'
# passkeys: the RP ID is the host without the port, so the sign in pages (8080), the portal (3004) and the admin app (3002)
# share it; the default (the issuer host, also localhost) already works, the origins are listed to make it explicit
export IDENTITY_WEBAUTHN_RP_ID=localhost IDENTITY_WEBAUTHN_ORIGINS=http://localhost:8080,http://localhost:3004,http://localhost:3002
# optional, to get the reset / welcome / registration mails as files through courier (step 6); empty: the links are logged
# export COURIER_TARGET=localhost:9091
```

First admin and the client of the gateway (once; `identity-setup` talks straight to Postgres, it is the same program the Job runs in the cluster):

```sh
cd identity
echo "$(openssl rand -hex 16)" > ../.local/gatekeeper.secret      # the client secret is chosen here, not printed
export GATEKEEPER_CLIENT_SECRET=$(cat ../.local/gatekeeper.secret)
# keep_password: sign in with SETUP_ADMIN_PASSWORD as it is (a real setup forces a change at the first sign in)
SETUP_CONFIG='{"admin":{"email":"admin@example.com","keep_password":true},
  "clients":[{"id":"gatekeeper-dev","type":"confidential","resource":"gatekeeper","secret_env":"GATEKEEPER_CLIENT_SECRET",
    "redirect_uris":["http://localhost:8081/auth/callback"],
    "post_logout_uris":["http://localhost:3000/","http://localhost:3001/","http://localhost:3002/","http://localhost:3004/","http://localhost:3005/","http://localhost:3006/"],
    "grants":["authorization_code","refresh_token","client_credentials","urn:ietf:params:oauth:grant-type:token-exchange"]}],
  "exchange_policies":[{"client":"gatekeeper-dev","audience":"identity","max_depth":1}]}' \
  go run ./cmd/identity-setup
```

Add an app origin later by running it again with the extra URI in `post_logout_uris` (existing URIs are kept; the admin is skipped because one exists).

Defaults need no `HTTP_PORT`/`PORT` exports; identity listens on 8080 (HTTP) and 9090 (gRPC).

Start the server (keep it running):

```sh
# the sign in pages are the React app web/apps/auth: build it once, identity serves the build
(cd web && corepack enable && pnpm install && pnpm --filter @huponx/auth build)
cd identity && IDENTITY_UI_DIR=$PWD/../web/apps/auth/dist go run ./cmd/identity   # http://localhost:8080/healthz
```

## 4. gatekeeper (the gateway)

The routes are those of the chart (`gatekeeper/routes.yaml`: identity admin API, used by the
`admin` app). `make routes` writes `routes.local.yaml` from it with the upstream `localhost:9090`, identity's gRPC port:

```sh
cd gatekeeper
make routes
ENV=local PORT=8081 \
GATEKEEPER_PUBLIC_URL=http://localhost:8081 \
GATEKEEPER_UI_ORIGINS=http://localhost:3000,http://localhost:3001,http://localhost:3002,http://localhost:3004,http://localhost:3005,http://localhost:3006 \
GATEKEEPER_ROUTES_FILE=$PWD/routes.local.yaml \
GATEKEEPER_IDENTITY_ISSUER=http://localhost:8080 \
GATEKEEPER_CLIENT_ID=gatekeeper-dev GATEKEEPER_CLIENT_SECRET=$(cat ../.local/gatekeeper.secret) \
GATEKEEPER_AUDIENCE=gatekeeper \
GATEKEEPER_SESSION_KEY=$(cat ../.local/session.key) \
  go run ./cmd/gatekeeper                  # http://localhost:8081/healthz
```

`ENV=local` is required here: without it gatekeeper refuses to start (`GATEKEEPER_PUBLIC_URL must be https outside
ENV=local`, because outside local the session cookie is `Secure`). It is already exported if you ran the `export` block
of step 1 in this terminal; the explicit `ENV=local` above makes the command work in a fresh one.

`GATEKEEPER_UI_ORIGINS` must list every web app origin (CORS with cookies), and each one must be a post logout URI
of the client (step 3). The browser, the apps and the gateway are all on `localhost`, so the session cookie works
over plain http (`ENV=local`).

## 5. Web apps

Install once:

```sh
cd web
corepack enable          # gives you the pnpm pinned by packageManager
pnpm install
```

Each app is its own Vite dev server on its own port. Start the ones you need, **one terminal per app**, from `web`:

| App | Command | URL | What it is |
| --- | --- | --- | --- |
| `admin` | `pnpm dev:admin` | http://localhost:3002 | identity administration: users, roles, clients, exchange policies, MFA |
| `dict` | `pnpm dev:dict` | http://localhost:3000 | dictionary: look words up (English or English-Vietnamese), save words, export an Anki deck (needs `dictionary:word:read` / `dictionary:word:write` and the dictionary service) |
| `money` | `pnpm dev:money` | http://localhost:3005 | personal and family finance: accounts, transactions, transfers, budgets, debts, reports, with a workspace switcher (needs `finance:ledger:read` / `finance:ledger:write`, `workspace:workspace:read` / `workspace:workspace:write` and the finance and workspace services; the role `member` has them) |
| `evn` | `pnpm dev:evn` | http://localhost:3006 | electricity usage read from the `integration` service (consumer name `evn`; needs a connected EVN source) |
| `bill` | `pnpm dev:bill` | http://localhost:3001 | same frame for the bill service, sample page `Invoices` |
| `portal` | `pnpm dev:portal` | http://localhost:3004 | the root domain: the apps of the user (Dict for `member`, Bill for `billing`), profile, change password, MFA and passkeys (the RP ID is `localhost`, so a passkey made on `localhost:3004` also signs in on `localhost:8080`). `make up` turns registration on (`IDENTITY_REGISTRATION_ENABLED`): "Create an account" on the sign in page, the link to set the password is in the log of identity |

`make dev-admin`, `make dev-dict`, `make dev-bill`, `make dev-evn` and `make dev-portal` do the same.

The sign in pages (`web/apps/auth`) are not one of these: identity serves their build (step 3). To change them with hot
reload run `pnpm dev:auth` (http://localhost:3003, it proxies `/auth-api` to identity on 8080) and open the page there.

Or all three at once in a single terminal (output is interleaved):

```sh
pnpm dev:dict & pnpm dev:bill & pnpm dev:admin
```

Stop them with Ctrl+C (and `kill %1 %2` for the background ones).

Open an app: you are sent to the identity login page (`admin@example.com` / the bootstrap password), then back to
the app. The cookie session belongs to the gateway, so signing in on one app signs you in on the others too
(same `localhost`).

- **Ports are fixed** (`strictPort`): 3000, 3001, 3002, 3004, 3005 and 3006 are the origins registered in step 3 (post logout URIs)
  and in `GATEKEEPER_UI_ORIGINS` (step 4). If a port is taken Vite stops instead of choosing another one, because
  another port would be an unknown origin (CORS and logout would fail).
- **`dict` talks to the dictionary service** (`/api/dictionary/...`, `make up` starts it; restart gatekeeper after
  adding the service so it loads the routes). The menu and the buttons need `dictionary:word:read` (look up, list)
  and `dictionary:word:write` (save, delete, export): the admin has `*`; for another user create a role with
  `dictionary:word:*` in the admin app. Audio plays straight from the dictionary sources (CSP `media-src`), or from an uploaded file (`blob:`).
  Editing a card and its images or audio need `dictionary:word:write`; the images and the audio files are files in `.local/files/images` and `.local/files/audio` (set by
  `make up` as `DICTIONARY_FILES_DIR`; `make reset` deletes them with the database). After a proto change
  (new RPCs and routes) restart gatekeeper so it loads the new `descriptors.binpb`: `make down-backend && make backend`.
  `make web` runs Vite, which has no CSP, so `blob:` images work there; to try the real CSP (`img-src ... blob:`)
  build the apps and serve them through nginx (`web/build/nginx`).
- **`bill` is a frame.** Its menu entry (`Invoices` needs `bill:invoice:read`) only appears for a user with that
  permission, and its page calls `/api/bill/invoices`, which no service backs yet, so the gateway answers 404 and
  the page shows it.
- **`API_BASE`** of each app is in `apps/<app>/public/config.js` (`http://localhost:8081`, the gateway of step 4).

## 6. courier (on by default in `make up`)

The notification service: the mails of identity (welcome, password reset, MFA notices, registration request, approval and
rejection), the bell of the web apps (inbox, realtime over SSE), the settings of the users, Telegram, webhooks, browser
notifications and the admin screens (templates, announcements, delivery log). Locally nothing is sent: the worker writes
each mail as `.local/mails/<UTC time>_<to>_<subject>.html` plus a `.txt` next to it (`MAIL_DIR`); open the HTML in a
browser to read it and click the link. Without courier identity only logs the links when `ENV=local` and
`COURIER_TARGET` is empty.

`scripts/local.sh up` starts everything, with what courier needs already wired: the shared database (the `courier_*`
tables come from `db-migration`, so start it with the schema of step 1), the client `courier-dev` (roles `service_registrar` and `user_directory`, policies `courier-dev -> identity` and
`gatekeeper -> courier`; courier signs in to identity with its client credentials, like in a cluster, and registers its
permissions), `COURIER_ISSUER` and `COURIER_JWKS_URL`, metrics on 9101 (courier) and 9102 (worker), and `WEBHOOK_ALLOW_PRIVATE=true`.
By hand:

```sh
# Redis and PostgreSQL are already running (step 1)
cd courier
export IDENTITY_TARGET=localhost:9090 IDENTITY_TOKEN_URL=http://localhost:8080/oauth2/token IDENTITY_CLIENT_ID=courier-dev \
       IDENTITY_CLIENT_SECRET="$(cat ../.local/courier.secret)" COURIER_ISSUER=http://localhost:8080 COURIER_JWKS_URL=http://localhost:8080/.well-known/jwks.json
PORT=9091 METRICS_ADDR=:9101 WEBHOOK_ALLOW_PRIVATE=true go run ./cmd/courier   # gRPC, open to services because ENV=local
HEALTH_ADDR=:8082 METRICS_ADDR=:9102 WEBHOOK_ALLOW_PRIVATE=true MAIL_DIR="$PWD/../.local/mails" go run ./cmd/worker
```

Set `COURIER_TARGET=localhost:9091` in identity (step 3) and restart it. Without `MAIL_DIR` the worker needs
SMTP (a local catcher such as MailHog on 1025 works) or `TELEGRAM_BOT_TOKEN`. Telegram needs also
`TELEGRAM_BOT_USERNAME` (courier) and Web Push the keys of `go run ./cmd/courierctl vapid`; the admin screens work with
the local admin (`*`). See `courier/README.md` for all variables, `courier/docs/setup-notification.md` for the
step by step guide and `courierctl` to send a test message.

## 7. Check it works

```sh
curl -s localhost:8080/healthz; curl -s localhost:8081/healthz        # both answer ok
curl -si -H 'Origin: http://localhost:3002' localhost:8081/auth/me | head -5   # 401 + CORS headers: not signed in
```

In the browser, sign in at http://localhost:3002, create a role, then create a user without roles, sign out and in
as that user: no menu entries and `GET /api/roles` answers 403.

## Tests

| Where | Command |
| --- | --- |
| identity | `cd identity && make test` and `POSTGRES_PASSWORD=postgres make e2e` |
| gatekeeper | `cd gatekeeper && go test ./...` and `scripts/e2e.sh` (needs the Postgres variables of step 1) |
| courier | `cd courier && go test ./...` |
| web | `cd web && make ci` (lint, typecheck, test, build) |
| admin UI against the real backend | `cd web && make e2e` (starts its own identity, gatekeeper and built admin app on separate ports; needs `pnpm exec playwright install chromium` once) |

The e2e scripts use their own ports (see the table above), so they can run while this stack is up.

## Troubleshooting

- **`GATEKEEPER_PUBLIC_URL must be https outside ENV=local`**: `ENV=local` is not set in that terminal (identity, courier and gatekeeper all need it for plain http).
- **`address already in use`**: another process holds the port (see the table). Check with `lsof -i :<port>`; courier needs the 9091/8082 of step 6, not its defaults.
- **Login loops or `bad_state`**: open the apps on `localhost`, not `127.0.0.1`, and clear the cookies of `localhost`.
- **CORS error in the console**: the origin of the app is not in `GATEKEEPER_UI_ORIGINS` (restart the gateway after changing it).
- **403 on every admin call**: the user has no role with the `identity:*` permissions; the bootstrap admin has them.
- **`exchange` / `access_denied` in the gateway log**: run the `exchange set --audience identity` of step 3 for the client the gateway uses.
- **Logout fails**: the app origin must be a post logout URI of the client (`client add-uri`).
- **Go build cannot find `gocommon` / `protogen`**: the services expect sibling checkouts through `go.work` or `replace`; see the README of the service.
