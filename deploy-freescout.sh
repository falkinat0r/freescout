#!/usr/bin/env bash
# FreeScout deployment for srvdocker-core (Ubuntu 24.04, Docker Compose).
# Usage: sudo bash deploy-freescout.sh [install]
# After installation: sudo freescoutctl help
set -Eeuo pipefail
umask 077

ROOT=/opt/freescout
BACKUPS=/opt/freescout-backups
CTL=/usr/local/sbin/freescoutctl
LOCK=/run/lock/freescoutctl.lock
PROJECT=freescout
APP_REPO=ghcr.io/nfrastack/container-freescout
DB_REPO=docker.io/library/mariadb
DEFAULT_APP_TAG=2.2.29-alpine
DEFAULT_DB_TAG=11.8
RETENTION=14
WAIT_SECONDS=420

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { log "FEHLER: $*"; exit 1; }
warn() { log "WARNUNG: $*"; }
ask() { local result; read -r -p "$1 [$2]: " result; printf '%s' "${result:-$2}"; }
confirm() { local answer; read -r -p "$1 [j/N]: " answer; [[ "${answer,,}" == j || "${answer,,}" == ja ]]; }
require_root() { [[ $EUID -eq 0 ]] || die "Bitte mit sudo ausführen."; }
need() { command -v "$1" >/dev/null || die "Fehlendes Programm: $1"; }
dc() { docker compose --project-name "$PROJECT" --project-directory "$ROOT" --env-file "$ROOT/.env" -f "$ROOT/compose.yaml" "$@"; }
env_get() { sed -n "s/^$1=//p" "$ROOT/.env" | head -n 1; }
env_set() {
    local key=$1 value=$2
    # Values written here are validated addresses, URLs, tags or digests.
    python3 - "$ROOT/.env" "$key" "$value" <<'PY'
import os, sys, tempfile
p,k,v=sys.argv[1:]
if "\n" in v or "\r" in v: raise SystemExit("Invalid value")
with open(p) as f: lines=f.read().splitlines()
lines=[s for s in lines if not s.startswith(k+"=")]
lines.append(k+"="+v)
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(p))
try:
    with os.fdopen(fd,"w") as f: f.write("\n".join(lines)+"\n")
    os.chmod(tmp,0o600)
    os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY
}
configured() {
    [[ -d "$ROOT" && ! -L "$ROOT" && -f "$ROOT/.env" && -f "$ROOT/compose.yaml" ]] ||
        die "Installation fehlt oder ist unvollständig. Prüfe $ROOT."
}
docker_check() {
    for prog in docker curl openssl python3 flock ip ss tar gzip sha256sum df du find; do need "$prog"; done
    docker info >/dev/null 2>&1 || die "Docker-Daemon nicht erreichbar."
    docker compose version >/dev/null || die "Docker Compose v2+ fehlt."
    [[ $(docker context show) == default ]] || die "Nur lokaler Docker-Kontext 'default' wird unterstützt."
    [[ -z "${DOCKER_HOST:-}" || ${DOCKER_HOST} == unix:///var/run/docker.sock ]] ||
        die "DOCKER_HOST verweist auf einen anderen Docker-Endpoint."
}
preflight() {
    docker_check
    local host avail_k mem_k
    host=$(hostname -s)
    if [[ $host != srvdocker-core ]]; then
        warn "Erwartet srvdocker-core, gefunden $host."
        confirm "Trotzdem auf diesem Host installieren?" || die "Abgebrochen."
    fi
    avail_k=$(df -Pk /opt | awk 'END {print $4}')
    mem_k=$(awk '/MemAvailable:/ {print $2; exit}' /proc/meminfo)
    (( avail_k >= 5*1024*1024 )) || die "Weniger als 5 GiB freier Platz unter /opt."
    (( mem_k >= 1024*1024 )) || die "Weniger als 1 GiB verfügbarer RAM."
    (( avail_k >= 10*1024*1024 )) || warn "Weniger als 10 GiB frei: Backups beobachten."
    log "Host $host, verfügbarer RAM $((mem_k/1024)) MiB, freier Platz $((avail_k/1024)) MiB."
    # DNS and registry access are verified by the actual image pulls.
}
pull_pin() {
    local ref=$1 digest
    log "Lade $ref ..."
    docker pull "$ref" >&2
    digest=$(docker image inspect "$ref" --format '{{range .RepoDigests}}{{println .}}{{end}}' | head -n1)
    [[ $digest =~ @sha256:[0-9a-f]{64}$ ]] || die "Kein gültiger Repo-Digest für $ref."
    printf '%s' "$digest"
}
validate_tag() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || die "Ungültiger Image-Tag."; }
validate_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] || die "Ungültiger Port."
    (( 10#$1 >= 1024 && 10#$1 <= 65535 )) || die "Port muss zwischen 1024 und 65535 liegen."
}
port_free() {
    local port=$1
    [[ -z $(ss -H -ltn "sport = :$port") ]] || die "TCP-Port $port ist bereits belegt."
    [[ -z $(docker ps --filter "publish=$port" -q) ]] || die "Docker nutzt TCP-Port $port bereits."
}
private_ip() {
    python3 - "$1" <<'PY'
import ipaddress,sys,json,subprocess
ip=ipaddress.IPv4Address(sys.argv[1])
allowed=[ipaddress.IPv4Network(x) for x in ["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","100.64.0.0/10","127.0.0.0/8"]]
if not any(ip in n for n in allowed): raise SystemExit("Nur private oder Loopback-IPv4-Adressen zulässig.")
local={a["local"] for i in json.loads(subprocess.check_output(["ip","-j","-4","addr","show"])) for a in i.get("addr_info",[])}
if str(ip) not in local: raise SystemExit("IP-Adresse ist nicht auf diesem Host konfiguriert.")
PY
}
valid_https() {
    python3 - "$1" <<'PY'
import re,sys,urllib.parse
s=sys.argv[1]
p=urllib.parse.urlsplit(s)
if not re.fullmatch(r"https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?",s) or not p.hostname or "." not in p.hostname or (p.port is not None and not 1<=p.port<=65535): 
    raise SystemExit("Erwartet https://hostname.example[:port] ohne Pfad.")
PY
}
tailnet_name() {
    command -v tailscale >/dev/null || return 1
    tailscale status --json 2>/dev/null | python3 -c 'import json,sys; j=json.load(sys.stdin); assert j.get("BackendState")=="Running"; print(j["Self"]["DNSName"].rstrip("."))'
}

choose_access() {
    local default_host mode tailhost https_port
    default_host=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}' || true)
    printf '\nZugriff:\n  1  SSH-Portforwarding (sicherer Start; localhost)\n  2  LAN oder Tailscale-IP direkt (HTTP, nur privates Netz)\n  3  Tailscale Serve mit HTTPS (privater Tailnet-Zugriff)\n  4  Externer HTTPS-Reverse-Proxy auf diesem Host (manuell)\n' >&2
    mode=$(ask "Variante" 1)
    BIND_IP=127.0.0.1
    TRUST_PROXY=false
    SECURE_COOKIE=false
    case "$mode" in
      1) APP_URL="http://localhost:$PORT" ;;
      2)
        BIND_IP=$(ask "Private IPv4-Adresse des Docker-Hosts" "${default_host:-127.0.0.1}")
        private_ip "$BIND_IP" || die "Keine geeignete private Host-IP."
        APP_URL="http://$BIND_IP:$PORT"
        ;;
      3)
        tailhost=$(tailnet_name 2>/dev/null) || die "Tailscale nicht verbunden. Zunächst Variante 1 nutzen."
        https_port=$(ask "Freier Tailscale-HTTPS-Port (443/8443)" 8443)
        case "$https_port" in 443) APP_URL="https://$tailhost";; 8443) APP_URL="https://$tailhost:8443";; *) die "Nur 443 oder 8443.";; esac
        valid_https "$APP_URL" || die "Ungültige HTTPS-URL."
        TRUST_PROXY=true; SECURE_COOKIE=true
        ;;
      4)
        APP_URL=$(ask "Öffentliche HTTPS-URL" "https://support.example.com")
        valid_https "$APP_URL" || die "Ungültige HTTPS-URL."
        [[ $APP_URL != *example.com* ]] || die "Bitte die tatsächliche Domain eintragen."
        TRUST_PROXY=true; SECURE_COOKIE=true
        ;;
      *) die "Unbekannte Auswahl." ;;
    esac
    ACCESS_MODE=$mode
}

write_compose() {
    cat > "$1/compose.yaml" <<'YAML'
name: freescout
services:
  db:
    image: ${DB_IMAGE:?DB_IMAGE fehlt}
    restart: unless-stopped
    stop_grace_period: 90s
    environment:
      TZ: Europe/Berlin
      MARIADB_DATABASE: freescout
      MARIADB_USER: freescout
      MARIADB_PASSWORD: ${DB_PASS:?DB_PASS fehlt}
      MARIADB_ROOT_PASSWORD: ${DB_ROOT_PASS:?DB_ROOT_PASS fehlt}
    volumes:
      - ./db:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 15s
      timeout: 5s
      retries: 20
      start_period: 60s
    logging: &small-logs
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
  app:
    image: ${APP_IMAGE:?APP_IMAGE fehlt}
    restart: unless-stopped
    stop_grace_period: 60s
    depends_on:
      db:
        condition: service_healthy
    ports:
      - "${BIND_IP:?BIND_IP fehlt}:${PORT:?PORT fehlt}:80"
    environment:
      CONTAINER_NAME: freescout
      TIMEZONE: Europe/Berlin
      DEBUG_MODE: "FALSE"
      SETUP_TYPE: AUTO
      DB_TYPE: mariadb
      DB_HOST: db
      DB_PORT: "3306"
      DB_NAME: freescout
      DB_USER: freescout
      DB_PASS: ${DB_PASS:?DB_PASS fehlt}
      ADMIN_EMAIL: ${ADMIN_EMAIL:?ADMIN_EMAIL fehlt}
      ADMIN_FIRST_NAME: Falk
      ADMIN_LAST_NAME: Admin
      ADMIN_PASS: ${ADMIN_PASS:?ADMIN_PASS fehlt}
      ENABLE_AUTO_UPDATE: "TRUE"
      APP_URL: ${APP_URL:?APP_URL fehlt}
      SCHEDULER_TYPE: service
      SCHEDULER_LOG_TYPE: console
      WORKER_LOG_TYPE: console
      FREESCOUT_APP_DEBUG: "false"
      FREESCOUT_APP_LOCALE: de
      FREESCOUT_APP_TIMEZONE: Europe/Berlin
      FREESCOUT_SESSION_SECURE_COOKIE: ${SECURE_COOKIE:-false}
      FREESCOUT_APP_TRUSTED_PROXIES: ${PROXY_IP:-unset}
      FREESCOUT_APP_X_FRAME_OPTIONS: DENY
    volumes:
      - ./data:/data
    logging: *small-logs
YAML
}

smoke() {
    local url host proto port bind code
    url=$(env_get APP_URL); port=$(env_get PORT); bind=$(env_get BIND_IP)
    proto=${url%%:*}; host=${url#*://}
    code=$(curl --noproxy '*' -s --connect-timeout 2 --max-time 8 -o /dev/null -w '%{http_code}' \
      -H "Host: $host" -H "X-Forwarded-Proto: $proto" "http://$bind:$port/login") || return 1
    [[ $code == 200 ]]
}
wait_app() {
    local until=$((SECONDS+WAIT_SECONDS))
    log "Warte auf FreeScout-Weblogin (max. $WAIT_SECONDS Sekunden)."
    while (( SECONDS < until )); do
        if smoke; then log "HTTP-Login liefert 200."; return 0; fi
        sleep 5
    done
    warn "Weblogin nicht mit HTTP 200 erreichbar. Logs:"
    dc ps >&2 || true
    dc logs --tail=80 app db >&2 || true
    return 1
}
start_stack() {
    local gateway
    dc config --quiet || return 1
    dc up -d --wait --wait-timeout 300 db >&2 || return 1
    if [[ $(env_get TRUST_PROXY) == true ]]; then
        gateway=$(docker network inspect "${PROJECT}_default" --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$') || return 1
        [[ -n "$gateway" ]] || die "Docker-Bridge-Gateway nicht gefunden."
        env_set PROXY_IP "$gateway" || return 1
    else
        env_set PROXY_IP unset || return 1
    fi
    # Only the selected, digest-pinned images are used.
    dc up -d app >&2 || return 1
    wait_app
}
print_access() {
    local port mode url https_port
    port=$(env_get PORT); mode=$(env_get ACCESS_MODE); url=$(env_get APP_URL)
    printf '\nFreeScout URL: %s\nBackend: %s:%s\n' "$url" "$(env_get BIND_IP)" "$port"
    case "$mode" in
      1) printf 'Vom PC: ssh -L %s:127.0.0.1:%s BENUTZER@TAILSCALE-IP\nDann %s im Browser öffnen.\n' "$port" "$port" "$url" ;;
      2) printf 'Nur aus dem passenden privaten Netz aufrufen. Keine Router-Portfreigabe.\n' ;;
      3) https_port=443; [[ $url != *:8443 ]] || https_port=8443
         printf 'Zuerst bestehende Tailscale-Freigaben prüfen: sudo tailscale serve status\nDann, sofern der HTTPS-Port frei ist:\n  sudo tailscale serve --bg --https=%s http://127.0.0.1:%s\nURL und Port müssen mit APP_URL übereinstimmen.\n' "$https_port" "$port" ;;
      4) printf 'HTTPS-Reverse-Proxy auf dem Host separat einrichten: Ziel 127.0.0.1:%s.\nHost und X-Forwarded-Proto=https korrekt setzen.\n' "$port" ;;
    esac
}
install_controller() {
    local src
    src=$(realpath "${BASH_SOURCE[0]}")
    if [[ $src != "$CTL" ]]; then install -m 0750 -o root -g root "$src" "$CTL"; fi
}
enable_timer() {
    need systemctl
    # Refuse to overwrite a service not generated by this tool.
    local file
    for file in /etc/systemd/system/freescout-backup.service /etc/systemd/system/freescout-backup.timer; do
        if [[ -e "$file" ]] && ! grep -Fxq '# Managed by freescoutctl' "$file"; then
            die "Fremde Systemd-Datei $file vorhanden."
        fi
    done
    cat > /etc/systemd/system/freescout-backup.service <<'UNIT'
# Managed by freescoutctl
[Unit]
Description=FreeScout consistent local backup
Requires=docker.service
After=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/freescoutctl backup
UMask=0077
TimeoutStartSec=45min
UNIT
    cat > /etc/systemd/system/freescout-backup.timer <<'UNIT'
# Managed by freescoutctl
[Unit]
Description=Daily FreeScout backup
[Timer]
OnCalendar=*-*-* 03:15:00 Europe/Berlin
RandomizedDelaySec=10m
Persistent=true
[Install]
WantedBy=timers.target
UNIT
    chmod 0644 /etc/systemd/system/freescout-backup.{service,timer}
    systemctl daemon-reload || return 1
    systemctl enable --now freescout-backup.timer
}
install_stack() {
    preflight
    if [[ -e "$ROOT" ]]; then
        configured
        warn "Vorhandene Installation: keine Zugangsdaten oder Daten werden überschrieben."
        install_controller
        start_stack || die "Start fehlgeschlagen."
        print_access
        return
    fi
    [[ -z $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT") ]] ||
        die "Compose-Projekt $PROJECT existiert bereits außerhalb $ROOT."
    [[ -z $(docker network ls -q --filter "label=com.docker.compose.project=$PROJECT") ]] ||
        die "Netzwerk des Compose-Projekts existiert bereits. Bitte zuerst prüfen."
    PORT=$(ask "HTTP-Backend-Port" 8085)
    validate_port "$PORT"; PORT=$((10#$PORT)); port_free "$PORT"
    choose_access
    local email atag app_img db_img temp
    read -r -p 'Admin-E-Mail (keine Mailbox-Verknüpfung): ' email
    [[ $email =~ ^[A-Za-z0-9._+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Ungültige E-Mail-Adresse."
    atag=$(ask "FreeScout-Image-Tag" "$DEFAULT_APP_TAG"); validate_tag "$atag"
    printf '\nInstallation: %s\nURL: %s\nBackend: %s:%s\nImage: %s:%s\nDB: MariaDB %s\n' "$ROOT" "$APP_URL" "$BIND_IP" "$PORT" "$APP_REPO" "$atag" "$DEFAULT_DB_TAG"
    confirm "Stack installieren?" || die "Abgebrochen."
    app_img=$(pull_pin "$APP_REPO:$atag")
    db_img=$(pull_pin "$DB_REPO:$DEFAULT_DB_TAG")
    temp=$(mktemp -d /opt/.freescout-setup.XXXXXX)
    (
        trap 'rm -rf -- "$temp"' EXIT
        mkdir "$temp/data" "$temp/db"
        cat > "$temp/.env" <<ENV
APP_TAG=$atag
APP_IMAGE=$app_img
DB_TAG=$DEFAULT_DB_TAG
DB_IMAGE=$db_img
DB_PASS=$(openssl rand -hex 32)
DB_ROOT_PASS=$(openssl rand -hex 32)
ADMIN_EMAIL=$email
ADMIN_PASS=$(openssl rand -hex 20)
PORT=$PORT
BIND_IP=$BIND_IP
APP_URL=$APP_URL
SECURE_COOKIE=$SECURE_COOKIE
TRUST_PROXY=$TRUST_PROXY
PROXY_IP=unset
ACCESS_MODE=$ACCESS_MODE
ENV
        chmod 0600 "$temp/.env"
        write_compose "$temp"
        mv -T -- "$temp" "$ROOT"
        trap - EXIT
    )
    install -d -m 0700 "$BACKUPS"
    install_controller
    if ! start_stack; then
        die "Installation gespeichert. Fehler beheben und install erneut ausführen (keine neuen Passwörter)."
    fi
    if [[ $(ask "Tägliches Backup um 03:15 Uhr aktivieren? (kurze Downtime; j/n)" j) =~ ^[jJ]([aA])?$ ]]; then
        enable_timer || warn "Timer nicht aktiviert. Manuell: sudo freescoutctl timer-on"
    fi
    print_access
    printf '\nErster Login: %s\nBootstrap-Passwort anzeigen: sudo freescoutctl credentials\n' "$email"
    log "Installation beendet. Mailboxen, Mail-Test und externe HTTPS-Prüfung erfolgen separat."
}

is_running() {
    local id
    id=$(dc ps -q "$1")
    [[ -n "$id" ]] && [[ $(docker inspect -f '{{.State.Running}}' "$id") == true ]]
}
archive_check() {
    local file=$1 expected actual
    [[ -f "$file" && -f "$file.sha256" ]] || die "Archiv oder Prüfsumme fehlt."
    expected=$(awk 'NR==1 {print $1}' "$file.sha256")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || die "Ungültiges Prüfsummenformat."
    actual=$(sha256sum -- "$file" | awk '{print $1}')
    [[ $actual == "$expected" ]] || die "Prüfsumme ungültig."
    gzip -t -- "$file"
    python3 - "$file" <<'PY'
import tarfile, pathlib, sys
with tarfile.open(sys.argv[1], "r:gz") as t:
    required={".env","compose.yaml","data","db"}
    seen=set()
    for m in t:
        p=pathlib.PurePosixPath(m.name)
        if p.is_absolute() or ".." in p.parts or not p.parts or p.parts[0] not in required or m.isdev():
            raise SystemExit("Unsicherer Archivpfad oder Dateityp: "+m.name)
        seen.add(p.parts[0])
    if not required <= seen: raise SystemExit("Archiv unvollständig")
PY
}
prune_backups() {
    local keep="" file
    [[ ! -f "$BACKUPS/last-preupdate" ]] || keep=$(cat "$BACKUPS/last-preupdate")
    while IFS= read -r -d '' file; do
        [[ "$file" == "$keep" ]] && continue
        rm -f -- "$file" "$file.sha256"
    done < <(find "$BACKUPS" -maxdepth 1 -type f -name 'freescout-*.tar.gz' -mtime "+$((RETENTION-1))" -print0)
}
make_backup() (
    # Subshell: restore original running state on any failure.
    set -Eeuo pipefail
    local policy=${1:-restart} app_was=false db_was=false file partial bytes free db_id
    configured
    [[ -d "$ROOT/data" && -d "$ROOT/db" && ! -L "$ROOT/data" && ! -L "$ROOT/db" ]] ||
        die "Datenverzeichnisse fehlen oder sind Symlinks."
    install -d -m 0700 "$BACKUPS"
    bytes=$(du -sb "$ROOT/data" "$ROOT/db" | awk '{s+=$1} END{print s}')
    free=$(df -PB1 "$BACKUPS" | awk 'END{print $4}')
    (( free > bytes + 256*1024*1024 )) ||
        die "Zu wenig freier Speicher für ein konservativ dimensioniertes Backup."
    file="$BACKUPS/freescout-$(date -u +%Y%m%dT%H%M%SZ)-$$.tar.gz"
    partial="$file.partial"
    if is_running app; then app_was=true; fi
    if is_running db; then db_was=true; fi
    recover() {
        local rc=$?
        trap - EXIT
        rm -f -- "$partial"
        if [[ $policy == restart || $rc -ne 0 ]]; then
            if [[ $db_was == true ]]; then dc up -d --wait --wait-timeout 300 db >&2 || rc=1; fi
            if [[ $app_was == true ]]; then dc up -d app >&2 && wait_app || rc=1; fi
        fi
        exit "$rc"
    }
    trap recover EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    log "Stoppe FreeScout und MariaDB für konsistentes Backup."
    dc stop -t 90 app >&2
    dc stop -t 90 db >&2
    ! is_running app && ! is_running db || die "Container noch aktiv."
    if [[ $db_was == true ]]; then
        db_id=$(dc ps -aq db)
        [[ -n "$db_id" && $(docker inspect -f '{{.State.ExitCode}}' "$db_id") == 0 ]] ||
            die "MariaDB wurde nicht sauber heruntergefahren. Kein Kaltbackup erstellt."
    fi
    # Cold physical copy, including FreeScout config, key, modules and uploads.
    tar --numeric-owner -C "$ROOT" -czf "$partial" .env compose.yaml data db
    gzip -t "$partial"
    mv -- "$partial" "$file"
    (cd "$BACKUPS" && sha256sum "$(basename "$file")" > "$(basename "$file").sha256")
    archive_check "$file"
    log "Backup geprüft: $file"
    printf '%s\n' "$file"
)
backup_cmd() {
    local file
    file=$(make_backup restart)
    prune_backups
    printf '%s\n' "$file"
}
update_cmd() {
    configured
    local tag=${1:-} image snapshot
    [[ -n "$tag" ]] || die "Tag angeben, z.B. freescoutctl update 2.2.29-alpine; zuerst Release Notes prüfen."
    validate_tag "$tag"
    log "Der DB-Stand bleibt unverändert. Kein automatischer Major-Upgrade."
    image=$(pull_pin "$APP_REPO:$tag")
    if [[ $image == "$(env_get APP_IMAGE)" ]]; then log "Image-Digest bereits aktiv."; return; fi
    confirm "FreeScout aktualisieren? Das Backup beinhaltet eine kurze Downtime." || die "Abgebrochen."
    snapshot=$(make_backup stop)
    printf '%s\n' "$snapshot" > "$BACKUPS/last-preupdate"
    env_set APP_TAG "$tag"; env_set APP_IMAGE "$image"
    if ! start_stack; then
        dc stop -t 90 app db >&2 || true
        die "Update nicht erfolgreich. Rückkehr: sudo freescoutctl rollback (Stand vor Update; aktuelle Daten werden separat bewahrt)."
    fi
    log "Update erfolgreich. Rollback-Archiv: $snapshot"
}
restore_cmd() {
    local file=${1:-} stage previous="" expected free
    [[ -n "$file" ]] || die "Archivpfad angeben."
    file=$(realpath -- "$file")
    archive_check "$file"
    # Only use backups made by this script and held in a trusted location.
    expected=$(python3 - "$file" <<'PY'
import sys,tarfile
with tarfile.open(sys.argv[1],"r:gz") as t: print(sum(m.size for m in t if m.isfile()))
PY
)
    free=$(df -PB1 /opt | awk 'END{print $4}')
    (( free > expected+256*1024*1024 )) || die "Zu wenig Platz für parallele Wiederherstellung."
    warn "Wiederherstellung setzt FreeScout auf den Archivzeitpunkt zurück. Spätere Änderungen sind dann nicht mehr aktiv."
    warn "Der aktuelle Datenstand bleibt als freescout.retired.* unter /opt erhalten."
    confirm "Verifiziertes, selbst erstelltes Backup $file wiederherstellen?" || die "Abgebrochen."
    stage=$(mktemp -d /opt/.freescout-restore.XXXXXX)
    if ! tar --numeric-owner -xzf "$file" -C "$stage"; then
        warn "Extraktion fehlgeschlagen; aktueller Stack unberührt. Staging: $stage"; return 1
    fi
    [[ -d "$stage/data" && -d "$stage/db" && -f "$stage/.env" && -f "$stage/compose.yaml" ]] ||
        die "Unvollständige Extraktion: $stage"
    chmod 0600 "$stage/.env"
    if [[ -e "$ROOT" ]]; then
        configured
        dc down --timeout 90 >&2
        previous="$ROOT.retired.$(date -u +%Y%m%dT%H%M%SZ).$$"
        mv -T -- "$ROOT" "$previous"
    else
        [[ -z $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT") ]] ||
            die "Fremdes Compose-Projekt vorhanden."
    fi
    if ! mv -T -- "$stage" "$ROOT"; then
        [[ -z "$previous" ]] || mv -T -- "$previous" "$ROOT"
        die "Restore-Verzeichnis konnte nicht aktiviert werden."
    fi
    if ! start_stack; then
        warn "Restore-Start fehlgeschlagen. Aktueller bzw. vorheriger Stand: $ROOT / ${previous:-keiner}."
        dc stop -t 90 app db >&2 || true
        return 1
    fi
    install_controller
    [[ -z "$previous" ]] || log "Vorheriger Stand aufbewahrt unter $previous (manuell prüfen und später löschen)."
    log "Restore-Weblogin erreichbar. Teste zusätzlich Mailboxen, Login und Anhänge."
    print_access
}
rollback_cmd() {
    [[ -f "$BACKUPS/last-preupdate" ]] || die "Kein Pre-Update-Backup vermerkt."
    restore_cmd "$(cat "$BACKUPS/last-preupdate")"
}
access_cmd() {
    configured
    PORT=$(env_get PORT)
    BIND_IP="" APP_URL="" TRUST_PROXY=false SECURE_COOKIE=false ACCESS_MODE=""
    choose_access
    confirm "Neue URL $APP_URL aktivieren? HTTPS-Proxy muss separat passen." || die "Abgebrochen."
    local snapshot
    snapshot=$(make_backup stop)
    env_set BIND_IP "$BIND_IP"; env_set APP_URL "$APP_URL"
    env_set TRUST_PROXY "$TRUST_PROXY"; env_set SECURE_COOKIE "$SECURE_COOKIE"; env_set ACCESS_MODE "$ACCESS_MODE"
    if ! start_stack; then die "Konfiguration fehlgeschlagen. Restore: sudo freescoutctl restore $snapshot"; fi
    print_access
}
uninstall_cmd() {
    configured
    confirm "Nur FreeScout-Container und Compose-Netzwerk entfernen? Daten und Backups bleiben erhalten." || die "Abgebrochen."
    if command -v systemctl >/dev/null && [[ -f /etc/systemd/system/freescout-backup.timer ]] && grep -Fxq '# Managed by freescoutctl' /etc/systemd/system/freescout-backup.timer; then
        systemctl disable --now freescout-backup.timer
    fi
    dc down --timeout 90
    log "Daten bleiben unter $ROOT, Backups unter $BACKUPS. 'install' startet die Installation wieder."
    warn "Falls Tailscale Serve oder Reverse Proxy eingerichtet wurde: separat deaktivieren."
}
doctor_cmd() {
    docker_check
    printf '\nHost\n'; hostnamectl || true
    printf '\nRAM / Disk\n'; free -h; df -h /opt
    printf '\nDocker\n'; docker version --format '{{.Server.Version}}'; docker compose version
    printf '\nDNS\n'; getent ahostsv4 ghcr.io | head -n2 || true; getent ahostsv4 registry-1.docker.io | head -n2 || true
    printf '\nTailscale\n'; if command -v tailscale >/dev/null; then tailscale ip -4 || true; else echo 'Tailscale nicht installiert.'; fi
    if [[ -f "$ROOT/.env" && -f "$ROOT/compose.yaml" ]]; then
        dc ps; print_access
        if smoke; then echo 'Login HTTP 200'; else echo 'Login nicht erreichbar'; fi
        du -sh "$ROOT" "$BACKUPS" 2>/dev/null || true
        systemctl list-timers freescout-backup.timer --no-pager || true
    fi
}
help_cmd() {
    cat <<'HELP'
FreeScout Deployment und Wartung
  install                   Neuinstallation / bestehende Installation starten
  doctor                    Host, DNS, Docker, RAM, Disk und Dienst prüfen
  status                    Containerstatus und Zugriff
  logs [app|db]             Letzte Logs verfolgen
  credentials               Bootstrap-Zugang anzeigen (nach Änderung nicht aktuell)
  start | stop | restart    Nur diesen Stack steuern
  backup                    Konsistentes, geprüftes lokales Kaltbackup
  backups                   Lokale Backups auflisten
  timer-on | timer-off      Tägliches Backup aktivieren/deaktivieren
  update TAG                App-Image laden, Backup, Update; DB bleibt gepinnt
  rollback                  Auf letztes Pre-Update-Backup zurücksetzen
  restore ARCHIV            Vertrauenswürdiges Backup wiederherstellen
  access                    URL/Zugriffsart mit Backup ändern
  uninstall                 Stack entfernen, alle Daten behalten
  help                      Diese Hilfe
HELP
}
main() {
    local cmd=${1:-install}
    [[ $cmd != help && $cmd != --help && $cmd != -h ]] || { help_cmd; return; }
    require_root
    need flock
    mkdir -p /run/lock
    case "$cmd" in
      doctor|status|logs|credentials|backups) ;; # Read-only: do not block nightly backups.
      *)
        exec 9>"$LOCK"
        flock -n 9 || die "Eine andere FreeScout-Wartung läuft bereits."
        ;;
    esac
    docker_check
    case "$cmd" in
      install) install_stack ;;
      doctor) doctor_cmd ;;
      status) configured; dc ps; print_access; if smoke; then log "Login erreichbar."; else warn "Login nicht erreichbar."; fi ;;
      logs) configured; case "${2:-app}" in app|db) dc logs --tail=120 -f "${2:-app}";; *) die "Nur app oder db.";; esac ;;
      credentials) configured; printf 'E-Mail: %s\nBootstrap-Passwort: %s\nNach Passwortänderung im Webinterface ist dieser Wert nicht mehr aktuell.\n' "$(env_get ADMIN_EMAIL)" "$(env_get ADMIN_PASS)" ;;
      start) configured; start_stack ;;
      stop) configured; dc stop -t 90 app; dc stop -t 90 db ;;
      restart) configured; dc stop -t 90 app; dc stop -t 90 db; start_stack ;;
      backup) configured; backup_cmd ;;
      backups) [[ ! -d "$BACKUPS" ]] || find "$BACKUPS" -maxdepth 1 -type f -name 'freescout-*.tar.gz' -printf '%TY-%Tm-%Td %TH:%TM %s Bytes %p\n' | sort -r ;;
      timer-on) configured; install_controller; enable_timer ;;
      timer-off) if [[ -f /etc/systemd/system/freescout-backup.timer ]] && grep -Fxq '# Managed by freescoutctl' /etc/systemd/system/freescout-backup.timer; then systemctl disable --now freescout-backup.timer; else die "Kein eigener Timer gefunden."; fi ;;
      update) update_cmd "${2:-}" ;;
      restore) restore_cmd "${2:-}" ;;
      rollback) rollback_cmd ;;
      access) access_cmd ;;
      uninstall) uninstall_cmd ;;
      *) help_cmd; die "Unbekannter Befehl: $cmd" ;;
    esac
}
main "$@"
