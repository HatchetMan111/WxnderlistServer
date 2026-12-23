#!/usr/bin/env bash
# =============================================================================
#  📝 Wxnderlist – Proxmox VE One-Click Installer
#  https://github.com/HatchetMan111/WxnderlistServer
#
#  Upstream: https://github.com/myobie/wxnderlist (MIT)
#  "Make and share lists" – Elixir/Phoenix + PostgreSQL 17 + Dateispeicher,
#  Web-App (Port 4000), iPhone/iPad/Mac-Apps, CLI `wx`, MCP für AI-Assistenten.
#
#  Was dieses Script tut (One-Click auf dem Proxmox-Host als root):
#   1. Legt einen unprivilegierten LXC an (Debian 13, 4 vCPU / 4 GB / 16 GB,
#      Hostname `wxnderlist`, Docker-tauglich mit nesting=1,keyctl=1, onboot=1)
#   2. Installiert Docker CE im Container (Fallback: Debian docker.io)
#   3. Holt den Quellcode (gepinnt auf den getesteten Commit) nach
#      /opt/wxnderlist/src und baut die Docker-Images:
#        wxnderlist:<sha>-pw1              (Server + lokaler Passwort-Login)
#        wxnderlist-all-in-one:<sha>-pw1  (Server + PostgreSQL 17 + /data)
#      Der kleine lokale Patch ergänzt E-Mail+Passwort-Login für den Admin
#      (Upstream ist passwortlos / E-Mail-Code und ohne SMTP nicht nutzbar).
#   4. Startet den All-in-One-Container per systemd (Restart=always,
#      Port 4000, Volume `wxnderlist-data`, Host-Adresse `WX_HOST=<CT-IP>`)
#   5. Legt den Admin an (--email, Default admin@wxnderlist.local), erzeugt
#      ein zufälliges Passwort und zeigt E-Mail + Passwort in der Erfolgsmeldung
#   6. Richtet ein tägliches Backup (Datenbank + Dateien, 03:00, 14 Stück)
#      nach /opt/wxnderlist/backups ein und verifiziert Service + HTTP-UI
#
#  Aufruf (auf dem Proxmox-Host, als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 150 --email du@example.com
#    ... " --ip 192.168.1.50/24 --gateway 192.168.1.1 --port 4000 --memory 6144
#    ... " --update | --status | --uninstall [--yes] | --debug | --help
# =============================================================================

set -Eeuo pipefail

# ── Metadaten ──────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.1.0"
APP_TITLE="Wxnderlist"
APP_NAME="wxnderlist"
CT_HOSTNAME="wxnderlist"
UPSTREAM_OWNER="myobie"
UPSTREAM_REPO="wxnderlist"
UPSTREAM_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
# Gepinnter Upstream-Commit für die Erstinstallation (Stand 2026-12-22).
PINNED_REF="a02522bcff902652dcb5af6e9ad6c2927c524197"
WX_REF="${WX_REF:-}"              # leer = Install: PINNED_REF, Update: main
APP_DIR="/opt/wxnderlist"
DATA_VOLUME="wxnderlist-data"
LOCAL_PATCH_ID="pw1"              # lokaler Patch: E-Mail+Passwort-Login
DEFAULT_ADMIN_EMAIL="admin@wxnderlist.local"
APP_PORT_DEFAULT=4000
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)"'
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
TMP_DIR=""

# ── CT-Konfiguration (Defaults, per Umgebungsvariable / Flag überschreibbar) ─
CT_ID="${CTID:-}"
CT_HOSTNAME_OVERRIDE=""          # nur per --hostname (HOSTNAME-Env meiden)
CT_CORES="${CPU:-4}"             # Elixir-Release + Rust-NIF + Node-Build im Docker
CT_MEMORY="${RAM:-4096}"         # Build braucht ~3-4 GB; Laufzeit ~1 GB
CT_SWAP="${SWAP:-2048}"
CT_ROOTFS="${DISK:-16}"          # Docker-Images + Build-Cache + Postgres-Daten
CT_STORAGE="${STORAGE:-}"
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_STATIC_IP="${STATIC_IP:-}"
CT_GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY="${SSHKEY:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
UI_PORT="${PORT:-$APP_PORT_DEFAULT}"
PORT_EXPLICIT=0
if [[ -n "${PORT:-}" ]]; then PORT_EXPLICIT=1; fi
ADMIN_EMAIL="${ADMIN_EMAIL:-}"
HOST_OVERRIDE="${WX_HOST_OVERRIDE:-}"
HOST_OVERRIDE_SET=0

# ── Aktionen ────────────────────────────────────────────────────────────────
UPDATE=false
STATUS_CHECK=false
UNINSTALL=false
FORCE_RECREATE=false
ASSUME_YES=false
NON_INTERACTIVE=false
DEBUG=false
if [[ "${YES:-0}" == "1" ]]; then ASSUME_YES=true; fi
if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then NON_INTERACTIVE=true; fi

# ── Farben & Ausgabe ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; NC=""
fi
info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Log & Cleanup ───────────────────────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
: > "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true   # Summary enthält Admin-Passwort → root-only
exec > >(tee -a "$LOG_FILE") 2>&1

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

on_error() {
  local ec=$1 line=$2 cmd=$3
  err "Installer-Fehler – Exit-Code ${ec} in Zeile ${line}"
  err "Fehlgeschlagener Befehl: ${cmd}"
  if [[ -f "$LOG_FILE" ]]; then
    info "Letzte Logzeilen (${LOG_FILE}):"
    tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
  fi
  if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
    info "Container-Logs (CT ${CT_ID}):"
    pct exec "$CT_ID" -- sh -c '
      echo "--- systemctl status wxnderlist ---"
      systemctl status wxnderlist --no-pager 2>/dev/null | tail -n 15 || true
      echo "--- journalctl -u wxnderlist (letzte 30) ---"
      journalctl -u wxnderlist --no-pager -n 30 2>/dev/null || true
      echo "--- docker ps -a ---"
      docker ps -a 2>/dev/null || true
      echo "--- docker logs wxnderlist (letzte 40) ---"
      docker logs --tail 40 wxnderlist 2>&1 || true
      echo "--- tail wxnderlist-setup.log ---"
      tail -n 25 /var/log/wxnderlist-setup.log 2>/dev/null || true
      echo "--- tail wxnderlist-build.log ---"
      tail -n 25 /var/log/wxnderlist-build.log 2>/dev/null || true
    ' 2>/dev/null | sed 's/^/    /' || true
    info "Container ${CT_ID} wurde NICHT gelöscht. Inspektion: pct enter ${CT_ID}"
  fi
  info "Vollständiges Log: ${LOG_FILE}"
  if ! $DEBUG; then
    info "Für vollen Trace erneut mit --debug starten."
  fi
  exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# Volle bash -x-Trace nur bei --debug (auch wenn $0 '--debug' ist, s. parse_args)
maybe_debug_trap() {
  local a
  for a in "${1:-}" "$0"; do
    if [[ "$a" == "--debug" || "$a" == "-x" ]]; then
      DEBUG=true
      set -x
    fi
  done
}
maybe_debug_trap "${1:-}"

# ── Host-Hilfsfunktionen ────────────────────────────────────────────────────
host_arch() {
  case "$(uname -m 2>/dev/null || echo unbekannt)" in
    x86_64)         echo "amd64" ;;
    aarch64|arm64)  echo "arm64" ;;
    *)              echo "" ;;
  esac
}

ct_exists() {
  local id=$1
  pct status "$id" &>/dev/null
}

validate_ctid_num() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || die "CT-ID muss numerisch sein: ${id:-<leer>}"
  (( id >= 100 && id <= 999999999 )) || die "CT-ID muss zwischen 100 und 999999999 liegen: $id"
}

ctid_in_use() {
  local id=$1
  pct status "$id" &>/dev/null && return 0
  qm status "$id" &>/dev/null && return 0
  return 1
}

find_ct_by_hostname() {
  local name="$1"
  pct list 2>/dev/null | awk -v h="$name" 'NR>1 && $NF==h {print $1; exit}' || true
}

resolve_ct() {
  # CT finden: --id (pct-Status) sonst über Hostname
  if [[ -n "$CT_ID" ]]; then
    validate_ctid_num "$CT_ID"
    ct_exists "$CT_ID" || die "CT ${CT_ID} existiert nicht (pct status ${CT_ID} fehlgeschlagen)."
    return 0
  fi
  local found=""
  found=$(find_ct_by_hostname "${CT_HOSTNAME_OVERRIDE:-$CT_HOSTNAME}")
  if [[ -z "$found" ]]; then
    die "Kein Container '${CT_HOSTNAME_OVERRIDE:-$CT_HOSTNAME}' gefunden.\n  Installieren: ${ONE_LINER}"
  fi
  CT_ID="$found"
}

next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' | head -n1 || true)
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then
    id=100
  fi
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  echo "$id"
}

resolve_ct_ip() {
  get_ct_ip "$1"
}

get_ct_ip() {
  local ct_id=$1 ip=""
  if [[ -n "$CT_STATIC_IP" ]]; then
    echo "${CT_STATIC_IP%%/*}"
    return 0
  fi
  ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(pct exec "$ct_id" -- ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
  fi
  if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "$ip"
  fi
}

wait_for_ct_network() {
  local id=$1 tries=0 ip=""
  info "Warte auf IPv4 im Container (DHCP) ..."
  while [[ $tries -lt 90 ]]; do
    ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      ip=$(pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    fi
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      ok "Container-IP: $ip"
      return 0
    fi
    tries=$((tries + 1))
    sleep 1
  done
  err "Container ${id} hat nach 90 s keine IPv4 bekommen."
  pct exec "$id" -- ip -4 addr 2>/dev/null | sed 's/^/    /' || true
  return 1
}

verify_ct_dns() {
  local id=$1 ok_count=0 tries=0
  info "Prüfe DNS im Container (3x) ..."
  while [[ $tries -lt 15 ]]; do
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      if [[ $ok_count -ge 3 ]]; then
        ok "DNS im Container funktioniert"
        return 0
      fi
    else
      ok_count=0
    fi
    tries=$((tries + 1))
    sleep 1
  done
  local host_ns ns_list
  host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
  if [[ -n "$host_ns" ]]; then
    ns_list="${host_ns} ${ns_list}"
  fi
  warn "DNS im Container gestört – schreibe Fallback-Nameserver (${ns_list})"
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' ${ns_list} > /etc/resolv.conf" || true
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns' || true
  if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
    ok "DNS-Fallback aktiv"
    return 0
  fi
  die "DNS im Container ohne Funktion. Prüfe: pct exec ${id} -- cat /etc/resolv.conf; pct exec ${id} -- getent hosts github.com"
}

ensure_ct_running() {
  local ct_id=$1 state
  state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" == "running" ]]; then
    return 0
  fi
  warn "Container ${ct_id} läuft nicht (Status: ${state:-unbekannt}) – starte ihn ..."
  pct start "$ct_id" || die "Container ${ct_id} konnte nicht gestartet werden."
  local i
  for i in $(seq 1 90); do
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
      ok "Container ${ct_id} läuft"
      return 0
    fi
    sleep 1
  done
  die "Container ${ct_id} läuft nach 90 s nicht."
}

verify_ct_started() {
  local id=$1 state out=""
  state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" == "running" ]]; then
    ok "Container ${id} läuft (Status: running)"
    return 0
  fi
  warn "Container ${id} läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat nicht gestartet."
  info "Start-Versuch mit vollständiger Ausgabe:"
  out=$(pct start "$id" 2>&1 || true)
  while IFS= read -r line; do
    echo "    $line"
  done <<< "$out"
  state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" == "running" ]]; then
    warn "Container ${id} läuft nach manuellem pct start – fahre fort."
    return 0
  fi
  die "Container ${id} startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)).\n  Manuell: pct start ${id} && pct status ${id}"
}

# ── Storage-Auswahl (Thin-Pools nur mit Reserve) ────────────────────────────
select_storage() {
  if [[ -n "$CT_STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" || {
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
    }
    warn "Storage '${CT_STORAGE}' explizit vorgegeben – Platz/Reserve prüfen!"
    return 0
  fi
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4; avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')
  local thin_pick="" thin_avail="" other_pick="" other_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$other_pick" ]]; then
          other_pick="$name"; other_avail="$avail_gb"
        fi
        ;;
    esac
  done
  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (${other_avail} GB frei – Thin-Pool ohne Reserve/Platz)"
  else
    die "Kein Storage hat genug Platz für ${CT_ROOTFS} GB (Thin-Pool: 25 %/min. 5 GB Reserve).\n  pvesm status prüfen oder STORAGE=... / --disk ... setzen."
  fi
}

# ── Template-Auswahl (Arch-bewusst) ─────────────────────────────────────────
TEMPLATE_VOLID=""
select_template() {
  header "🧱 Container-Template"
  local arch tpl="" tpl_storage="${TEMPLATE_STORAGE:-local}"
  arch=$(host_arch)
  [[ -n "$arch" ]] || die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
  info "Host-Architektur: $(uname -m) → ${arch}"

  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  # Zuerst Debian 13, falls nicht verfügbar Debian 12; Arch-Filter ist Pflicht.
  local -a wanted=(
    "debian-13-standard_.*_${arch}\\.tar"
    "debian-12-standard_.*_${arch}\\.tar"
  )
  local pat
  for pat in "${wanted[@]}"; do
    tpl=$(pveam available --section system 2>/dev/null | awk -v p="^${pat}" '$2 ~ p {print $2}' | sort -V | tail -n1 || true)
    [[ -n "$tpl" ]] && break
  done
  if [[ -z "$tpl" ]]; then
    # bereits lokal vorhandenes Template finden
    tpl=$(pveam list "$tpl_storage" 2>/dev/null | awk -v a="_${arch}.tar" '{print $1}' \
      | sed 's|.*/||' | grep -E '^debian-1[23]-standard_' | grep -F "$a" | sort -V | tail -n1 || true)
  fi
  [[ -n "$tpl" ]] || die "Kein Debian-12/13-Template für ${arch} verfügbar (pveam available --section system)."

  # Download nur, wenn nicht lokal vorhanden
  local have
  have=$(pveam list "$tpl_storage" 2>/dev/null | awk -v b="$tpl" '
    { line = $0; sub(/^.*\//, "", line); sub(/[[:space:]].*$/, "", line); if (line == b) { print $1; exit } }' || true)
  if [[ -z "$have" ]]; then
    info "Lade Template ${tpl} nach ${tpl_storage}"
    pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true
  fi
  TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    { line = $0; sub(/^.*\//, "", line); sub(/[[:space:]].*$/, "", line); if (line == b) { print $1; exit } }' || true)
  if [[ -z "$TEMPLATE_VOLID" ]]; then
    die "Template ${tpl} wurde auf Storage '${tpl_storage}' nicht gefunden (pveam list ${tpl_storage})."
  fi
  # Gegenprobe Architektur
  local base_arch
  base_arch="${tpl%.tar*}"
  base_arch="${base_arch##*_}"
  if [[ "$base_arch" != "$arch" ]]; then
    die "Template ${tpl} passt nicht zur Host-Architektur (${arch})."
  fi
  ok "Template: ${TEMPLATE_VOLID}"
}

# ── Argumente ───────────────────────────────────────────────────────────────
print_help() {
  cat <<EOF
${APP_TITLE}-Installer für Proxmox VE (v${INSTALLER_VERSION})

  bash -c "\$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WxnderlistServer/main/install/wxnderlist.sh)"

Optionen (hinter dem schließenden Anführungszeichen, ggf. mit -- davor):
  --id <N>              Container-ID (Default: nächste freie ID)
  --port <N>            Web-Port im Container (Default: 4000)
  --email <adresse>     Admin-E-Mail (Default: admin@wxnderlist.local); E-Mail+Passwort in Summary
  --host <name>         Öffentlicher Host (Default: CT-IP; z.B. Domain hinter Proxy)
  --ref <git-ref>       Upstream-Commit/Tag (Default: gepinnter Stand; Update: main)
  --cpu <N>             vCPU (Default: 4)
  --memory <MB>         RAM in MB (Default: 4096)
  --disk <GB>           Disk in GB (Default: 16)
  --swap <MB>           Swap in MB (Default: 2048)
  --bridge <br>         Netzwerk-Bridge (Default: vmbr0)
  --ip <IP/CIDR>        Statische IP statt DHCP (z.B. 192.168.1.50/24)
  --gateway <IP>        Gateway (nötig bei statischer IP)
  --storage <name>      Storage explizit (Default: automatisch, Thin-Pool mit Reserve)
  --template-storage <> Storage für Templates (Default: local)
  --password <pw>       Root-Passwort des CT (Default: generiert)
  --sshkey <datei|url>  SSH-Public-Key für root
  --update              Bestehende Installation aktualisieren (Quellcode + Images)
  --status              Zustand der Installation anzeigen
  --uninstall           Container inkl. Daten löschen (--yes für ohne Rückfrage)
  --force               Bestehenden '${CT_HOSTNAME}'-CT zerstören und neu anlegen
  --yes, -y             Rückfragen automatisch bejahen
  --non-interactive     Keine Rückfragen; Defaults + Umgebungsvariablen
  --debug               bash -x-Trace
  -h, --help            Diese Hilfe

Umgebungsvariablen: CTID CPU RAM DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE
                    STATIC_IP GATEWAY PORT CT_PASSWORD SSHKEY ADMIN_EMAIL
                    WX_REF WX_HOST_OVERRIDE YES NON_INTERACTIVE
EOF
}

parse_args() {
  local -a args=()
  if [[ $# -gt 0 ]]; then
    args=("$@")
  fi
  # `bash -c "$(wget ...)" --id 150` → $0=--id, $1=150
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local i=0 n=${#args[@]} arg val eqval
  while [[ $i -lt $n ]]; do
    arg="${args[$i]}"
    case "$arg" in
      ""|"--"|"\""|"'") i=$((i + 1)); continue ;;
    esac
    eqval=""
    if [[ "$arg" == --*=* ]]; then
      eqval="${arg#*=}"
      arg="${arg%%=*}"
    fi
    case "$arg" in
      --update)          UPDATE=true ;;
      --status)          STATUS_CHECK=true ;;
      --uninstall)       UNINSTALL=true ;;
      --force)           FORCE_RECREATE=true ;;
      --yes|-y)          ASSUME_YES=true ;;
      --non-interactive) NON_INTERACTIVE=true ;;
      --debug|-x)        DEBUG=true; set -x ;;
      -h|--help)         print_help; exit 0 ;;
      --id|--port|--email|--host|--ref|--cpu|--memory|--ram|--disk|--swap|--bridge|--ip|--gateway|--gw|--storage|--template-storage|--password|--sshkey|--hostname)
        if [[ -n "$eqval" ]]; then
          val="$eqval"
        else
          if [[ $((i + 1)) -ge $n ]]; then
            die "Option ${arg} braucht einen Wert."
          fi
          val="${args[$((i + 1))]}"
          i=$((i + 1))
        fi
        case "$arg" in
          --id)               CT_ID="$val" ;;
          --port)             UI_PORT="$val"; PORT_EXPLICIT=1 ;;
          --email)            ADMIN_EMAIL="$val" ;;
          --host)             HOST_OVERRIDE="$val"; HOST_OVERRIDE_SET=1 ;;
          --ref)              WX_REF="$val" ;;
          --cpu)              CT_CORES="$val" ;;
          --memory|--ram)     CT_MEMORY="$val" ;;
          --disk)             CT_ROOTFS="$val" ;;
          --swap)             CT_SWAP="$val" ;;
          --bridge)           CT_BRIDGE="$val" ;;
          --ip)               CT_STATIC_IP="$val" ;;
          --gateway|--gw)     CT_GATEWAY="$val" ;;
          --storage)          CT_STORAGE="$val" ;;
          --template-storage) TEMPLATE_STORAGE="$val" ;;
          --password)         CT_PASSWORD="$val" ;;
          --sshkey)           CT_SSHKEY="$val" ;;
          --hostname)         CT_HOSTNAME_OVERRIDE="$val" ;;
        esac
        ;;
      *) die "Unbekannte Option: ${arg}\n  Hilfe: ${0} --help" ;;
    esac
    i=$((i + 1))
  done
}
parse_args "$@"

# ── Validierung ─────────────────────────────────────────────────────────────
validate_inputs() {
  if [[ -n "$CT_ID" ]]; then validate_ctid_num "$CT_ID"; fi
  [[ "$CT_CORES" =~ ^[0-9]+$ ]] && (( CT_CORES >= 1 && CT_CORES <= 64 )) || die "--cpu muss 1..64 sein: ${CT_CORES}"
  [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] && (( CT_MEMORY >= 1024 && CT_MEMORY <= 65536 )) || die "--memory muss 1024..65536 MB sein: ${CT_MEMORY}"
  [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] && (( CT_ROOTFS >= 8 && CT_ROOTFS <= 500 )) || die "--disk muss 8..500 GB sein (Images + Build brauchen >= 8): ${CT_ROOTFS}"
  [[ "$CT_SWAP" =~ ^[0-9]+$ ]] || die "--swap muss eine Zahl sein: ${CT_SWAP}"
  [[ "$UI_PORT" =~ ^[0-9]+$ ]] && (( UI_PORT >= 1 && UI_PORT <= 65535 )) || die "--port muss 1..65535 sein: ${UI_PORT}"
  if [[ -n "$CT_STATIC_IP" ]]; then
    [[ "$CT_STATIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] || die "--ip erwartet IPv4/CIDR, z.B. 192.168.1.50/24: ${CT_STATIC_IP}"
    [[ -n "$CT_GATEWAY" ]] || die "Statische IP braucht --gateway (z.B. 192.168.1.1)."
    [[ "$CT_GATEWAY" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--gateway erwartet eine IPv4-Adresse: ${CT_GATEWAY}"
  fi
  if [[ -n "$ADMIN_EMAIL" ]] && [[ ! "$ADMIN_EMAIL" =~ ^[^[:space:]]+@[^[:space:]]+\.[^[:space:]]+$ ]]; then
    die "--email ist keine gültige Adresse: ${ADMIN_EMAIL}"
  fi
}

require_pve_host() {
  if [[ $EUID -ne 0 ]]; then
    die "Bitte als root auf dem Proxmox-Host ausführen (EUID $EUID)."
  fi
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – bitte auf einem Proxmox-VE-Host ausführen."
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() {
  local prompt=$1 default=$2 __var=$3 answer=""
  if $NON_INTERACTIVE; then
    printf -v "$__var" '%s' "$default"
    return 0
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || answer=""
  else
    read -erp "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() {
  local prompt=$1 default=${2:-n} answer=""
  if $NON_INTERACTIVE || $ASSUME_YES; then
    [[ "$default" == "y" ]]
    return 0
  fi
  read -r -p "${prompt} [j/N]: " answer || answer=""
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Inner-Script (läuft im Container) ───────────────────────────────────────
write_inner_script() {
  cat > "$TMP_DIR/wxnderlist-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# Wxnderlist In-Container-Setup (idempotent, auch für Update).
# Env: APP_DIR, UPSTREAM_URL, WX_REF, CT_IP, UI_PORT, UPDATE, ADMIN_EMAIL,
#      HOST_OVERRIDE, HOST_OVERRIDE_SET, PORT_EXPLICIT
set -Eeuo pipefail
# Standard-Pfade anhängen (Mock-/Test-PATH bleibt vorn erhalten)
export PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
trap 'echo "✘ Setup-Fehler: Exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt}"
: "${UPSTREAM_URL:?UPSTREAM_URL fehlt}"
: "${CT_IP:?CT_IP fehlt}"
: "${UI_PORT:?UI_PORT fehlt}"
WX_REF="${WX_REF:-main}"
UPDATE="${UPDATE:-0}"
ADMIN_EMAIL="${ADMIN_EMAIL:-}"
HOST_OVERRIDE="${HOST_OVERRIDE:-}"
HOST_OVERRIDE_SET="${HOST_OVERRIDE_SET:-0}"
PORT_EXPLICIT="${PORT_EXPLICIT:-0}"
PATCH_ID="${PATCH_ID:-pw1}"
DEFAULT_ADMIN_EMAIL="admin@wxnderlist.local"

SRC="$APP_DIR/src"
ENV_FILE="$APP_DIR/wxnderlist.env"
BUILD_LOG="/var/log/wxnderlist-build.log"

apt_retry() {
  local n=0
  until "$@"; do
    n=$((n + 1))
    if [ "$n" -ge 5 ]; then return 1; fi
    echo "    apt-Versuch ${n} fehlgeschlagen (Lock?) – warte 10 s" >&2
    sleep 10
  done
  return 0
}

echo ">>> Basis-Pakete sicherstellen ..."
apt_retry apt-get update -qq -o Acquire::Retries=3 >/dev/null || die "apt-get update fehlgeschlagen"
apt_retry apt-get install -y -qq --no-install-recommends ca-certificates curl git patch openssl gnupg iproute2 dpkg >/dev/null || die "Basis-Pakete fehlgeschlagen"
apt-get check >/dev/null 2>&1 || die "apt/dpkg-Zustand defekt"

if ! getent hosts github.com >/dev/null 2>&1; then
  warn "DNS im Container gestört – setze Resolver (1.1.1.1, 8.8.8.8, 9.9.9.9)"
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' > /etc/resolv.conf
  mkdir -p /etc/dhcp/dhclient-enter-hooks.d
  printf 'make_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
fi
getent hosts github.com >/dev/null 2>&1 || die "Kein DNS im Container (github.com nicht auflösbar)."

install_docker() {
  if command -v docker >/dev/null 2>&1; then
    ok "Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
  else
    echo ">>> Docker CE installieren ..."
    mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
    if curl -fsSL --retry 3 --max-time 60 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc 2>/dev/null; then
      chmod a+r /etc/apt/keyrings/docker.asc
      # shellcheck disable=SC1091
      . /etc/os-release || true
      local codename="${VERSION_CODENAME:-trixie}"
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" > /etc/apt/sources.list.d/docker.list
      if apt_retry apt-get update -qq >/dev/null 2>&1 && apt_retry apt-get install -y -qq --no-install-recommends docker-ce docker-ce-cli containerd.io docker-buildx-plugin >/dev/null 2>&1; then
        ok "Docker CE installiert"
      else
        warn "Docker-CE-Repo fehlgeschlagen – Fallback Debian docker.io"
        rm -f /etc/apt/sources.list.d/docker.list
      fi
    else
      warn "download.docker.com nicht erreichbar – Fallback Debian docker.io"
    fi
    if ! command -v docker >/dev/null 2>&1; then
      apt_retry apt-get update -qq >/dev/null 2>&1 || true
      apt_retry apt-get install -y -qq --no-install-recommends docker.io >/dev/null 2>&1 || die "Docker-Installation fehlgeschlagen (apt)."
      apt_retry apt-get install -y -qq --no-install-recommends docker-buildx >/dev/null 2>&1 || true
      ok "Docker (Debian-Paket) installiert: $(docker --version 2>/dev/null || echo ?)"
    fi
  fi
  mkdir -p /etc/docker
  if [ ! -f /etc/docker/daemon.json ]; then
    cat > /etc/docker/daemon.json <<'DAEMON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
DAEMON
  fi
  systemctl enable docker >/dev/null 2>&1 || true
  if ! docker info >/dev/null 2>&1; then
    systemctl start docker >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
      docker info >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  if ! docker info >/dev/null 2>&1; then
    warn "Docker startet nicht mit Standard-Treiber – versuche vfs (LXC)."
    cat > /etc/docker/daemon.json <<'DAEMON'
{
  "storage-driver": "vfs",
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
DAEMON
    systemctl restart docker >/dev/null 2>&1 || systemctl start docker >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
      docker info >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  if ! docker info >/dev/null 2>&1; then
    journalctl -u docker --no-pager -n 30 >&2 || true
    die "Docker-Daemon startet nicht (siehe journalctl -u docker)."
  fi
}
install_docker

echo ">>> Quellcode holen (Ref: ${WX_REF}) ..."
mkdir -p "$APP_DIR"
if [ -d "$SRC/.git" ]; then
  git -C "$SRC" remote set-url origin "$UPSTREAM_URL" 2>/dev/null || true
else
  rm -rf "$SRC"
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$UPSTREAM_URL"
fi
git config --global --add safe.directory "$SRC" >/dev/null 2>&1 || true
if [ "$WX_REF" = "main" ] || [ -z "$WX_REF" ]; then
  git -C "$SRC" fetch --depth 1 origin main >/dev/null 2>&1 || die "git fetch main fehlgeschlagen (Netz/DNS)."
else
  if ! git -C "$SRC" fetch --depth 1 origin "$WX_REF" >/dev/null 2>&1; then
    git -C "$SRC" fetch origin >/dev/null 2>&1 || die "git fetch ${WX_REF} fehlgeschlagen."
  fi
fi
git -C "$SRC" checkout -q --force FETCH_HEAD || die "git checkout fehlgeschlagen."
git -C "$SRC" clean -qfd >/dev/null 2>&1 || true
BUILD_SHA=$(git -C "$SRC" rev-parse --short HEAD)
BUILD_FULL=$(git -C "$SRC" rev-parse HEAD)
BUILD_KEY="${BUILD_SHA}-${PATCH_ID}"
ok "Quellcode: $(git -C "$SRC" log -1 --format='%h %s' 2>/dev/null || echo "$BUILD_SHA")"

# Lokaler Patch: E-Mail+Passwort-Login für den Admin (Upstream ist passwortlos).
echo ">>> Lokalen Passwort-Login-Patch (${PATCH_ID}) anwenden ..."
cat > "$APP_DIR/wxnderlist-password-login.patch" <<'WXNDPATCH'
diff --git a/fixtures/rates.json b/fixtures/rates.json
index 02759e6..e8600bf 100644
--- a/fixtures/rates.json
+++ b/fixtures/rates.json
@@ -42,6 +42,10 @@
   "sign_in_code": {"network": {"seconds": 3600, "max": 200}},
   "device_code": {"person": {"seconds": 3600, "max": 5}},
   "sign_in_link": {"network": {"seconds": 3600, "max": 100}},
+  "sign_in_password": {
+    "email": {"seconds": 900, "max": 10},
+    "network": {"seconds": 3600, "max": 100}
+  },
   "sign_in_email": {
     "email": {"seconds": 600, "max": 5},
     "person": {"seconds": 3600, "max": 30},
diff --git a/server/lib/wx/sign_in.ex b/server/lib/wx/sign_in.ex
index 86b55f9..055f555 100644
--- a/server/lib/wx/sign_in.ex
+++ b/server/lib/wx/sign_in.ex
@@ -96,6 +96,76 @@ defmodule Wx.SignIn do
   """
   def address?(email), do: Regex.match?(~r/^[^\s@]+@[^\s@]+$/, email) and not String.ends_with?(email, ".invalid")
 
+  @doc """
+  Whether the local admin password set by the Proxmox installer is configured
+  (`WX_ADMIN_EMAIL` and `WX_ADMIN_PASSWORD_HASH`).
+  """
+  def password_auth? do
+    password_email() != nil and password_hash() != ""
+  end
+
+  @doc "The email address the local admin password signs in, or nil."
+  def password_email do
+    case String.trim(System.get_env("WX_ADMIN_EMAIL") || "") do
+      "" -> nil
+      email -> normalize(email)
+    end
+  end
+
+  defp password_hash, do: String.trim(System.get_env("WX_ADMIN_PASSWORD_HASH") || "")
+
+  @doc """
+  Signs in with the local admin email and password set by the installer. Only that
+  address can use it; the password is checked against a PBKDF2-SHA256 hash in the
+  environment (`pbkdf2_sha256$iterations$salt_hex$hash_hex`).
+  """
+  def password_sign_in(email, password, opts \\ []) when is_binary(email) and is_binary(password) do
+    email = normalize(email)
+
+    with :ok <- password_available?(),
+         :ok <- Wx.Rates.check(:sign_in_password, email: email, network: opts[:ip]),
+         :ok <- password_email_matches?(email),
+         :ok <- password_matches?(password),
+         %Wx.User{} = user <- Accounts.get_user_by_email(email) do
+      {:ok, sign_in(user, email, Keyword.put(opts, :method, "password"))}
+    else
+      {:error, _} = error -> error
+      _ -> {:error, {:invalid, "That email and password don't match."}}
+    end
+  end
+
+  defp password_available? do
+    if password_auth?(), do: :ok, else: {:error, {:invalid, "Password sign-in isn't set up on this server."}}
+  end
+
+  defp password_email_matches?(email) do
+    configured = password_email() || ""
+
+    if Plug.Crypto.secure_compare(:crypto.hash(:sha256, email), :crypto.hash(:sha256, configured)),
+      do: :ok,
+      else: {:error, {:invalid, "That email and password don't match."}}
+  end
+
+  defp password_matches?(password) do
+    if verify_password(password, password_hash()),
+      do: :ok,
+      else: {:error, {:invalid, "That email and password don't match."}}
+  end
+
+  defp verify_password(password, hash) do
+    with ["pbkdf2_sha256", iterations, salt_hex, expected_hex] <- String.split(hash, "$"),
+         {iterations, ""} <- Integer.parse(iterations),
+         true <- iterations > 0,
+         {:ok, salt} <- Base.decode16(salt_hex, case: :mixed),
+         {:ok, expected} <- Base.decode16(expected_hex, case: :mixed),
+         derived when byte_size(derived) == byte_size(expected) <-
+           :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, byte_size(expected)) do
+      Plug.Crypto.secure_compare(derived, expected)
+    else
+      _ -> false
+    end
+  end
+
   @doc """
   Emails a code and a link. Returns `{:ok, %{code: code}}` (the code only matters to tests and dev).
   After too many wrong codes today it's only a link: `code: nil, link_only: true`. With
@@ -355,7 +425,7 @@ defmodule Wx.SignIn do
           end
       end
 
-    Wx.Security.signed_in(user, opts[:device], "email", new?)
+    Wx.Security.signed_in(user, opts[:device], opts[:method] || "email", new?)
     %{user: user, token: Accounts.issue_token(user, opts[:device]), new_user: new?, new_account: guessed?}
   end
 
diff --git a/server/lib/wx_web/auth.ex b/server/lib/wx_web/auth.ex
index c3bc456..5231b0a 100644
--- a/server/lib/wx_web/auth.ex
+++ b/server/lib/wx_web/auth.ex
@@ -131,6 +131,22 @@ defmodule WxWeb.SessionController do
     if conn.assigns[:current_user], do: redirect(conn, to: "/app"), else: render_form(conn, %{step: :email})
   end
 
+  def create(conn, %{"email" => email, "password" => password}) when is_binary(email) and is_binary(password) and password != "" do
+    case Wx.SignIn.password_sign_in(email, password, device: WxWeb.Browser.name(conn), ip: WxWeb.ClientIP.from_conn(conn)) do
+      {:ok, %{token: token, new_account: new?, new_user: new_user?}} ->
+        WxWeb.Auth.sign_in(conn, token, nil, new_account: new?, new_user: new_user?)
+
+      {:error, {:rate_limited, action, wait}} ->
+        render_form(conn, %{step: :email, email: Wx.SignIn.normalize(email), error: Wx.Rates.message(action, wait)})
+
+      {:error, {:invalid, message}} ->
+        render_form(conn, %{step: :email, email: Wx.SignIn.normalize(email), error: message})
+
+      {:error, _} ->
+        render_form(conn, %{step: :email, email: Wx.SignIn.normalize(email), error: "That email and password don't match."})
+    end
+  end
+
   def create(conn, %{"email" => email}) when is_binary(email) do
     case Wx.SignIn.start(email, ip: WxWeb.ClientIP.from_conn(conn)) do
       {:ok, %{link_only: true}} ->
@@ -270,7 +286,7 @@ defmodule WxWeb.SessionController do
     |> put_layout(false)
     |> put_root_layout(html: {WxWeb.Layouts, :root})
     |> put_view(html: WxWeb.SessionHTML)
-    |> render(:new, Map.merge(%{connecting: WxWeb.Auth.pending_mcp_request(conn), allowing: get_session(conn, :connect_to) != nil, error: nil, email: "", dev_code: nil, sent: true, name: "", next: "/app"}, assigns))
+    |> render(:new, Map.merge(%{connecting: WxWeb.Auth.pending_mcp_request(conn), allowing: get_session(conn, :connect_to) != nil, error: nil, email: "", dev_code: nil, sent: true, name: "", next: "/app", password_auth: Wx.SignIn.password_auth?()}, assigns))
   end
 end
 
@@ -291,7 +307,9 @@ defmodule WxWeb.SessionHTML do
         <form :if={@step == :email} action="/sign_in" method="post">
           <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
           <label>Email <input type="email" name="email" value={@email} required autofocus /></label>
-          <button type="submit">{Wx.SignInText.text("email_button")}</button>
+          <label :if={@password_auth}>Password <input type="password" name="password" autocomplete="current-password" /></label>
+          <button type="submit">{if @password_auth, do: "Sign In", else: Wx.SignInText.text("email_button")}</button>
+          <p :if={@password_auth} class="wx-hint">Use the email and password from the installer summary. Leave the password empty to receive a sign-in code by email (if email is set up).</p>
           <p :if={@error != Wx.SelfHosted.ask()} class="wx-hint">{if Wx.SelfHosted.on?(), do: "No account? " <> Wx.SelfHosted.ask(), else: Wx.SignInText.text("new_here")}</p>
         </form>
         <a :if={@step == :email and Wx.AppleAuth.web_on?()} id="apple-sign-in" class="wx-apple" href="/auth/apple">
WXNDPATCH
chmod 600 "$APP_DIR/wxnderlist-password-login.patch"
if git -C "$SRC" apply --check "$APP_DIR/wxnderlist-password-login.patch" >/dev/null 2>&1; then
  git -C "$SRC" apply "$APP_DIR/wxnderlist-password-login.patch" || die "Passwort-Login-Patch konnte nicht angewendet werden (git apply)."
elif command -v patch >/dev/null 2>&1 && patch -d "$SRC" -p1 --forward --fuzz=3 --dry-run < "$APP_DIR/wxnderlist-password-login.patch" >/dev/null 2>&1; then
  patch -d "$SRC" -p1 --forward --fuzz=3 < "$APP_DIR/wxnderlist-password-login.patch" >/dev/null || die "Passwort-Login-Patch konnte nicht angewendet werden (patch)."
else
  die "Lokaler Passwort-Login-Patch ${PATCH_ID} passt nicht auf Upstream ${BUILD_SHA}.\n  Der Installer muss an den neuen Upstream-Stand angepasst werden."
fi
ok "Passwort-Login-Patch ${PATCH_ID} angewendet (E-Mail+Passwort-Login aktiv)"

build_images() {
  local sha="$1" key="${1}-${PATCH_ID}"
  if docker image inspect "wxnderlist-all-in-one:${key}" >/dev/null 2>&1; then
    ok "Image wxnderlist-all-in-one:${key} bereits vorhanden – build übersprungen"
    return 0
  fi
  local rc=0
  local use_buildkit=0
  if docker buildx version >/dev/null 2>&1; then use_buildkit=1; fi
  run_build() {
    local bk=$1
    (
      cd "$SRC" || exit 1
      export DOCKER_BUILDKIT="$bk"
      docker build --build-arg "GIT_SHA=${sha}" -t "wxnderlist:${key}" . || exit 1
      docker build --build-arg "SERVER=wxnderlist:${key}" -t "wxnderlist-all-in-one:${key}" all-in-one || exit 1
    ) >> "$BUILD_LOG" 2>&1
  }
  echo ">>> Baue Wxnderlist ${key} (erster Build: ca. 10–20 Minuten, 4 vCPU empfohlen) ..."
  echo "=== Build $(date -Is) commit=${sha} key=${key} full=${BUILD_FULL} buildkit=${use_buildkit} ===" >> "$BUILD_LOG"
  run_build "$use_buildkit" &
  local bpid=$!
  local last=$SECONDS
  while kill -0 "$bpid" 2>/dev/null; do
    sleep 15
    if [ $((SECONDS - last)) -ge 15 ] && kill -0 "$bpid" 2>/dev/null; then
      echo "    ... Build läuft (${SECONDS}s) – Log: ${BUILD_LOG}"
      last=$SECONDS
    fi
  done
  wait "$bpid" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$use_buildkit" = "1" ]; then
    if tail -n 60 "$BUILD_LOG" | grep -qiE 'buildkit|namespace|operation not permitted|failed to solve|overlay'; then
      warn "BuildKit im LXC fehlgeschlagen – versuche klassischen Builder (DOCKER_BUILDKIT=0) ..."
      echo "=== Retry ohne BuildKit $(date -Is) ===" >> "$BUILD_LOG"
      rc=0
      run_build 0 &
      bpid=$!
      wait "$bpid" || rc=$?
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    echo "---- letzte 80 Zeilen Build-Log (${BUILD_LOG}) ----" >&2
    tail -n 80 "$BUILD_LOG" >&2 || true
    die "Docker-Build fehlgeschlagen (Exit ${rc}). Häufigste Ursachen: RAM zu knapp (OOM) oder Disk voll.\n  Debug im CT: tail -n 80 ${BUILD_LOG}; df -h; free -m"
  fi
  docker image inspect "wxnderlist-all-in-one:${key}" >/dev/null 2>&1 || die "Image wxnderlist-all-in-one:${key} fehlt nach Build."
  ok "Images gebaut: wxnderlist:${key} + wxnderlist-all-in-one:${key}"
}
build_images "$BUILD_SHA"

# ── Laufzeit-Konfiguration (ENV_FILE) ───────────────────────────────────────
env_get() {
  local k=$1
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^${k}=//p" "$ENV_FILE" | tail -n 1
}
env_set() {
  local k=$1 v=$2 tmp="${ENV_FILE}.tmp.$$" found=0 line
  if [ -f "$ENV_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$k="*) printf '%s=%s\n' "$k" "$v"; found=1 ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$ENV_FILE" > "$tmp"
  else
    : > "$tmp"
  fi
  if [ "$found" != "1" ]; then
    printf '%s=%s\n' "$k" "$v" >> "$tmp"
  fi
  mv -f "$tmp" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
}

if [ ! -f "$ENV_FILE" ]; then
  cat > "$ENV_FILE" <<'ENVHEAD'
# Wxnderlist settings (All-in-One-Container).
# Optional extras (Email/SMTP, Hosts, ...) siehe:
# https://github.com/myobie/wxnderlist/blob/main/docs/self-hosting.md
# Beispiel: MAIL_FROM=wx@example.com / SMTP_HOST=... / SMTP_USERNAME=...
ENVHEAD
fi

CUR_HOST=$(env_get WX_HOST)
if [ "$HOST_OVERRIDE_SET" = "1" ] && [ -n "$HOST_OVERRIDE" ]; then
  env_set WX_HOST "$HOST_OVERRIDE"
elif [ -z "$CUR_HOST" ]; then
  env_set WX_HOST "$CT_IP"
elif [[ "$CUR_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$CUR_HOST" != "$CT_IP" ]; then
  echo "    WX_HOST auf aktuelle CT-IP ${CT_IP} aktualisiert (war ${CUR_HOST})"
  env_set WX_HOST "$CT_IP"
fi

if [ "$PORT_EXPLICIT" = "1" ]; then
  env_set WX_PORT "$UI_PORT"
elif [ -z "$(env_get WX_PORT)" ]; then
  env_set WX_PORT "$UI_PORT"
fi
chmod 600 "$ENV_FILE"

# ── Admin + lokales Passwort (E-Mail+Passwort-Login) ────────────────────────
ADMIN_PASSWORD_FILE="$APP_DIR/admin-password.txt"
ADMIN_EMAIL_EFFECTIVE="${ADMIN_EMAIL:-}"
if [ -z "$ADMIN_EMAIL_EFFECTIVE" ]; then
  ADMIN_EMAIL_EFFECTIVE=$(env_get WX_ADMIN_EMAIL || true)
fi
if [ -z "$ADMIN_EMAIL_EFFECTIVE" ] && [ -f "$APP_DIR/admin-link.txt" ]; then
  ADMIN_EMAIL_EFFECTIVE=$(grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$APP_DIR/admin-link.txt" 2>/dev/null | head -n 1 || true)
fi
if [ -z "$ADMIN_EMAIL_EFFECTIVE" ] && [ "$UPDATE" != "1" ]; then
  ADMIN_EMAIL_EFFECTIVE="$DEFAULT_ADMIN_EMAIL"
fi

if [ -n "$ADMIN_EMAIL_EFFECTIVE" ]; then
  if [[ ! "$ADMIN_EMAIL_EFFECTIVE" =~ ^[^[:space:]]+@[^[:space:]]+\.[^[:space:]]+$ ]]; then
    die "Admin-E-Mail ist ungültig: ${ADMIN_EMAIL_EFFECTIVE}"
  fi
  ADMIN_PASSWORD=""
  if [ -s "$ADMIN_PASSWORD_FILE" ]; then
    ADMIN_PASSWORD=$(head -n 1 "$ADMIN_PASSWORD_FILE" | tr -d '[:space:]' || true)
  fi
  if [ -z "$ADMIN_PASSWORD" ]; then
    ADMIN_PASSWORD=$(openssl rand -base64 24 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-20 || true)
    if [ "${#ADMIN_PASSWORD}" -lt 12 ]; then
      ADMIN_PASSWORD="wx$(openssl rand -hex 8 2>/dev/null || date +%s)"
    fi
  fi
  if ! printf '%s\n' "$ADMIN_PASSWORD" > "$ADMIN_PASSWORD_FILE"; then
    die "Admin-Passwortdatei konnte nicht geschrieben werden."
  fi
  chmod 600 "$ADMIN_PASSWORD_FILE"
  salt_hex=$(openssl rand -hex 16 2>/dev/null || true)
  [ "${#salt_hex}" -eq 32 ] || die "Salz für Admin-Passwort konnte nicht erzeugt werden (openssl rand)."
  hash_hex=$(openssl kdf -keylen 32 -kdfopt digest:SHA256 -kdfopt "pass:${ADMIN_PASSWORD}" -kdfopt "hexsalt:${salt_hex}" -kdfopt iter:210000 PBKDF2 2>/dev/null | tr -d ':\n' | tr 'A-F' 'a-f' || true)
  [ "${#hash_hex}" -eq 64 ] || die "Passwort-Hash konnte nicht berechnet werden (openssl kdf PBKDF2)."
  env_set WX_ADMIN_EMAIL "$ADMIN_EMAIL_EFFECTIVE"
  env_set WX_ADMIN_PASSWORD_HASH "pbkdf2_sha256\$210000\$${salt_hex}\$${hash_hex}"
  unset ADMIN_PASSWORD salt_hex hash_hex
  ok "Admin-Login vorbereitet: ${ADMIN_EMAIL_EFFECTIVE} (Passwort lokal, Hash in wxnderlist.env)"
else
  ok "Kein Admin konfiguriert (später: docker exec wxnderlist /app/people add <email> --admin)"
fi
chmod 600 "$ENV_FILE"
ok "Konfiguration: WX_HOST=$(env_get WX_HOST) WX_PORT=$(env_get WX_PORT)"

# ── Laufzeitdateien (run.sh, backup.sh, systemd) ────────────────────────────
write_runtime_files() {
  mkdir -p "$APP_DIR/backups"
  chmod 700 "$APP_DIR/backups"

  cat > "$APP_DIR/run.sh" <<'RUNEOF'
#!/usr/bin/env bash
set -euo pipefail
APP_DIR=/opt/wxnderlist
ENV_FILE="$APP_DIR/wxnderlist.env"
[ -f "$ENV_FILE" ] || { echo "wxnderlist: $ENV_FILE fehlt" >&2; exit 1; }
get() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1; }
PORT=$(get WX_PORT); PORT=${PORT:-4000}
mkdir -p "$APP_DIR/backups"
exec /usr/bin/docker run --rm --name wxnderlist --stop-timeout 60 \
  -p "${PORT}:4000" \
  -v wxnderlist-data:/data \
  -v "$APP_DIR/backups:/backups" \
  --env-file "$ENV_FILE" \
  wxnderlist-all-in-one:current
RUNEOF
  chmod 755 "$APP_DIR/run.sh"

  cat > "$APP_DIR/backup.sh" <<'BACKUPEOF'
#!/usr/bin/env bash
set -euo pipefail
# Nächtliches Backup: Datenbank + Dateien nach /opt/wxnderlist/backups (14 neueste).
if ! /usr/bin/docker ps --format '{{.Names}}' | grep -qx wxnderlist; then
  echo "wxnderlist-Container läuft nicht – kein Backup." >&2
  exit 1
fi
mkdir -p /opt/wxnderlist/backups
chmod 700 /opt/wxnderlist/backups
/usr/bin/docker exec wxnderlist /app/backup /backups 14
BACKUPEOF
  chmod 755 "$APP_DIR/backup.sh"

  cat > /etc/systemd/system/wxnderlist.service <<'UNITEOF'
[Unit]
Description=Wxnderlist (Docker all-in-one: Phoenix + PostgreSQL + Dateien)
Documentation=https://github.com/myobie/wxnderlist
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=simple
Restart=always
RestartSec=5
TimeoutStartSec=300
TimeoutStopSec=90
ExecStartPre=-/usr/bin/docker rm -f wxnderlist
ExecStart=/opt/wxnderlist/run.sh
ExecStop=/usr/bin/docker stop -t 60 wxnderlist
ExecStopPost=-/usr/bin/docker rm -f wxnderlist

[Install]
WantedBy=multi-user.target
UNITEOF

  cat > /etc/systemd/system/wxnderlist-backup.service <<'BSUEOF'
[Unit]
Description=Wxnderlist Backup (Datenbank + Dateien)
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/opt/wxnderlist/backup.sh
BSUEOF

  cat > /etc/systemd/system/wxnderlist-backup.timer <<'BTMEOF'
[Unit]
Description=Tägliches Wxnderlist-Backup um 03:00

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true
Unit=wxnderlist-backup.service

[Install]
WantedBy=timers.target
BTMEOF

  systemctl daemon-reload
}
write_runtime_files

# ── Image-Umschaltung mit Rollback ──────────────────────────────────────────
PREV_SHA=""
PREV_EXISTS=0
if [ "$UPDATE" = "1" ] && docker image inspect wxnderlist-all-in-one:current >/dev/null 2>&1; then
  docker tag wxnderlist-all-in-one:current wxnderlist-all-in-one:previous
  PREV_EXISTS=1
  PREV_SHA=$(cat "$APP_DIR/current-version" 2>/dev/null || true)
fi
docker tag "wxnderlist-all-in-one:${BUILD_KEY}" wxnderlist-all-in-one:current
printf '%s\n' "$BUILD_SHA" > "$APP_DIR/current-version"
printf '%s\n' "$BUILD_FULL" > "$APP_DIR/current-commit"

wait_healthy() {
  local tries=0 code="" status=""
  while [ "$tries" -lt 120 ]; do
    status=$(docker inspect -f '{{.State.Status}}' wxnderlist 2>/dev/null || true)
    code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/_health" || true)
    if [ "$code" = "200" ] && [ "$status" = "running" ]; then
      return 0
    fi
    if [ "$status" = "exited" ] || [ "$status" = "dead" ]; then
      return 1
    fi
    tries=$((tries + 1))
    sleep 3
  done
  return 1
}

echo ">>> systemd-Service starten/neu starten ..."
systemctl enable wxnderlist.service >/dev/null 2>&1 || true
systemctl enable wxnderlist-backup.timer >/dev/null 2>&1 || true
systemctl restart wxnderlist.service || {
  echo "---- systemctl status wxnderlist ----" >&2
  systemctl status wxnderlist --no-pager 2>&1 | tail -n 25 >&2 || true
  die "wxnderlist.service konnte nicht gestartet werden."
}
systemctl start wxnderlist-backup.timer >/dev/null 2>&1 || true

if wait_healthy; then
  ok "Container gesund: /_health = 200 ($(env_get WX_HOST) / $(env_get WX_PORT), Version ${BUILD_SHA})"
else
  echo "---- Diagnose: Container/Logs ----" >&2
  docker ps -a >&2 || true
  docker logs --tail 80 wxnderlist >&2 || true
  systemctl status wxnderlist --no-pager 2>&1 | tail -n 20 >&2 || true
  if [ "$UPDATE" = "1" ] && [ "$PREV_EXISTS" = "1" ]; then
    echo ">>> Rollback auf vorherige Version (${PREV_SHA:-unbekannt}) ..." >&2
    docker tag wxnderlist-all-in-one:previous wxnderlist-all-in-one:current
    printf '%s\n' "${PREV_SHA:-previous}" > "$APP_DIR/current-version"
    systemctl restart wxnderlist.service >/dev/null 2>&1 || true
    if wait_healthy; then
      ok "Rollback erfolgreich – alte Version (${PREV_SHA:-unbekannt}) läuft wieder."
      die "Update auf ${BUILD_SHA} fehlgeschlagen; Rollback auf ${PREV_SHA:-previous} war erfolgreich. Siehe Build-Log ${BUILD_LOG}."
    else
      echo "---- Auch Rollback nicht gesund ----" >&2
      docker ps -a >&2 || true
      docker logs --tail 60 wxnderlist >&2 || true
      die "Update UND Rollback fehlgeschlagen – Container-Inspektion nötig."
    fi
  fi
  die "Wxnderlist-Container startet nicht gesund (kein HTTP 200 auf /_health).\n  Debug: docker ps -a; docker logs --tail 80 wxnderlist; journalctl -u wxnderlist -n 50"
fi

# ── Admin (optional) ────────────────────────────────────────────────────────
if [ -n "${ADMIN_EMAIL_EFFECTIVE:-}" ]; then
  echo ">>> Admin ${ADMIN_EMAIL_EFFECTIVE} anlegen ..."
  ADMIN_OUT=""
  if ADMIN_OUT=$(docker exec wxnderlist /app/people add "$ADMIN_EMAIL_EFFECTIVE" --admin 2>&1); then
    printf '%s\n' "$ADMIN_OUT" | tee "$APP_DIR/admin-link.txt"
    chmod 600 "$APP_DIR/admin-link.txt"
    ok "Admin ${ADMIN_EMAIL_EFFECTIVE} angelegt (Sign-in-Link siehe oben / Summary)"
  else
    printf '%s\n' "$ADMIN_OUT" >&2
    die "Admin ${ADMIN_EMAIL_EFFECTIVE} konnte nicht angelegt werden.\n  Manuell: docker exec wxnderlist /app/people add ${ADMIN_EMAIL_EFFECTIVE} --admin"
  fi
fi

# ── Aufräumen alter Builds/Tags ──────────────────────────────────────────────
docker rmi "wxnderlist:${BUILD_KEY}" >/dev/null 2>&1 || true
while IFS= read -r img; do
  [ -n "$img" ] || continue
  [ "$img" = "wxnderlist-all-in-one:${BUILD_KEY}" ] && continue
  docker rmi "$img" >/dev/null 2>&1 || true
done < <(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^wxnderlist-all-in-one:' | grep -vE ':(current|previous)$' || true)
docker image prune -f >/dev/null 2>&1 || true
docker builder prune -f >/dev/null 2>&1 || true

ok "Wxnderlist ${BUILD_SHA} bereit (Host: $(env_get WX_HOST), Port: $(env_get WX_PORT))"
echo "WXNDERLIST_INNER_OK ${BUILD_SHA}"
INNEREOF
}

# ── Inner-Script in den CT bringen und ausführen ────────────────────────────
run_inner_setup() {
  local ct_id=$1 is_update=$2 eff_ref="$3"
  header "⚙️  Installiere/bulde Wxnderlist im Container ${ct_id}"
  write_inner_script
  pct push "$ct_id" "$TMP_DIR/wxnderlist-inner.sh" /root/wxnderlist-inner.sh
  local eff_port="$UI_PORT"
  local update_flag=0
  [[ "$is_update" == "update" ]] && update_flag=1

  pct exec "$ct_id" -- env \
    APP_DIR="$APP_DIR" \
    UPSTREAM_URL="$UPSTREAM_URL" \
    WX_REF="$eff_ref" \
    CT_IP="$CT_IP_ADDR" \
    UI_PORT="$eff_port" \
    UPDATE="$update_flag" \
    ADMIN_EMAIL="$ADMIN_EMAIL" \
    PATCH_ID="$LOCAL_PATCH_ID" \
    HOST_OVERRIDE="$HOST_OVERRIDE" \
    HOST_OVERRIDE_SET="$HOST_OVERRIDE_SET" \
    PORT_EXPLICIT="$PORT_EXPLICIT" \
    bash -c 'set -o pipefail; bash /root/wxnderlist-inner.sh 2>&1 | tee /var/log/wxnderlist-setup.log'
}

# ── Verifikation vom Proxmox-Host ───────────────────────────────────────────
verify_installation() {
  local ct_id=$1 ip=$2 port=$3 tries=0
  header "✅ Verifikation"

  while [[ $tries -lt 30 ]]; do
    if pct exec "$ct_id" -- systemctl is-active --quiet wxnderlist 2>/dev/null; then
      ok "Service wxnderlist aktiv"
      break
    fi
    tries=$((tries + 1))
    if [[ $tries -ge 30 ]]; then
      pct exec "$ct_id" -- systemctl status wxnderlist --no-pager 2>/dev/null | tail -n 20 | sed 's/^/    /' || true
      pct exec "$ct_id" -- docker logs --tail 60 wxnderlist 2>/dev/null | sed 's/^/    /' || true
      die "Service wxnderlist läuft nicht (systemctl is-active)."
    fi
    sleep 1
  done

  local health_code=000 body=""
  tries=0
  while [[ $tries -lt 60 ]]; do
    health_code=$(curl -s -o /tmp/wx-health.$$ -w '%{http_code}' --max-time 4 "http://${ip}:${port}/_health" 2>/dev/null || true)
    if [[ "$health_code" == "200" ]]; then
      body=$(cat /tmp/wx-health.$$ 2>/dev/null || true)
      break
    fi
    tries=$((tries + 1))
    sleep 2
  done
  rm -f /tmp/wx-health.$$
  if [[ "$health_code" != "200" ]]; then
    pct exec "$ct_id" -- bash -c 'echo "--- docker ps -a ---"; docker ps -a 2>&1; echo "--- docker logs ---"; docker logs --tail 50 wxnderlist 2>&1; echo "--- journalctl setup ---"; tail -n 30 /var/log/wxnderlist-setup.log 2>/dev/null' 2>/dev/null | sed 's/^/    /' || true
    die "Health-Check ${health_code} von http://${ip}:${port}/_health (200 erwartet)."
  fi
  ok "Health: http://${ip}:${port}/_health → 200 \"${body}\""

  local signin_code=000 home_code=000
  home_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/" || true)
  signin_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/sign_in" || true)
  if [[ "$signin_code" == "200" ]]; then
    ok "Web-UI: http://${ip}:${port}/sign_in → 200 (Start / → ${home_code})"
  else
    die "Web-UI antwortet nicht korrekt: /sign_in → ${signin_code}, / → ${home_code}."
  fi
  local signin_body=""
  signin_body=$(curl -s --max-time 5 "http://${ip}:${port}/sign_in" || true)
  if grep -q 'name="password"' <<< "$signin_body"; then
    ok "Lokaler Passwort-Login im Web aktiv (E-Mail + Passwort)"
  else
    die "Lokaler Passwort-Login fehlt auf /sign_in (Patch nicht aktiv?)."
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
print_summary() {
  local ct_id=$1 mode="${2:-install}"
  local ip eff_port version short_sha admin_out="" admin_link=""
  ip=$(resolve_ct_ip "$ct_id" 2>/dev/null || true)
  [[ -n "$ip" ]] || ip="<IP>"
  eff_port=$(pct exec "$ct_id" -- sed -n 's/^WX_PORT=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
  [[ -n "$eff_port" ]] || eff_port="$UI_PORT"
  version=$(pct exec "$ct_id" -- cat "$APP_DIR/current-version" 2>/dev/null | tr -d '[:space:]' || true)
  short_sha=$(pct exec "$ct_id" -- git -C "$APP_DIR/src" rev-parse --short HEAD 2>/dev/null || true)
  [[ -n "$version" ]] || version="${short_sha:-unbekannt}"
  local wx_host
  wx_host=$(pct exec "$ct_id" -- sed -n 's/^WX_HOST=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
  [[ -n "$wx_host" ]] || wx_host="$ip"

  local admin_email="" admin_password=""
  admin_email=$(pct exec "$ct_id" -- sed -n 's/^WX_ADMIN_EMAIL=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
  admin_password=$(pct exec "$ct_id" -- cat "$APP_DIR/admin-password.txt" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)
  if [[ -n "$admin_email" ]]; then
    admin_out=$(pct exec "$ct_id" -- cat "$APP_DIR/admin-link.txt" 2>/dev/null || true)
    admin_link=$(printf '%s\n' "$admin_out" | grep -oE 'https?://[^[:space:]]+' | head -n 1 || true)
  fi

  header "📝 ${APP_TITLE} ist bereit!"
  echo ""
  echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo -e "  ${GREEN}  🌐 Web-UI:    http://${wx_host}:${eff_port}${NC}"
  if [[ "$wx_host" != "$ip" ]]; then
    echo -e "  ${GREEN}  🌐 CT-IP:     http://${ip}:${eff_port}  (Host-Setting: WX_HOST=${wx_host})${NC}"
  fi
  echo -e "  ${GREEN}  🧱 Container: ${ct_id} (${CT_HOSTNAME_OVERRIDE:-$CT_HOSTNAME})${NC}"
  echo -e "  ${GREEN}  📦 Version:   ${version}  (Upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
  echo -e "  ${GREEN}  📂 Daten:     Docker-Volume '${DATA_VOLUME}' (/data) + /opt/wxnderlist/backups${NC}"
  if [[ -n "$CT_PASSWORD" ]]; then
    echo -e "  ${GREEN}  🔑 CT-Root:   ${CT_PASSWORD}${NC}"
  fi
  echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo ""

  if [[ -n "$admin_email" && -n "$admin_password" ]]; then
    echo -e "  ${CYAN}${BOLD}🔐 Anmeldung im Web (E-Mail + Passwort):${NC}"
    echo -e "  ${GREEN}  📧 E-Mail:    ${admin_email}${NC}"
    echo -e "  ${GREEN}  🔑 Passwort:  ${admin_password}${NC}"
    echo "    (Passwort auch in ${APP_DIR}/admin-password.txt im Container, 0600.)"
    echo "    Ändern: Datei löschen und '${ONE_LINER} --update' erneut ausführen."
    echo ""
  fi
  if [[ -n "$admin_link" ]]; then
    echo -e "  ${CYAN}Alternative: Admin ${admin_email} – Einmal-Sign-in-Link (2 Tage gültig, einmal nutzbar):${NC}"
    echo "    ${admin_link}"
    echo "    (Der Link steht auch in ${APP_DIR}/admin-link.txt im Container.)"
    echo ""
  elif [[ -n "$admin_email" ]]; then
    warn "Admin-Anlage lieferte keinen Link – manuell: pct exec ${ct_id} -- docker exec wxnderlist /app/people add ${admin_email} --admin"
    echo ""
  elif [[ "$mode" == "update" ]]; then
    echo -e "  ${CYAN}Personen & Sign-in-Links:${NC}"
    echo "    pct exec ${ct_id} -- docker exec wxnderlist /app/people list"
    echo "    pct exec ${ct_id} -- docker exec wxnderlist /app/people link du@example.com"
    echo "    pct exec ${ct_id} -- docker exec wxnderlist /app/people add neu@example.com --name \"Neu\""
    echo ""
  else
    echo -e "  ${CYAN}Ersten Admin anlegen (Pflicht – es gibt keine Selbstregistrierung):${NC}"
    echo "    Im Web: als Erstes 'people add' braucht einen Admin:"
    echo "      pct exec ${ct_id} -- docker exec wxnderlist /app/people add du@example.com --admin"
    echo "    Oder Installer erneut mit E-Mail:"
    echo "      ${ONE_LINER} --update --email du@example.com"
    echo "    Der Befehl gibt einen Sign-in-Link aus (2 Tage gültig, einmal nutzbar)."
    echo ""
  fi

  echo -e "  ${CYAN}Nächste Schritte:${NC}"
  echo "  1. http://${wx_host}:${eff_port} im Browser öffnen"
  if [[ -n "$admin_email" && -n "$admin_password" ]]; then
    echo "     → mit E-Mail (${admin_email}) und Passwort aus der Zusammenfassung anmelden"
  else
    echo "     → E-Mail eingeben → Link/Code; auf einem Self-Hosted-Server"
    echo "       legt ein Admin die Person an (Settings ▸ People oder Befehl oben)."
  fi
  echo "  2. In den Wxnderlist-Apps (iPhone/iPad/Mac): 'Use another server…'"
  echo "     wählen und http://${wx_host}:${eff_port} eintragen; ODER den"
  echo "     Sign-in-Link direkt öffnen (öffnet die App bzw. den Browser)."
  echo "  3. Optional: SMTP/MAIL_FROM für E-Mail-Codes in ${APP_DIR}/wxnderlist.env"
  echo "     ergänzen (chmod 600), danach: systemctl restart wxnderlist"
  echo "  Backups: täglich 03:00 automatisch (systemd-Timer, 14 Stück) nach"
  echo "           ${APP_DIR}/backups – manuell: pct exec ${ct_id} -- /opt/wxnderlist/backup.sh"
  echo ""
  echo -e "  ${CYAN}Verwaltung (auf dem Proxmox-Host):${NC}"
  echo "  Status:     ${ONE_LINER} --status"
  echo "  Update:     ${ONE_LINER} --update"
  echo "  Admin neu:  pct exec ${ct_id} -- docker exec wxnderlist /app/people link <email>"
  echo "  Personen:   pct exec ${ct_id} -- docker exec wxnderlist /app/people list"
  echo "  Logs:       pct exec ${ct_id} -- journalctl -u wxnderlist -n 100"
  echo "              pct exec ${ct_id} -- docker logs --tail 100 wxnderlist"
  echo "  Deinstall:  ${ONE_LINER} --uninstall --yes"
  echo ""
  if [[ -n "$CT_STATIC_IP" ]]; then
    echo "  Netzwerk: statische IP ${CT_STATIC_IP#*/} -> ${CT_STATIC_IP}"
  else
    warn "DHCP: Die IP kann sich nach einem Router-Neustart ändern. WX_HOST ist"
    warn "auf ${wx_host} gepinnt – besser statische IP (--ip X/24 --gateway Y) vergeben"
    warn "oder DHCP-Reservierung im Router setzen. Bei IP-Wechsel: --update setzt WX_HOST neu."
  fi
  warn "Daten liegen im Docker-Volume '${DATA_VOLUME}' und in /opt/wxnderlist/backups."
  warn "Ein '--update' erhält alles; '--uninstall' löscht den Container samt Daten."
}

# ── Installation ────────────────────────────────────────────────────────────
run_interactive_setup() {
  if $NON_INTERACTIVE || [[ ! -t 0 ]]; then
    return 0
  fi
  header "🛠  Konfiguration (Enter = Default)"
  if [[ -z "$CT_ID" ]]; then
    local default_id
    default_id=$(next_free_id)
    ask "Container-ID" "$default_id" CT_ID
  fi
  ask "vCPU" "$CT_CORES" CT_CORES
  ask "RAM (MB)" "$CT_MEMORY" CT_MEMORY
  ask "Disk (GB)" "$CT_ROOTFS" CT_ROOTFS
  ask "Web-Port (Host/Container)" "$UI_PORT" UI_PORT
  PORT_EXPLICIT=1
  if [[ -z "$ADMIN_EMAIL" ]]; then
    ask "Admin-E-Mail" "$DEFAULT_ADMIN_EMAIL" ADMIN_EMAIL
  fi
  if [[ -z "$CT_STATIC_IP" ]]; then
    local answer=""
    read -r -p "Statische IP statt DHCP? (z.B. 192.168.1.50/24, leer = DHCP): " answer || answer=""
    if [[ -n "$answer" ]]; then
      CT_STATIC_IP="$answer"
      if [[ -z "$CT_GATEWAY" ]]; then
        ask "Gateway" "192.168.1.1" CT_GATEWAY
      fi
    fi
  fi
  if [[ -z "$CT_PASSWORD" ]]; then
    local pw=""
    read -r -s -p "Root-Passwort des Containers (leer = automatisch generiert): " pw || pw=""
    echo ""
    CT_PASSWORD="$pw"
  fi
}

do_install() {
  header "📝 Installiere ${APP_TITLE} (LXC + Docker All-in-One)"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_pve_host

  # Bestehenden CT (gleicher Hostname) behandeln
  local existing
  existing=$(find_ct_by_hostname "${CT_HOSTNAME_OVERRIDE:-$CT_HOSTNAME}")
  if [[ -n "$existing" ]]; then
    if $FORCE_RECREATE; then
      warn "Container ${existing} (${CT_HOSTNAME}) existiert – --force: lösche und lege neu an."
      pct stop "$existing" >/dev/null 2>&1 || true
      pct destroy "$existing" --purge
      existing=""
    else
      die "Container ${existing} mit Hostname '${CT_HOSTNAME}' existiert bereits.\n  Update: ${ONE_LINER} --update\n  Neu aufsetzen: ${ONE_LINER} --force"
    fi
  fi

  run_interactive_setup

  validate_inputs

  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(next_free_id)
    info "Nächste freie CT-ID: ${CT_ID}"
  elif ctid_in_use "$CT_ID"; then
    die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
  fi

  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-14 || true)
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD="wx-$(date +%s)"
  fi

  select_template
  select_storage

  header "🚀 Erzeuge Container ${CT_ID}"
  local net0="name=eth0,bridge=${CT_BRIDGE}"
  if [[ -n "$CT_STATIC_IP" ]]; then
    net0+=",ip=${CT_STATIC_IP}"
    [[ -n "$CT_GATEWAY" ]] && net0+=",gw=${CT_GATEWAY}"
  else
    net0+=",ip=dhcp"
  fi
  net0+=",firewall=0"

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "${CT_HOSTNAME_OVERRIDE:-$CT_HOSTNAME}"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net0"
    --unprivileged 1
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} - https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}"
    --password "$CT_PASSWORD"
  )
  if [[ -n "$CT_SSHKEY" ]]; then
    if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
      curl -fsSL --max-time 30 "$CT_SSHKEY" -o "$TMP_DIR/sshkey.pub" || die "SSH-Key-URL nicht ladbar: ${CT_SSHKEY}"
    else
      cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub" || die "SSH-Key-Datei nicht lesbar: ${CT_SSHKEY}"
    fi
    [[ -s "$TMP_DIR/sshkey.pub" ]] || die "SSH-Key leer: ${CT_SSHKEY}"
    args+=(--ssh-public-keys "$TMP_DIR/sshkey.pub")
  fi
  msg_info_create() {
    info "vCPU ${CT_CORES} | RAM ${CT_MEMORY} MB | Swap ${CT_SWAP} MB | Disk ${CT_ROOTFS} GB | Storage ${CT_STORAGE} | Bridge ${CT_BRIDGE}"
  }
  msg_info_create
  pct create "${args[@]}" || die "pct create fehlgeschlagen (Template/Storage-Parameter prüfen)."

  verify_ct_started "$CT_ID"
  # onboot explizit setzen und verifizieren (PVE 9 setzt es nicht immer zuverlässig)
  local cfg
  cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  if ! grep -qE '^onboot:[[:space:]]*1' <<< "$cfg"; then
    pct set "$CT_ID" --onboot 1 >/dev/null 2>&1 || true
    cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  fi
  if grep -qE '^onboot:[[:space:]]*1' <<< "$cfg"; then
    ok "onboot: 1 gesetzt"
  else
    warn "onboot konnte nicht verifiziert werden"
  fi

  wait_for_ct_network "$CT_ID"
  verify_ct_dns "$CT_ID"
  CT_IP_ADDR=$(resolve_ct_ip "$CT_ID")
  [[ -n "$CT_IP_ADDR" ]] || die "CT-IP konnte nicht ermittelt werden."
  info "Container-IP: ${CT_IP_ADDR}"

  local eff_ref
  eff_ref="${WX_REF:-$PINNED_REF}"
  run_inner_setup "$CT_ID" install "$eff_ref"
  verify_installation "$CT_ID" "$CT_IP_ADDR" "$UI_PORT"
  print_summary "$CT_ID" install
  ok "Installation abgeschlossen. Log: ${LOG_FILE}"
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  header "🔄 Update ${APP_TITLE} (Quellcode + Images neu bauen, Daten/Config bleiben)"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_pve_host
  validate_inputs
  resolve_ct
  ensure_ct_running "$CT_ID"

  wait_for_ct_network "$CT_ID"
  verify_ct_dns "$CT_ID"
  CT_IP_ADDR=$(resolve_ct_ip "$CT_ID")
  [[ -n "$CT_IP_ADDR" ]] || die "CT-IP konnte nicht ermittelt werden."

  # Bestehenden Port übernehmen, wenn --port/PORT nicht explizit gesetzt wurde
  if [[ "$PORT_EXPLICIT" != "1" ]]; then
    local cur_port
    cur_port=$(pct exec "$CT_ID" -- sed -n 's/^WX_PORT=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
    if [[ "$cur_port" =~ ^[0-9]+$ ]]; then
      UI_PORT="$cur_port"
    fi
  fi

  local eff_ref
  eff_ref="${WX_REF:-main}"
  run_inner_setup "$CT_ID" update "$eff_ref"
  verify_installation "$CT_ID" "$CT_IP_ADDR" "$UI_PORT"
  print_summary "$CT_ID" update
  ok "Update abgeschlossen – Daten, Admin und Konfiguration blieben erhalten. Log: ${LOG_FILE}"
}

# ── Uninstall ───────────────────────────────────────────────────────────────
do_uninstall() {
  header "🗑️  Deinstalliere ${APP_TITLE}"
  require_pve_host
  resolve_ct

  warn "Container ${CT_ID} (${CT_HOSTNAME}) wird gestoppt und gelöscht."
  warn "ALLE Daten gehen verloren: Listen, Konten, Dateien, Backups im Container."
  if ! $ASSUME_YES; then
    local answer=""
    if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
      die "Keine Bestätigung (nicht-interaktiv?) – nichts gelöscht. Erzwingen: ${ONE_LINER} --uninstall --yes"
    fi
    if [[ "$answer" != "ja" ]]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi
  pct stop "$CT_ID" >/dev/null 2>&1 || true
  pct destroy "$CT_ID" --purge
  ok "Container ${CT_ID} inkl. Daten entfernt."
}

# ── Status ──────────────────────────────────────────────────────────────────
do_status() {
  header "📊 Status ${APP_TITLE}"
  info "Installer-Version: v${INSTALLER_VERSION}"
  resolve_ct

  pct list 2>/dev/null | awk -v id="$CT_ID" 'NR>1 && $1==id {print "Container: " $1 " (" $2 ") – " $NF}'
  local state
  state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" != "running" ]]; then
    warn "Container ${CT_ID} ist nicht gestartet (${state:-unbekannt})."
    info "Starten: pct start ${CT_ID}"
    return 0
  fi

  if pct exec "$CT_ID" -- systemctl is-active --quiet wxnderlist 2>/dev/null; then
    ok "Service: wxnderlist aktiv"
  else
    err "Service: wxnderlist NICHT aktiv"
    info "Logs: pct exec ${CT_ID} -- journalctl -u wxnderlist -n 60"
  fi

  local version eff_port wx_host ip health
  version=$(pct exec "$CT_ID" -- cat "$APP_DIR/current-version" 2>/dev/null | tr -d '[:space:]' || true)
  eff_port=$(pct exec "$CT_ID" -- sed -n 's/^WX_PORT=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
  [[ -n "$eff_port" ]] || eff_port=4000
  wx_host=$(pct exec "$CT_ID" -- sed -n 's/^WX_HOST=//p' "$APP_DIR/wxnderlist.env" 2>/dev/null | tail -n 1 || true)
  ip=$(resolve_ct_ip "$CT_ID" 2>/dev/null || true)
  [[ -n "$wx_host" ]] || wx_host="$ip"

  info "Version:   ${version:-unbekannt}"
  info "WX_HOST:   ${wx_host} (CT-IP: ${ip:-?})"
  info "Port:      ${eff_port}"

  local docker_status
  docker_status=$(pct exec "$CT_ID" -- docker inspect -f '{{.State.Status}} / health={{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' wxnderlist 2>/dev/null || true)
  if [[ -n "$docker_status" ]]; then
    info "Container: ${docker_status}"
  else
    warn "Docker-Container wxnderlist nicht gefunden"
  fi

  if [[ -n "$ip" ]]; then
    health=$(curl -s -o /tmp/wx-st.$$ -w '%{http_code}' --max-time 5 "http://${ip}:${eff_port}/_health" 2>/dev/null || true)
    rm -f /tmp/wx-st.$$
    if [[ "$health" == "200" ]]; then
      ok "Web-UI: http://${ip}:${eff_port} (/_health = 200)"
    else
      warn "HTTP-Check http://${ip}:${eff_port}/_health → ${health:-000}"
    fi
  fi

  local last_backup=""
  last_backup=$(pct exec "$CT_ID" -- bash -c 'ls -1d /opt/wxnderlist/backups/wx-* 2>/dev/null | tail -n 1' 2>/dev/null || true)
  if [[ -n "$last_backup" ]]; then
    info "Letztes Backup: ${last_backup}"
  else
    info "Backups: noch keins vorhanden (Timer läuft täglich 03:00; manuell: pct exec ${CT_ID} -- /opt/wxnderlist/backup.sh)"
  fi
  info "Daten: Docker-Volume ${DATA_VOLUME} (in CT ${CT_ID})"
}

# ── Main ────────────────────────────────────────────────────────────────────
TMP_DIR=$(mktemp -d)
CT_IP_ADDR=""

if [[ "$UNINSTALL" == true ]]; then
  do_uninstall
elif [[ "$UPDATE" == true ]]; then
  do_update
elif [[ "$STATUS_CHECK" == true ]]; then
  do_status
else
  do_install
fi
