#!/usr/bin/env bash
# Runs traefik-exposure.py on the repo (must pass) and on fixtures that each expose hydra or the Traefik API (must fail).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHECK="$HERE/traefik-exposure.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

python3 "$CHECK" "$ROOT" --min-routers 20 --require-static || { echo "FAIL repo exposes a router or has too few"; FAILS=$((FAILS + 1)); }

expect_exposed() {
  local name=$1 dir="$TMP/$1"
  mkdir -p "$dir"
  if out=$(python3 "$CHECK" "$dir" "${@:2}" 2>&1); then
    echo "FAIL $name: check passed but should flag"; echo "$out"; FAILS=$((FAILS + 1))
  else
    echo "ok   $name flagged: $(grep -c '::error::' <<< "$out") router(s)"
  fi
}

mkdir -p "$TMP/old-metrics-router/stacks/hydra"
cat > "$TMP/old-metrics-router/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-api.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-api.middlewares: "secure-admin-ak@file"
      traefik.http.routers.hydra-metrics.rule: "Host(`trading.${DOMAIN}`) && (Path(`/health`) || Path(`/metrics`))"
      traefik.http.routers.hydra-metrics.middlewares: "secure@file"
YML
expect_exposed old-metrics-router

# D5 pins: the allowlisted hydra-mcp router must keep its secure-mcp chain contents and its /mcp rule scope
mkdir -p "$TMP/mcp-chain-hollowed/stacks/hydra" "$TMP/mcp-chain-hollowed/configs/traefik/dynamic"
cat > "$TMP/mcp-chain-hollowed/configs/traefik/dynamic/middlewares.yml" <<'YML'
http:
  middlewares:
    secure-mcp:
      chain:
        middlewares:
          - secure-headers
          - mcp-rate-limit
YML
cat > "$TMP/mcp-chain-hollowed/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-mcp.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/mcp`)"
      traefik.http.routers.hydra-mcp.entrypoints: "websecure"
      traefik.http.routers.hydra-mcp.middlewares: "secure-mcp@file"
YML
expect_exposed mcp-chain-hollowed

mkdir -p "$TMP/mcp-rule-broadened/stacks/hydra" "$TMP/mcp-rule-broadened/configs/traefik/dynamic"
cat > "$TMP/mcp-rule-broadened/configs/traefik/dynamic/middlewares.yml" <<'YML'
http:
  middlewares:
    secure-mcp:
      chain:
        middlewares:
          - crowdsec-bouncer
          - secure-headers
          - mcp-rate-limit
YML
cat > "$TMP/mcp-rule-broadened/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-mcp.rule: "Host(`trading.${DOMAIN}`)"
      traefik.http.routers.hydra-mcp.entrypoints: "websecure"
      traefik.http.routers.hydra-mcp.middlewares: "secure-mcp@file"
YML
expect_exposed mcp-rule-broadened

mkdir -p "$TMP/mcp-chain-missing/stacks/hydra"
cat > "$TMP/mcp-chain-missing/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-mcp.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/mcp`)"
      traefik.http.routers.hydra-mcp.entrypoints: "websecure"
      traefik.http.routers.hydra-mcp.middlewares: "secure-mcp@file"
YML
expect_exposed mcp-chain-missing

# the public OAuth metadata router stays scoped to the RFC 9728 path
mkdir -p "$TMP/mcp-metadata-broadened/stacks/hydra" "$TMP/mcp-metadata-broadened/configs/traefik/dynamic"
cat > "$TMP/mcp-metadata-broadened/configs/traefik/dynamic/middlewares.yml" <<'YML'
http:
  middlewares:
    secure-mcp:
      chain:
        middlewares:
          - crowdsec-bouncer
          - secure-headers
          - mcp-rate-limit
YML
cat > "$TMP/mcp-metadata-broadened/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-mcp-metadata.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/.well-known`)"
      traefik.http.routers.hydra-mcp-metadata.entrypoints: "websecure"
      traefik.http.routers.hydra-mcp-metadata.middlewares: "secure-mcp@file"
YML
expect_exposed mcp-metadata-broadened

# Google Home's route to Home Assistant: only the two POST paths, only behind the rate-limited chain
ha_google() {
  mkdir -p "$TMP/$1/configs/traefik/dynamic"
  cp "$ROOT/configs/traefik/dynamic/middlewares.yml" "$TMP/$1/configs/traefik/dynamic/"
  printf 'http:\n  routers:\n    homeassistant-google:\n      rule: "%s"\n      entrypoints: [websecure]\n      service: homeassistant\n      middlewares: ["%s"]\n' \
    "$2" "$3" > "$TMP/$1/configs/traefik/dynamic/homeassistant.yml"
  expect_exposed "$1"
}
# shellcheck disable=SC2016
ha_google ha-google-broadened 'Host(`home.romulus.hu`) && PathPrefix(`/api`)' secure-mcp@file
# shellcheck disable=SC2016
ha_google ha-google-no-rate-limit 'Host(`home.romulus.hu`) && Method(`POST`) && (Path(`/auth/token`) || Path(`/api/google_assistant`))' secure-public@file

# the Authentik chain counts as auth only while it keeps the identity-header strip and the forward auth
mkdir -p "$TMP/ak-chain-hollowed/stacks/hydra" "$TMP/ak-chain-hollowed/configs/traefik/dynamic"
cat > "$TMP/ak-chain-hollowed/configs/traefik/dynamic/middlewares.yml" <<'YML'
http:
  middlewares:
    secure-admin-ak:
      chain:
        middlewares:
          - crowdsec-bouncer
          - secure-headers
YML
cat > "$TMP/ak-chain-hollowed/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-api.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-api.middlewares: "secure-admin-ak@file"
YML
expect_exposed ak-chain-hollowed

mkdir -p "$TMP/ak-chain-missing/stacks/hydra"
cat > "$TMP/ak-chain-missing/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-api.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-api.middlewares: "secure-admin-ak@file"
YML
expect_exposed ak-chain-missing

# Authelia's chain is retired: a route still on it counts as unauthenticated
mkdir -p "$TMP/authelia-chain-retired/stacks/hydra"
cat > "$TMP/authelia-chain-retired/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-api.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-api.middlewares: "secure-admin@file"
YML
expect_exposed authelia-chain-retired

mkdir -p "$TMP/list-labels-catchall/stacks/other"
cat > "$TMP/list-labels-catchall/stacks/other/compose.yml" <<'YML'
services:
  proxy-shim:
    labels:
      - traefik.enable=true
      - traefik.http.routers.shim.rule=Host(`shim.${DOMAIN}`)
      - traefik.http.routers.shim.middlewares=secure@file
      - traefik.http.routers.shim.service=hydra-api
YML
expect_exposed list-labels-catchall

mkdir -p "$TMP/default-router/stacks/hydra"
cat > "$TMP/default-router/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
YML
expect_exposed default-router

# D5's split: the trader is internal-only — no Traefik exposure, not even an authenticated router
mkdir -p "$TMP/trader-router-authed/stacks/hydra"
cat > "$TMP/trader-router-authed/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-trader:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-trader.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-trader.entrypoints: "websecure"
      traefik.http.routers.hydra-trader.middlewares: "secure-admin-ak@file"
      traefik.http.services.hydra-trader.loadbalancer.server.port: "8000"
YML
expect_exposed trader-router-authed

mkdir -p "$TMP/trader-default-router/stacks/hydra"
cat > "$TMP/trader-default-router/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-trader:
    labels:
      traefik.enable: "true"
YML
expect_exposed trader-default-router

mkdir -p "$TMP/file-provider/configs/traefik/dynamic"
cat > "$TMP/file-provider/configs/traefik/dynamic/hydra.yml" <<'YML'
http:
  routers:
    probe:
      rule: "Host(`probe.example`) && Path(`/metrics`)"
      service: probe
      middlewares:
        - secure
  services:
    probe:
      loadBalancer:
        servers:
          - url: "http://hydra-engine:8000"
YML
expect_exposed file-provider

mkdir -p "$TMP/file-provider-yaml-ext/configs/traefik/dynamic"
cat > "$TMP/file-provider-yaml-ext/configs/traefik/dynamic/hydra.yaml" <<'YML'
http:
  routers:
    m:
      rule: "Host(`trading.example`) && Path(`/metrics`)"
      service: m
      middlewares:
        - secure
  services:
    m:
      loadBalancer:
        servers:
          - url: "http://hydra-engine:8000"
YML
expect_exposed file-provider-yaml-ext

mkdir -p "$TMP/file-provider-toml/configs/traefik/dynamic"
cat > "$TMP/file-provider-toml/configs/traefik/dynamic/hydra.toml" <<'TOML'
[http.routers.m]
  rule = "Path(`/metrics`)"
TOML
expect_exposed file-provider-toml

mkdir -p "$TMP/compose-yaml-ext/stacks/hydra"
cat > "$TMP/compose-yaml-ext/stacks/hydra/compose.yaml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.m.rule: "Host(`trading.${DOMAIN}`) && Path(`/metrics`)"
      traefik.http.routers.m.middlewares: "secure@file"
YML
expect_exposed compose-yaml-ext

mkdir -p "$TMP/implicit-router/stacks/hydra"
cat > "$TMP/implicit-router/stacks/hydra/compose.yml" <<'YML'
services:
  hydra-engine:
    labels:
      traefik.enable: "true"
      traefik.http.routers.hydra-api.rule: "Host(`trading.${DOMAIN}`) && PathPrefix(`/api`)"
      traefik.http.routers.hydra-api.middlewares: "secure-admin-ak@file"
      traefik.http.routers.m.entrypoints: "websecure"
YML
expect_exposed implicit-router

mkdir -p "$TMP/mixed-case-keys/stacks/other"
cat > "$TMP/mixed-case-keys/stacks/other/compose.yml" <<'YML'
services:
  shim:
    labels:
      Traefik.Enable: "true"
      Traefik.HTTP.Routers.Shim.Rule: "Host(`shim.${DOMAIN}`) && Path(\"/metrics\")"
      Traefik.HTTP.Routers.Shim.Middlewares: "secure@file"
YML
expect_exposed mixed-case-keys

mkdir -p "$TMP/api-insecure/configs/traefik"
cat > "$TMP/api-insecure/configs/traefik/traefik.yml" <<'YML'
api:
  dashboard: true
  insecure: true
YML
expect_exposed api-insecure

mkdir -p "$TMP/api-insecure-string/configs/traefik"
cat > "$TMP/api-insecure-string/configs/traefik/traefik.yml" <<'YML'
API:
  Insecure: "TRUE"
YML
expect_exposed api-insecure-string

mkdir -p "$TMP/api-insecure-cli/stacks/core"
cat > "$TMP/api-insecure-cli/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    command: ["--api.insecure=true"]
YML
expect_exposed api-insecure-cli

mkdir -p "$TMP/api-insecure-env/stacks/core"
cat > "$TMP/api-insecure-env/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    environment:
      - TRAEFIK_API_INSECURE=true
YML
expect_exposed api-insecure-env

expect_exposed static-missing --require-static

mkdir -p "$TMP/dashboard-no-login/stacks/core"
cat > "$TMP/dashboard-no-login/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.traefik.rule: "Host(`traefik.${DOMAIN}`)"
      traefik.http.routers.traefik.entrypoints: "websecure"
      traefik.http.routers.traefik.service: "api@internal"
      traefik.http.routers.traefik.middlewares: "traefik-dashboard-redirect@file,secure@file"
YML
expect_exposed dashboard-no-login

mkdir -p "$TMP/dashboard-file-provider/configs/traefik/dynamic"
cat > "$TMP/dashboard-file-provider/configs/traefik/dynamic/api.yml" <<'YML'
http:
  routers:
    dash:
      rule: "Host(`traefik.example`)"
      entrypoints:
        - websecure
      service: api@internal
      middlewares:
        - secure
YML
expect_exposed dashboard-file-provider

mkdir -p "$TMP/overview-public/stacks/core"
cat > "$TMP/overview-public/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.o.rule: "Path(`/api/overview`)"
      traefik.http.routers.o.entrypoints: "traefik-api,websecure"
      traefik.http.routers.o.service: "api@internal"
YML
expect_exposed overview-public

mkdir -p "$TMP/overview-default-entrypoints/stacks/core"
cat > "$TMP/overview-default-entrypoints/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.o.rule: "Path(`/api/overview`)"
      traefik.http.routers.o.service: "api@internal"
YML
expect_exposed overview-default-entrypoints

mkdir -p "$TMP/api-prefix-internal/stacks/core"
cat > "$TMP/api-prefix-internal/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.o.rule: "PathPrefix(`/api`)"
      traefik.http.routers.o.entrypoints: "traefik-api"
      traefik.http.routers.o.service: "api@internal"
YML
expect_exposed api-prefix-internal

mkdir -p "$TMP/overview-or-rawdata/stacks/core"
cat > "$TMP/overview-or-rawdata/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.o.rule: "Path(`/api/overview`) || Path(`/api/rawdata`)"
      traefik.http.routers.o.entrypoints: "traefik-api"
      traefik.http.routers.o.service: "api@internal"
YML
expect_exposed overview-or-rawdata

mkdir -p "$TMP/overview-rewrite/stacks/core"
cat > "$TMP/overview-rewrite/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.middlewares.rp.replacepath.path: "/api/rawdata"
      traefik.http.routers.o.rule: "Path(`/api/overview`)"
      traefik.http.routers.o.entrypoints: "traefik-api"
      traefik.http.routers.o.service: "api@internal"
      traefik.http.routers.o.middlewares: "rp@docker"
YML
expect_exposed overview-rewrite

mkdir -p "$TMP/api-port-published/stacks/core"
cat > "$TMP/api-port-published/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    build: ./traefik
    ports:
      - "443:443"
      - "0.0.0.0:8080:8080"
YML
expect_exposed api-port-published

mkdir -p "$TMP/api-port-long-syntax/stacks/core"
cat > "$TMP/api-port-long-syntax/stacks/core/compose.yml" <<'YML'
services:
  proxy:
    image: traefik:v3.7
    ports:
      - target: 8080
        published: 18080
YML
expect_exposed api-port-long-syntax

mkdir -p "$TMP/api-port-range/stacks/core"
cat > "$TMP/api-port-range/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    ports:
      - "8000-8090:8000-8090/tcp"
YML
expect_exposed api-port-range

mkdir -p "$TMP/api-port-custom/configs/traefik" "$TMP/api-port-custom/stacks/core"
cat > "$TMP/api-port-custom/configs/traefik/traefik.yml" <<'YML'
api:
  insecure: false
entryPoints:
  traefik-api:
    address: ":9000"
YML
cat > "$TMP/api-port-custom/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    ports:
      - "9000:9000"
YML
expect_exposed api-port-custom

mkdir -p "$TMP/api-host-network/stacks/core"
cat > "$TMP/api-host-network/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    network_mode: host
YML
expect_exposed api-host-network

mkdir -p "$TMP/dashboard-internal/stacks/core"
cat > "$TMP/dashboard-internal/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    labels:
      traefik.enable: "true"
      traefik.http.routers.d.rule: "Host(`dash.${DOMAIN}`)"
      traefik.http.routers.d.entrypoints: "websecure"
      traefik.http.routers.d.service: "dashboard@internal"
      traefik.http.routers.d.middlewares: "secure@file"
YML
expect_exposed dashboard-internal

expect_exposed no-routers-below-floor --min-routers 1

mkdir -p "$TMP/public-without-sso/stacks/other"
cat > "$TMP/public-without-sso/stacks/other/compose.yml" <<'YML'
services:
  app:
    labels:
      traefik.enable: "true"
      traefik.http.routers.app.rule: "Host(`app.${DOMAIN}`)"
      traefik.http.routers.app.entrypoints: "websecure"
      traefik.http.routers.app.middlewares: "secure-public@file"
YML
expect_exposed public-without-sso

mkdir -p "$TMP/file-provider-without-sso/configs/traefik/dynamic"
cat > "$TMP/file-provider-without-sso/configs/traefik/dynamic/homeassistant.yml" <<'YML'
http:
  routers:
    homeassistant:
      rule: "Host(`home.example`)"
      entrypoints: [websecure]
      service: homeassistant
      middlewares: [secure-public@file]
YML
expect_exposed file-provider-without-sso

for port in '443:443' '[::]:443:443' '443'; do
  dir="ipv6-publish-$(tr -dc 'a-z0-9' <<< "$port")"
  [[ $port == \[* ]] && dir="$dir-v6"
  mkdir -p "$TMP/$dir/stacks/core"
  printf 'services:\n  traefik:\n    ports:\n      - "%s"\n' "$port" > "$TMP/$dir/stacks/core/compose.yml"
  expect_exposed "$dir"
done

mkdir -p "$TMP/overview-internal-ok/configs/traefik" "$TMP/overview-internal-ok/stacks/core" "$TMP/overview-internal-ok/stacks/media"
cat > "$TMP/overview-internal-ok/configs/traefik/traefik.yml" <<'YML'
api:
  insecure: false
entryPoints:
  traefik-api:
    address: ":8080"
YML
cat > "$TMP/overview-internal-ok/stacks/core/compose.yml" <<'YML'
services:
  traefik:
    build: ./traefik
    ports:
      - "0.0.0.0:443:443"
    labels:
      traefik.enable: "true"
      traefik.http.routers.o.rule: "Path(`/api/overview`)"
      traefik.http.routers.o.entrypoints: "traefik-api"
      traefik.http.routers.o.service: "api@internal"
YML
cat > "$TMP/overview-internal-ok/stacks/media/compose.yml" <<'YML'
services:
  qbit:
    ports:
      - "8080:8080"
YML
if out=$(python3 "$CHECK" "$TMP/overview-internal-ok" --require-static 2>&1); then
  echo "ok   overview-internal-ok passes"
else
  echo "FAIL overview-internal-ok: check flagged a safe layout"; echo "$out"; FAILS=$((FAILS + 1))
fi

if [[ $FAILS -gt 0 ]]; then
  echo "$FAILS case(s) failed"
  exit 1
fi
echo "all traefik exposure cases pass"
