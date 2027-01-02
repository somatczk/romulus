#!/usr/bin/env bash
# One command from a fresh Linux machine to the whole server. Safe to run again.
#   curl -fsSL https://raw.githubusercontent.com/somatczk/romulus/master/scripts/bootstrap.sh | sudo bash
#   sudo bash /DATA/stacks/scripts/bootstrap.sh [--restore]
# --restore: fill an empty ${APPDATA} from the newest restic snapshot under ${HDD}/backups/restic-repo.
# REPO=<git url> installs from a fork: a second machine is its own repo, with its own stacks/host.env
# (address, disks, GPU) and its own .doco-cd.yml (the stacks it runs).
#
# Needs: x86_64, systemd, root, internet, an SSH key for a normal user, disks already mounted.
# Tested on Ubuntu 26.04, Debian 13 and Fedora. Asks for the romulus-deploy service account token (read-only).
# 1Password Connect also needs /DATA/doco-cd/1password-credentials.json and connect-token
# (`op connect server create`, `op connect token create`), or the same two as fields CONNECT_CREDENTIALS and
# CONNECT_TOKEN of romulus-deploy/doco-cd.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
REPO=${REPO:-https://github.com/somatczk/romulus.git}
STACKS=/DATA/stacks
DOCO=/DATA/doco-cd
RESTIC_VERSION=0.20.0
RESTIC_SHA=0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7
# sha256 of Docker's package signing keys: Ubuntu and Debian, Fedora
DOCKER_DEB_SHA=1500c1f56fa9e26b9b8f42452a553675796ade0807cdce11975eb98170b3a570
DOCKER_RPM_SHA=e6c650e0700b1bf4868b693b30761b926844befc8a0acb7ac0dd9b1faf1b7423
OP_VERSION=2.44.0
OP_SHA=1a4ee124f17d306bb280916be7cb51b0ff897944f776f2110d2d19b05b54824c

die() { echo "bootstrap: $*" >&2; exit 1; }
step() { echo "== $*"; }

# everything runs from main, so a download cut short runs nothing
main() {
    [[ ${1:-} == "" || ${1:-} == --restore ]] || die "usage: bootstrap.sh [--restore]"
    [[ $EUID -eq 0 ]] || die "run as root"
    [[ $(uname -m) == x86_64 ]] || die "x86_64 only"
    [[ -d /run/systemd/system ]] || die "needs systemd"
    # an unmounted disk would fill the root disk and look like an empty server
    local m
    for m in $(findmnt --fstab -rno TARGET | grep -E '^/(DATA|media|mnt)' || true); do
        mountpoint -q "$m" || mount "$m" || die "$m is in /etc/fstab but does not mount"
    done

    if [[ ${BASH_SOURCE[0]:-} != "$STACKS/scripts/bootstrap.sh" ]]; then
        step "checkout in $STACKS"
        command -v git >/dev/null || pkg git
        mkdir -p /DATA
        [[ -d $STACKS/.git ]] || git clone -q "$REPO" "$STACKS"
        exec bash "$STACKS/scripts/bootstrap.sh" "$@"
    fi
    set -a; source "$STACKS/stacks/host.env"; set +a

    step "packages"; packages
    step "machine matches stacks/host.env"; check_machine
    step "docker"; docker_engine
    step "secrets"; secrets
    step "docker networks"; networks
    step "folders"; folders
    [[ ${1:-} != --restore ]] || { step "restore"; restore; }
    step "crowdsec"; crowdsec
    step "schedules, host files, firewall"; host_side
    step "doco-cd: deploys every stack in .doco-cd.yml"
    docker compose --env-file "$STACKS/stacks/host.env" -f "$STACKS/host/doco-cd/compose.yml" up -d --remove-orphans
    echo "done. Progress: docker logs -f doco-cd"
}

pkg() {
    if command -v apt-get >/dev/null; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
    elif command -v dnf >/dev/null; then
        dnf install -y -q "$@" >/dev/null
    else
        die "no apt or dnf; install $* yourself"
    fi
}

packages() {
    local need=() c
    for c in curl jq unzip bzip2 iptables nft dnsmasq crontab logrotate bluetoothctl; do
        command -v "$c" >/dev/null && continue
        case $c in
            nft) need+=(nftables) ;;
            bluetoothctl) need+=(bluez) ;;
            dnsmasq) if command -v apt-get >/dev/null; then need+=(dnsmasq-base); else need+=(dnsmasq); fi ;;
            crontab) if command -v apt-get >/dev/null; then need+=(cron); else need+=(cronie); fi ;;
            iptables) if command -v apt-get >/dev/null; then need+=(iptables); else need+=(iptables-nft); fi ;;
            *) need+=("$c") ;;
        esac
    done
    (( ${#need[@]} == 0 )) || pkg "${need[@]}"
    systemctl enable -q --now cron 2>/dev/null || systemctl enable -q --now crond
    systemctl enable -q --now bluetooth

    local tmp; tmp=$(mktemp -d)
    if ! command -v restic >/dev/null; then
        curl -fsSLo "$tmp/restic.bz2" "https://github.com/restic/restic/releases/download/v${RESTIC_VERSION}/restic_${RESTIC_VERSION}_linux_amd64.bz2"
        echo "$RESTIC_SHA  $tmp/restic.bz2" | sha256sum -c --quiet -
        bunzip2 "$tmp/restic.bz2" && install -m 755 "$tmp/restic" /usr/local/bin/restic
    fi
    if ! command -v op >/dev/null; then
        curl -fsSLo "$tmp/op.zip" "https://cache.agilebits.com/dist/1P/op2/pkg/v${OP_VERSION}/op_linux_amd64_v${OP_VERSION}.zip"
        echo "$OP_SHA  $tmp/op.zip" | sha256sum -c --quiet -
        unzip -qo "$tmp/op.zip" op -d "$tmp" && install -m 755 "$tmp/op" /usr/local/bin/op
    fi
    rm -rf "$tmp"
}

check_machine() {
    local dev ip cidr router gpu=runc bad=0
    read -r router dev < <(ip -o -4 route show default | awk '{for(i=1;i<NF;i++){if($i=="via")v=$(i+1);if($i=="dev")d=$(i+1)}; print v,d; exit}')
    ip=$(ip -o -4 route get "$router" | sed -E 's/.* src ([0-9.]+).*/\1/;q')
    cidr=$(ip -o -4 route show dev "$dev" proto kernel scope link | awk -v ip="$ip" '$0 ~ "src " ip {print $1; exit}')
    ! nvidia-smi -L >/dev/null 2>&1 || gpu=nvidia
    # doco-cd deploys from REPO, the host scripts from the checkout's origin: they must be the same
    [[ $(git -C "$STACKS" config remote.origin.url) == "$REPO" ]] ||
        die "$STACKS was cloned from $(git -C "$STACKS" config remote.origin.url), but REPO in stacks/host.env is $REPO"
    [[ "$ip $cidr $router" == "$LAN_IP $LAN_CIDR $ROUTER_IP" ]] || bad=1
    [[ $GPU_RUNTIME == "$gpu" || $GPU_RUNTIME == runc ]] || bad=1
    (( bad == 0 )) || die "stacks/host.env describes another machine. Commit these values to this machine's repo, then run again:
LAN_IP=$ip
LAN_CIDR=$cidr
ROUTER_IP=$router
GPU_RUNTIME=$gpu
GPU_COUNT=$([[ $gpu == nvidia ]] && echo 1 || echo 0)"
    [[ $GPU_RUNTIME == runc ]] || command -v nvidia-container-runtime >/dev/null ||
        die "install nvidia-container-toolkit (https://docs.nvidia.com/datacenter/cloud-native/container-toolkit), or set GPU_RUNTIME=runc"
    # host_side switches SSH to keys only
    local uid home shell key=""
    while IFS=: read -r _ _ uid _ _ home shell; do
        [[ $uid != 0 && $shell == */*sh && -s $home/.ssh/authorized_keys ]] && key=1
    done < /etc/passwd
    [[ $key ]] || die "no user except root has ~/.ssh/authorized_keys; SSH becomes key-only and would lock you out"
}

# from Docker's signed package repository; its keys are pinned below
install_docker() {
    local id codename key
    # shellcheck disable=SC1091
    id=$(. /etc/os-release; echo "$ID"); codename=$(. /etc/os-release; echo "${VERSION_CODENAME:-}")
    key=$(mktemp)
    curl -fsSLo "$key" "https://download.docker.com/linux/$id/gpg"
    sha256sum "$key" | grep -qE "^($DOCKER_DEB_SHA|$DOCKER_RPM_SHA) " || die "Docker's signing key for $id is not the pinned one"
    if command -v apt-get >/dev/null; then
        install -D -m 644 "$key" /etc/apt/keyrings/docker.asc
        echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$id $codename stable" > /etc/apt/sources.list.d/docker.list
    else
        rpm --import "$key"
        curl -fsSLo /etc/yum.repos.d/docker-ce.repo "https://download.docker.com/linux/$id/docker-ce.repo"
    fi
    rm -f "$key"
    pkg docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

docker_engine() {
    local want=/etc/docker/daemon.json tmp
    tmp=$(mktemp)
    jq --arg ip "$LAN_IP" --arg rt "$GPU_RUNTIME" '."metrics-addr" = "\($ip):9323"
        | if $rt == "nvidia" then . else del(."default-runtime", .runtimes) end' "$STACKS/docker/daemon.json" > "$tmp"
    if ! cmp -s <(jq -S . "$want" 2>/dev/null) <(jq -S . "$tmp"); then
        [[ ! -e $want ]] || die "$want differs from docker/daemon.json. Changing it restarts every container: compare, then remove $want and run again"
        install -D -m 644 "$tmp" "$want"
        ! systemctl is-active -q docker || systemctl restart docker
    fi
    rm -f "$tmp"
    command -v docker >/dev/null || install_docker
    systemctl enable -q --now docker
    docker compose version >/dev/null || die "docker compose plugin missing"
}

secrets() {
    install -d -m 700 "$DOCO" "$DOCO/data"
    if [[ ! -s $DOCO/op-token ]]; then
        local t; read -rsp "1Password service account token (romulus-deploy): " t < /dev/tty; echo
        ( umask 077; printf '%s\n' "$t" > "$DOCO/op-token" )
    fi
    OP_SERVICE_ACCOUNT_TOKEN=$(<"$DOCO/op-token"); export OP_SERVICE_ACCOUNT_TOKEN
    local ref
    while read -r ref; do
        op read "$ref" >/dev/null || die "cannot read $ref; if the token is wrong, delete $DOCO/op-token and run again"
    done < <(grep -hoE 'op://[^ ]+' "$STACKS/.doco-cd.yml" | sort -u)
    # no `|| die` after the group: that would switch off set -e inside it and let an empty secret through
    (   umask 077
        get() { op read "op://romulus-deploy/$1" || die "cannot read romulus-deploy/$1 (Connect's two files: see the top of this script)"; }
        put() { printf '%s\n' "$2" > "$DOCO/$1.new"; mv "$DOCO/$1.new" "$DOCO/$1"; }
        tg_token=$(get shared/TELEGRAM_BOT_TOKEN)
        tg_chat=$(get shared/TELEGRAM_CHAT_ID)
        # notify in lib/env.sh reads this, so alerts need no vault access
        printf '%s\n%s\n' "$tg_token" "$tg_chat" > "$DOCO/telegram"
        # written in place: doco-cd has it bind-mounted
        printf 'tgram://%s/%s\n' "$tg_token" "$tg_chat" > "$DOCO/apprise-urls"
        [[ -s $DOCO/git-token ]] || { v=$(get doco-cd/GIT_TOKEN); put git-token "$v"; }
        [[ -s $DOCO/api-keys ]] || { v=$(get doco-cd/API_KEY); put api-keys "- key: $v"$'\n'"  role: write"; }
        [[ -s $DOCO/connect-token ]] || { v=$(get doco-cd/CONNECT_TOKEN); put connect-token "$v"; }
        [[ -s $DOCO/1password-credentials.json ]] || { v=$(get doco-cd/CONNECT_CREDENTIALS); put 1password-credentials.json "$v"; }
        # scripts/keeper-sync.sh pulls the keeper's code with these
        if stacks | grep -qx keeper; then
            [[ -s $DOCO/keeper-repo ]] || { v=$(get keeper/KEEPER_REPO); put keeper-repo "$v"; }
            [[ -s $DOCO/keeper-key ]] || { v=$(get keeper/KEEPER_DEPLOY_KEY); put keeper-key "$v"; }
            [[ -s $DOCO/github-known-hosts ]] || { v=$(curl -fsSL https://api.github.com/meta | jq -er '.ssh_keys[] | "github.com \(.)"'); put github-known-hosts "$v"; }
        fi
    )
    chown 999 "$DOCO/1password-credentials.json"  # opuser in the Connect images
}

networks() {
    local net internal subnet got flag
    # name, internal, subnet: the firewall (hardening-firewall.sh) keys on these subnets
    while read -r net internal subnet; do
        if docker network inspect "$net" >/dev/null 2>&1; then
            got=$(docker network inspect "$net" --format '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}}{{end}}')
            [[ $got == "$internal $subnet" ]] || die "network $net is '$got', expected '$internal $subnet'"
        else
            flag=(); [[ $internal == true ]] && flag=(--internal)
            docker network create "${flag[@]}" --subnet "$subnet" "$net" >/dev/null
        fi
    done <<'NETS'
proxy false 10.10.5.0/24
monitoring true 10.10.1.0/24
db-immich true 10.10.2.0/24
db-nextcloud true 10.10.3.0/24
media true 10.10.6.0/24
socket true 10.10.7.0/24
hydra-edge true 10.10.13.0/24
hydra false 10.10.14.0/24
ai false 10.10.15.0/24
NETS
}

# compose for one stack of .doco-cd.yml with its own secrets, as doco-cd runs it: stack NAME ARGS...
stack() {
    local name=$1 k ref; shift
    (   while read -r k ref; do
            v=$(op read "$ref"); export "$k=$v"
        done < <(awk -v s="stacks/$name" '/^---/{on=0} $1=="working_dir:"{on=($2==s)} on && $2 ~ /^op:/{sub(":","",$1); print $1,$2}' "$STACKS/.doco-cd.yml")
        docker compose --project-directory "$STACKS/stacks/$name" -f "$STACKS/stacks/$name/compose.yml" \
            -p "$name" --env-file "$STACKS/stacks/host.env" "$@" )
}

stacks() { awk '$1=="working_dir:"{sub("stacks/","",$2); print $2}' "$STACKS/.doco-cd.yml"; }

# Every folder the stacks mount. Existing ones are left alone: the databases own theirs.
folders() {
    local s dir owner
    for s in $(stacks); do
        stack "$s" config --format json | jq -r '.services[].volumes[]? | select(.type=="bind") | .source'
    done | sort -u | grep -E "^($APPDATA|$HDD|/DATA/cache)/" | while read -r dir; do
        [[ ! -e $dir ]] || continue
        # images that run as a fixed user and cannot fix the ownership themselves
        case ${dir#"$APPDATA"/} in
            */acme.json) install -D -m 600 -o "$PUID" -g "$PGID" /dev/null "$dir"; continue ;;
            security/authentik/data|media/jellyseerr) owner=1000:1000 ;;
            monitoring/loki) owner=10001:10001 ;;
            monitoring/prometheus/data) owner=65534:65534 ;;
            utilities/teamspeak) owner=9987:$PGID ;;
            *) owner=$PUID:$PGID ;;
        esac
        mkdir -p "$dir" && chown "$owner" "$dir"
    done
    mkdir -p /var/lib/node_exporter/textfile_collector "$HDD/backups/restic-repo"
}

# ${APPDATA} from restic, then each database from its dump: restic skips the live database folders
restore() {
    local dumps=$APPDATA/backups/db-dumps f
    [[ -z $(docker ps -q) ]] || die "containers are running; --restore is for a new machine"
    [[ -z $(find "$APPDATA" -type f -size +0 -print -quit) ]] || die "$APPDATA already has files in it; empty it first if they are from an earlier --restore that failed"
    RESTIC_PASSWORD=$(op read op://romulus-deploy/backup/RESTIC_PASSWORD); export RESTIC_PASSWORD
    export RESTIC_REPOSITORY=$HDD/backups/restic-repo RESTIC_CACHE_DIR=/var/cache/restic
    # labels belong to the machine, and SELinux refuses to drop them; the TeamSpeak database comes from its dump
    restic restore "latest:$APPDATA" --target "$APPDATA" --exclude-xattr security.selinux --exclude /utilities/teamspeak-db
    newest() { find "$dumps" -maxdepth 1 -name "$1_2*.$2" -size +0 | sort | tail -1; }
    # a new database runs a private server first and restarts; only the real one answers on TCP. STACK SERVICE
    start_db() {
        stack "$1" up -d --build --quiet-pull "$2"
        for _ in {1..120}; do
            docker exec "$2" sh -c 'if command -v pg_isready >/dev/null; then pg_isready -q -h 127.0.0.1; else mariadb-admin ping -s -h 127.0.0.1; fi' >/dev/null 2>&1 && return 0
            sleep 2
        done
        die "$2 did not start"
    }
    # backups made before 2026-12-23 have no roles file; the app's own login is in its config
    nextcloud_roles() {
        local roles conf=$APPDATA/productivity/nextcloud/html/config/config.php
        roles=$(newest nextcloud-roles sql)
        if [[ $roles ]]; then cat "$roles"; return; fi
        conf_value() { sed -n "s/^ *'$1' => '\(.*\)',\$/\1/p" "$conf"; }
        printf "CREATE ROLE \"%s\" LOGIN CREATEDB PASSWORD '%s';\n" "$(conf_value dbuser)" "$(conf_value dbpassword)"
    }
    # NAME STACK CONTAINER CLIENT...: starts the database alone, loads the newest dump, stops it
    load() {
        local name=$1 stack=$2 container=$3; shift 3
        stacks | grep -qx "$stack" || return 0
        f=$(newest "$name" sql); [[ $f ]] || die "no $name dump in the backup"
        start_db "$stack" "$container"
        [[ $name != nextcloud ]] || nextcloud_roles | docker exec -i "$container" psql -q -U nextcloud nextcloud 2>&1 | grep -v 'role "nextcloud" already exists' || true
        docker exec -i "$container" "$@" < "$f" >/dev/null
        stack "$stack" rm -sf "$container"
        echo "loaded ${f##*/}"
    }
    load nextcloud productivity nextcloud-db psql -q -v ON_ERROR_STOP=1 -U nextcloud nextcloud
    load immich productivity immich-db psql -q -v ON_ERROR_STOP=1 -U immich immich
    load authentik authentik authentik-postgresql psql -q -v ON_ERROR_STOP=1 -U authentik authentik
    # shellcheck disable=SC2016  # expands in the container
    load teamspeak utilities teamspeak-db sh -c 'exec mariadb -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"'
    if stacks | grep -qx hydra; then
        f=$(newest hydra dump); [[ $f ]] || die "no hydra dump in the backup"
        start_db hydra hydra-timescaledb
        local sql=(docker exec -i hydra-timescaledb psql -q -v ON_ERROR_STOP=1 -U hydra -d hydra)
        # a dump loads only into the extension version it came from, which can be older than the image's default
        local ts
        ts=$(cut -d' ' -f2 "${f%.dump}.versions"); [[ $ts =~ ^[0-9.]+$ ]] || die "no TimescaleDB version next to ${f##*/}"
        docker exec hydra-timescaledb psql -q -v ON_ERROR_STOP=1 -U hydra -d postgres \
            -c 'DROP DATABASE hydra WITH (FORCE)' -c 'CREATE DATABASE hydra TEMPLATE template0'
        "${sql[@]}" -c "CREATE EXTENSION timescaledb VERSION '$ts'" >/dev/null
        "${sql[@]}" -c 'SELECT timescaledb_pre_restore()' >/dev/null
        docker exec -i hydra-timescaledb pg_restore -U hydra -d hydra --exit-on-error --no-owner < "$f"
        "${sql[@]}" -c 'SELECT timescaledb_post_restore()' >/dev/null
        stack hydra rm -sf hydra-timescaledb
        echo "loaded ${f##*/}"
    fi
}

# The bouncer in front of every route must be known to CrowdSec, or each request gets a 403. Kept in its database.
crowdsec() {
    local known='.[] | select(.name=="traefik-bouncer")' key
    stacks | grep -qx security || return 0
    if [[ -z $(docker ps -q -f name=^crowdsec$) ]]; then
        # crowdsec exits when it cannot reach docker through the socket proxy
        stack core up -d --build --quiet-pull socket-proxy
        stack security up -d --build --quiet-pull --wait crowdsec
    fi
    docker exec crowdsec cscli bouncers list -o json | jq -e "$known" >/dev/null && return 0
    key=$(op read op://romulus-deploy/security/CROWDSEC_BOUNCER_API_KEY)
    docker exec crowdsec cscli bouncers add traefik-bouncer -k "$key" >/dev/null
}

host_side() {
    # backup.sh runs at 03:00 local time, inside doco-cd's no-deploy window, which is in $TZ
    if [[ $(timedatectl show -p Timezone --value) != "$TZ" ]]; then
        timedatectl set-timezone "$TZ"
        systemctl try-restart cron crond 2>/dev/null || true
    fi
    if [[ -z $(swapon --noheadings) && ! -e /DATA/swapfile ]]; then
        ( umask 077; fallocate -l 8G /DATA/swapfile ) && mkswap -q /DATA/swapfile && swapon /DATA/swapfile &&
            echo '/DATA/swapfile none swap sw 0 0' >> /etc/fstab || echo "no swap file (needs ext4 or xfs), skipped"
    fi
    # Fedora: SELinux allows sshd on 22 only
    if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then
        command -v semanage >/dev/null || pkg policycoreutils-python-utils
        semanage port -a -t ssh_port_t -p tcp 2222 2>/dev/null || semanage port -m -t ssh_port_t -p tcp 2222
    fi
    install -m 644 "$STACKS"/scripts/systemd/romulus-stacks-sync.{service,timer} /etc/systemd/system/
    bash "$STACKS/scripts/install-crons.sh" >/dev/null
    # keys only, port 2222 (configs/host/etc/ssh); the open session survives the restart
    install -d -m 755 /run/sshd
    sshd -t
    if systemctl is-active -q ssh.socket; then systemctl restart ssh.socket; else systemctl reload-or-restart ssh 2>/dev/null || systemctl reload-or-restart sshd; fi
    # ours first, then the distribution's off (two would block each other's ports), then ours again: stopping
    # one of those can flush shared chains
    systemctl restart homelab-firewall.service
    local f
    for f in ufw firewalld; do
        systemctl is-active -q "$f" || continue
        echo "turning off $f, scripts/firewall.sh replaces it"
        systemctl disable -q --now "$f"
        systemctl restart homelab-firewall.service
    done
    systemctl enable -q --now romulus-stacks-sync.timer
}

main "$@"
