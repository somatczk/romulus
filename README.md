# Romulus: homelab server configuration

Configuration for a single homelab server (ZimaCube, Ryzen 9 5950X, 128 GB RAM, GTX 1650 SUPER, Ubuntu 26.04 LTS). This repo is the source of truth: Docker Compose stacks for the host, Flux manifests for a small CI cluster running in a VM on the same machine. Merging to `master` is deploying.

## Layout

| Path | What |
|------|------|
| `stacks/<stack>/` | Compose stacks, one single-line Dockerfile per service pinning its image |
| `stacks/host.env` | Non-secret host settings shared by all stacks |
| `configs/` | Service configs mounted read-only (Traefik, Authentik blueprints, Prometheus, Alertmanager, Grafana, Loki, ...) |
| `.doco-cd.yml` | Which stacks are deployed and which secrets each one gets |
| `host/doco-cd/` | The deployer itself |
| `configs/host/etc/` | Mirror of host `/etc` files, installed by `scripts/install-crons.sh` |
| `scripts/` | Host setup, firewall, backups, snapshots, cron and systemd units |
| `clusters/`, `kubernetes/` | Flux and the CI runner cluster |
| `images/arc-runner/` | Runner image for the CI cluster |

## Stacks

| Stack | Services |
|-------|----------|
| **core** | Traefik, Docker socket proxy, Tailscale |
| **security** | CrowdSec, CrowdSec bouncer |
| **authentik** | Authentik server, worker and PostgreSQL (data under `security/authentik`) |
| **media** | Jellyfin, Sonarr, Radarr, Prowlarr, Bazarr, FlareSolverr, qBittorrent, Jellyseerr |
| **productivity** | Nextcloud, Immich, Home Assistant, with their PostgreSQL and Redis |
| **monitoring** | Prometheus, Alertmanager, Grafana, Loki, Promtail, cAdvisor, node / GPU / SMART / restic exporters, Uptime Kuma |
| **utilities** | Dozzle, speedtest-exporter, TeamSpeak, Autoheal |
| **dashboard** | Homepage |
| **keeper** | Private scheduled job; `scripts/keeper-sync.sh` pulls its script from a private repo within 5 minutes of a merge, its settings are in 1Password |
| **hydra** | Trading engine, dashboard and backtest worker ([hydra](https://github.com/somatczk/hydra)), TimescaleDB, Redis |


Authentik (`sso.${DOMAIN}`, `authentik` stack) guards every admin route: invitations, self-service password and TOTP, groups per app. First-run steps: `configs/authentik/README.md`.

## Deployment

Pull-based. [doco-cd](https://doco.cd) on the host polls `master` and deploys every stack listed in `.doco-cd.yml`; only services whose config changed are recreated. CI never touches the host.

Manual control goes through doco-cd's REST API (role `write`, no deletes), from the host:

```bash
KEY=$(op read op://romulus-deploy/doco-cd/API_KEY)
IP=$(docker inspect doco-cd --format '{{(index .NetworkSettings.Networks "doco-cd").IPAddress}}')
curl -s -H "x-api-key: $KEY" http://$IP/v1/api/runs                      # recent deployment runs
curl -s -H "x-api-key: $KEY" -X POST http://$IP/v1/api/project/media/recreate   # redeploy one stack at its recorded revision
```

- **Secrets** live in 1Password, one item per stack. doco-cd reads them through a local 1Password Connect server (no API rate limits, a rotated secret lands on the next poll); host scripts use a read-only service account. Each stack gets only the secrets it lists, each container only the variables its service maps. Nothing secret is in git.
- **Host files:** the checkout on the host is reset to `origin/master` by a systemd timer, which also re-applies the crons and the deployer.
- **Notifications:** everything goes to Telegram: deploy results (doco-cd via Apprise), Prometheus alerts (Alertmanager), Grafana alerts, and host scripts (backup, btrfs maintenance, restore test) through `notify` in `scripts/lib/env.sh`.
- **Rollback:** `git revert` on `master`.
- **Rotating a secret:** change it in 1Password; the next deploy of that stack picks it up. `HYDRA_CREDENTIAL_KEY` is the exception, see below.
- **Hydra secrets:** the hydra stack reads `HYDRA_DB_PASSWORD`, `HYDRA_CREDENTIAL_KEY` and `HYDRA_API_TOKEN` from the hydra item. `HYDRA_CREDENTIAL_KEY` is a Fernet key that encrypts the exchange API keys hydra stores in its database. Exchange keys are entered in hydra's Settings page, never in 1Password or env. Replacing `HYDRA_CREDENTIAL_KEY` with a new value makes every stored exchange key undecryptable. Rotate it as a MultiFernet list: set it to `new,old` (the first key encrypts, all keys decrypt), re-save the exchange keys in Settings, then set it to `new`.
- **Hydra network and auth:** `hydra-engine` is not on `proxy`. Traefik reaches it over `hydra-edge`, an internal network (10.10.13.0/24) whose only members are Traefik (static 10.10.13.2) and the engine (static 10.10.13.3); Prometheus scrapes it over `monitoring`. The engine trusts the `Remote-User` header (set by Authentik's trading provider; Traefik strips any client-sent one) only from `10.10.13.2/32` (`HYDRA_API__TRUSTED_PROXY_CIDRS`), and services authenticate with `Authorization: Bearer $HYDRA_API_TOKEN` (hydra item in 1Password). `.github/tests/hydra-network.sh` fails CI if anything else joins `hydra-edge` or these settings drift. `HYDRA_API__CORS_ORIGINS` is a comma list (`https://trading.${DOMAIN}`); without it the browser's mutating calls and WebSocket upgrades are refused. MCP clients reach `/mcp` without forward auth: Hydra checks an Authentik OAuth access token from the `hydra-mcp` provider itself (public client `hydra-mcp` with PKCE, members of `admins` or `hydra`; Claude Code adds it with `--client-id hydra-mcp`), and the RFC 9728 metadata under `/.well-known/oauth-protected-resource` is public so clients can find Authentik.
- **Hydra config, health and backups:** the engine image's `/app/config` is authoritative and only `${APPDATA}/hydra/config/strategies` is mounted (rw for the engine, which saves UI-built strategies; ro for the backtest worker). The engine accepts only `HYDRA_*` variables its config declares, so an unknown one stops startup. Docker probes `/livez`; `/readyz` (DB, schema at the Alembic head, feeds, supervised sessions) drives the `HydraNotReady` alert and is never a healthcheck, because autoheal would restart-loop the engine on a feed or DB blip. The first boot of a release runs Alembic migrations under an advisory lock. The nightly hydra dump is `pg_dump -Fc` (`hydra_<ts>.dump` plus a `.counts` row manifest), and the monthly restore test restores it into a throwaway TimescaleDB on the stack's pinned image and checks `alembic_version` and the row counts. `configs/prometheus/hydra-alert-rules.yml`, its promtool test and `configs/grafana/dashboards/hydra-trading.json` are byte copies of hydra main's `deploy/` (`.github/tests/hydra-sync.sh`).

### Install or rebuild a machine

    curl -fsSL https://raw.githubusercontent.com/somatczk/romulus/master/scripts/bootstrap.sh | sudo bash

- **Needs:** x86_64 Linux with systemd (tested on Ubuntu 26.04, Debian 13 and Fedora), disks mounted, an SSH key for a normal user, and the 1Password service account token, which it asks for. It installs Docker and everything else, and is safe to run again.
- **`stacks/host.env` must describe the machine** (address, router, GPU). If it does not, bootstrap changes nothing and prints the right values to commit. A second machine gets its own copy of this repo (`REPO=<url>`), where `.doco-cd.yml` lists only the stacks it runs.
- **`--restore`** (`sudo bash /DATA/stacks/scripts/bootstrap.sh --restore`) fills an empty machine from the newest restic snapshot under `${HDD}/backups`, then loads every database from its dump. Restic skips the live database folders.
- **SSH moves to port 2222, keys only.** ufw and firewalld are turned off: `scripts/firewall.sh` replaces them.

## Updates

- **Dependabot** bumps images, GitHub Actions and Kubernetes manifest images weekly, after a 7 day cooldown. Patch and minor bumps auto-merge on green CI; majors, 0.x and calendar-version minors and anything stateful (databases, Immich, Nextcloud, Paperless, Home Assistant) wait for review.
- **Renovate** covers what Dependabot can't read: Helm chart versions and Flux itself.
- **CI** runs on GitHub-hosted runners: compose and Dockerfile validation, a check that new images exist, a render of every stack with only its declared secrets, actionlint, zizmor, kubeconform and gitleaks. `master` only takes PRs with green checks.

## CI platform

Self-hosted GitHub Actions runners for a few organisations run in a single-node k3s cluster inside a KVM guest, autoscaling from zero with [Actions Runner Controller](https://github.com/actions/actions-runner-controller).

```mermaid
flowchart LR
  gh[GitHub] -- job --> listener[ARC listener]
  subgraph vm[CI VM: k3s]
    listener --> pod[runner pod + dind sidecar]
    pod --> bk[per-org BuildKit]
    pod --> mirror[Docker Hub mirror]
    eso[External Secrets] --> secret[GitHub App secret]
  end
  op[1Password] --> eso
  flux[Flux] -- reconciles --> vm
  repo[(this repo)] --> flux
```

- **GitOps:** Flux syncs `clusters/romulus` and `kubernetes/` from `master`; only the bootstrap is applied by hand. The tenants (orgs, GitHub Apps, scale sets) live in a private repo that Flux reads with a read-only deploy key.
- **Identity:** one GitHub App per organisation, no PATs. Keys reach the cluster from 1Password through External Secrets.
- **Runners:** an ephemeral pod per job with a dind sidecar, per-org cache and BuildKit, a shared Docker Hub pull-through mirror.
- **Supply chain:** the runner image is built on GitHub-hosted runners with SBOM and provenance, cosign-signed, and deployed by digest.
- **Disk:** the VM's qcow2 lives on the app SSD (`/media/SSD-Storage/vms`), next to every container's data. `create.sh` caps it at 100 MiB/s and 4000 IOPS (`virsh blkdeviotune --config`); uncapped CI I/O once starved CrowdSec until the bouncer refused every request.
- **Isolation:** the host firewall fences the VM off the LAN; NetworkPolicies keep each org namespace to itself, DNS, the mirror and the internet. dind is privileged, so all orgs on the cluster share one trust boundary: the VM is the wall between CI and the homelab, not between orgs.
- **AppArmor:** kernel 7.0.0-43 labels container children `cri-containerd.apparmor.d//&unconfined`, which containerd's generated profile refuses signals from (`kill EACCES` in node, docker, terraform). `create.sh` installs `configs/ci-vm/apparmor/cri-containerd.apparmor.d` (containerd's profile plus the stacked-peer rules) before k3s, and containerd keeps a loaded profile of that name. After editing it, from the host checkout: `ssh somatczk@192.168.122.10 'sudo tee /etc/apparmor.d/cri-containerd.apparmor.d >/dev/null && sudo apparmor_parser -r -W /etc/apparmor.d/cri-containerd.apparmor.d' < configs/ci-vm/apparmor/cri-containerd.apparmor.d`.
- **Mirror:** `registry-mirror.ci-shared:5000` proxies Docker Hub for every dind daemon and BuildKit; proxy mode rejects pushes. It pulls with the `dockerhub` item in the `romulus-ci` vault (a public-repo read-only token: any job can pull what the token can) and falls back to anonymous pulls without it.

Bootstrap: `scripts/ci-vm/create.sh` builds the VM, then a 1Password service account token goes into the cluster and `kubectl apply -k clusters/romulus` hands over to Flux.

## Security

- Port 443 is forwarded, but routes are LAN and tailnet only (`local-only` allowlist) unless they opt out: Jellyfin, Seerr and Authentik itself (`secure-public`), Homepage, Grafana, Uptime Kuma and Home Assistant (Authentik 2FA, `secure-admin-ak`), Hydra's dashboard and API (Authentik 2FA, `secure-admin-ak`) and its MCP endpoint (`secure-mcp`, OAuth checked by the app). Admin services also sit behind Authentik with 2FA.
- DNS: `*.romulus.hu` is a static Cloudflare record to romulus's tailnet IP (100.78.135.62); the gateway's DDNS publishes only the public hosts. A new host is unreachable from the internet unless it is added there.
- Going public takes two edits: put the router on `secure-admin-ak@file` alone here, and add its host to the public list and the DDNS `DOMAINS` in the gateway's own repo. CI (`.github/tests/traefik-exposure.sh`) fails any router that is neither LAN/tailnet-only nor behind Authentik and is not on its short exception list, and any Traefik port published on IPv6 (it would bypass `local-only`).
- Default-deny firewall, including published container ports (443 and TeamSpeak only from outside the LAN). Most service networks are internal; the CI VM reaches the internet only, no private range, and containers cannot reach the LAN, the tailnet or the host beyond three ports.
- CrowdSec in front of Traefik, also fed by Authentik's failed logins, TLS 1.3 only, HSTS everywhere.
- Containers reach the Docker API only through read-only socket proxies.

## Storage and backups

- NVMe for the OS and Docker, SSD (btrfs) for app data, HDD (btrfs) for media and backups.
- Nightly database dumps plus an encrypted restic backup of all app data except the live Postgres data directories (the dumps cover them; a running database's files are not a consistent copy). Retention: 7 daily, 4 weekly, 6 monthly, 1 yearly.
- btrfs snapshots: hourly on the SSD, daily on the HDD.
- Monthly automated restore test, weekly `restic check`, scheduled scrub and balance. A stale or failed backup alerts through Prometheus.

## GPU

The GTX 1650 SUPER (4 GB) is shared by Jellyfin (NVENC/NVDEC transcoding) and Immich machine learning. CI runners don't get the GPU.
