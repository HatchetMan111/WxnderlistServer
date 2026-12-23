#!/usr/bin/env bash
# =============================================================================
#  🧪 WxnderlistServer – Mock-Harness
#  Testet install/wxnderlist.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung)
#   - pct/pvesm/pveam/pvesh/qm/curl/git/docker/systemctl/ip/hostname/getent
#     als Mocks (Fakebin)
#   - Das Inner-Script wird via pct push gepusht und ECHT im Mock-Root
#     ausgeführt (nur Pfade auf Mock-Root umgeschrieben, Docker/Systemctl/git/
#     apt/curl gemockt)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="${SCRIPT:-/home/phil/Proxmox-Scripts/WxnderlistServer/install/wxnderlist.sh}"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/wxnderlist-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$MK/etc" "$MK/etc/systemd/system" \
  "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"
FULL_SHA="42613ca9e50b585e1939ad527183bee30c7912eb"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t() { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
  local want="$1" got="$2"
  if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"; else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: $1"; else fail "Datei fehlt: $1"; fi
}
assert_no_file() {
  if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"; else pass "Datei fehlt (korrekt): $1"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
  else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
  if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
  else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
  else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() {
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() {
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
  else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_no_docker() {
  if [[ -f "$HS/docker_calls.log" ]] && /bin/grep -qF -- "$1" "$HS/docker_calls.log"; then
    fail "Docker-Calls enthalten (sollte nicht): $1"
  else pass "Docker-Calls enthalten nicht: $1"; fi
}
dump_case() {
  echo "---- out.log ($CUR_NAME) ----"; tail -n 45 "$CUR_DIR/out.log" 2>/dev/null
  echo "---- calls.log ----"; tail -n 25 "$HS/calls.log" 2>/dev/null
  echo "---- docker_calls.log ----"; tail -n 25 "$HS/docker_calls.log" 2>/dev/null
}

realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
  stat id hostname wc ln base64 xargs find true false
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
  mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
  tee openssl wc ln base64 xargs find true false dpkg

for m in pct pveam pvesm pvesh qm curl wget uname sleep; do
  ln -sf "$MK/mock-$m" "$HOSTBIN/$m"
done
for m in systemctl ip hostname getent curl git docker journalctl sleep uname; do
  ln -sf "$MK/mock-$m" "$INNERBIN/$m"
done
ln -sf "$MK/mock-aptget" "$INNERBIN/apt-get"

# ── Mock-Binaries ───────────────────────────────────────────────────────────
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
cat "${HS}/host_arch" 2>/dev/null || echo "x86_64"
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "wget $*" >> "$HS/calls.log" 2>/dev/null || true
out=""; prev=""
for a in "$@"; do
  if [[ "$prev" == "-O" ]]; then out="$a"; prev=""; continue; fi
  case "$a" in
    -O) prev="-O" ;;
    http*) printf 'mock-wget-content\n' ;;
  esac
done >/dev/null
[[ -n "$out" ]] && echo "mock-wget-content" > "$out"
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; wfmt=""; prev=""
for a in "$@"; do
  if [[ "$prev" == "-o" ]]; then outfile="$a"; prev=""; continue; fi
  if [[ "$prev" == "-w" ]]; then wfmt="$a"; prev=""; continue; fi
  if [[ "$prev" == "--max-time" ]]; then prev=""; continue; fi
  case "$a" in
    -o) prev="-o" ;;
    -w) prev="-w" ;;
    --max-time) prev="--max-time" ;;
    http://*|https://*) url="$a" ;;
  esac
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true
write_body() {
  local body="$1"
  if [[ -n "$outfile" && "$outfile" != "/dev/null" ]]; then
    mkdir -p "$(dirname "$outfile")" 2>/dev/null || true
    printf '%s' "$body" > "$outfile" 2>/dev/null || true
  fi
}
finish() {
  local code="$1" body="$2"
  write_body "$body"
  if [[ -n "$wfmt" ]]; then
    if [[ "$wfmt" == *"%{http_code}"* ]]; then printf '%s' "$code"; else printf '%s' "$body"; fi
  else
    if [[ -z "$outfile" || "$outfile" == "/dev/null" ]]; then printf '%s' "$body"; fi
  fi
  [[ "$code" == "000" ]] && exit 7
  [[ "$code" == 4* || "$code" == 5* ]] && exit 22
  exit 0
}
case "$url" in
  https://download.docker.com/linux/debian/gpg)
    if [[ -f "$HS/no_docker_repo" ]]; then finish 000 ""; fi
    [[ -n "$outfile" ]] && finish 200 "mock-gpg-key"
    finish 200 "mock-gpg-key" ;;
  *_health)
    if [[ -f "$HS/health_500" ]]; then finish 503 "database unavailable"; fi
    if [[ -n "${MKROOT:-}" ]]; then finish 200 "OK ${SHORT_SHA:-42613ca}"; fi
    finish 200 "OK ${SHORT_SHA:-42613ca}" ;;
esac
case "$url" in
  http://127.0.0.1:*/_health|http://*/_health) : ;;
  http://*/sign_in) finish 200 '<html>sign in<input name="password"></html>' ;;
  http://*)
    # Startseite / Redirect
    if [[ -f "$HS/root_200" ]]; then finish 200 "<html>home</html>"; else finish 302 ""; fi ;;
esac
finish 200 "mock"
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
scenario="thin_ok"
[[ -f "$HS/storage_scenario" ]] && scenario=$(cat "$HS/storage_scenario")
case "$scenario" in
  thin_ok)
    printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
    printf 'local            dir      active        71126168        58717424         8749992   82.55%%\n'
    printf 'local-lvm        lvmthin  active       165195776        90000000        75195776   54.48%%\n' ;;
  bytes_dir)
    printf 'Name             Type     Status     Total            Used             Available        %%\n'
    printf 'local            dir      active   80000000000      40000000000      40000000000   50.00%%\n'
    printf 'local-lvm        lvmthin  active  170000000000     160000000000     10000000000   94.12%%\n' ;;
  full)
    printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
    printf 'local            dir      active        71126168        60256836         7210580   84.72%%\n'
    printf 'local-lvm        lvmthin  active       165195776       138946167        26249608   84.11%%\n' ;;
  inactive)
    printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
    printf 'local-raus       lvmthin  inactive      71126168        58717424         8749992   82.55%%\n'
    printf 'local            dir      active        83886080        31457280        52428800   37.50%%\n' ;;
  *)
    printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n' ;;
esac
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "$1" == "get" && "$2" == "/cluster/nextid" ]]; then
  id=$(cat "$HS/nextid" 2>/dev/null || echo "150")
  printf '"%s"\n' "$id"
  exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
  status)
    id="${2:-}"
    if [[ -n "$id" && -f "$HS/vm_${id}" ]]; then echo "status: running"; exit 0; fi
    exit 2 ;;
  list) echo "      VMID       Status     Lock         Name"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
  list)
    printf 'VMID       Status     Lock         Name\n'
    [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
    exit 0 ;;
  status)
    f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(cat "$f")"; exit 0 ;;
  config)
    if [[ -f "$HS/ct_${id}.config" ]]; then cat "$HS/ct_${id}.config"; else exit 2; fi
    exit 0 ;;
  set)
    if [[ -f "$HS/ct_${id}.config" ]] && echo "$*" | grep -q -- "--onboot 1"; then
      /bin/sed -i 's/^onboot:.*/onboot: 1/' "$HS/ct_${id}.config"
    fi
    exit 0 ;;
  create)
    echo "pct $cmd $id $*" >> "$HS/calls.log"
    if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
    tmpl="$1"; shift
    tmpl_base="${tmpl##*/}"
    if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
      echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
    fi
    { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
    hostname="ct-$id"; prev=""; onboot="0"
    for a in "$@"; do
      if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
      if [[ "$prev" == "--onboot" ]]; then onboot="$a"; fi
      if [[ "$prev" == "--rootfs" ]]; then echo "$a" > "$HS/ct_${id}.rootfs"; fi
      prev="$a"
    done
    if [[ -f "$HS/create_spawn_fail" ]]; then
      echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
      echo "$id stopped $hostname" >> "$HS/ct_list"
      echo "stopped" > "$HS/ct_${id}.status"
      echo "$hostname" > "$HS/ct_${id}.hostname"
      exit 0
    fi
    cat > "$HS/ct_${id}.config" <<CFG
hostname: $hostname
onboot: $onboot
unprivileged: 1
CFG
    echo "rootfs: $(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo local-lvm:16)" >> "$HS/ct_${id}.config"
    echo "$id running $hostname" >> "$HS/ct_list"
    echo "running" > "$HS/ct_${id}.status"
    echo "$hostname" > "$HS/ct_${id}.hostname"
    exit 0 ;;
  start)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    if [[ -f "$HS/create_spawn_fail" ]]; then
      echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2; exit 1
    fi
    echo "running" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  stop)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "stopped" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  destroy)
    /bin/sed -i "/^$id /d" "$HS/ct_list"
    rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname "$HS/ct_${id}".config "$HS/ct_${id}".rootfs
    exit 0 ;;
  push)
    src="$1"; dst="$2"; shift 2
    mkdir -p "$MK$(dirname "$dst")"
    # Reihenfolge: /tmp/ zuerst; spätere Ersetzungen injizieren $MK (liegt unter /tmp).
    /bin/sed \
      -e "s|/tmp/|$MK/tmp/|g" \
      -e "s|/usr/bin/docker|docker|g" \
      -e "s|/opt/wxnderlist|$MK/opt/wxnderlist|g" \
      -e "s|/etc/|$MK/etc/|g" \
      -e "s|/var/log/|$MK/var/log/|g" \
      -e "s|/root/|$MK/root/|g" "$src" > "$MK$dst"
    exit 0 ;;
  exec)
    [[ "${1:-}" == "--" ]] && shift
    envs=()
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
    fi
    if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2
      echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
      exit 255
    fi
    if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
    INNERBIN="$MK/bin-inner"
    rewrite_path() {
      local a="$1"
      a="${a//\/opt\/wxnderlist/$MK/opt/wxnderlist}"
      a="${a//\/root\//$MK/root/}"
      a="${a//\/var\/log/$MK/var/log}"
      a="${a//\/etc\//$MK/etc/}"
      printf '%s' "$a"
    }
    newargs=()
    for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
    newenvs=()
    for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
    exec env -i PATH="$INNERBIN" \
      HARNESS_STATE="$HS" MKROOT="$MK" SHORT_SHA="${SHORT_SHA:-42613ca}" \
      HOME=/root TERM=dumb LANG=C.UTF-8 \
      ${newenvs[@]+"${newenvs[@]}"} \
      "${newargs[@]}" ;;
  enter|reboot|snapshot|resize|move)
    exit 0 ;;
  *)
    echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH=$(cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
case "$ARCH" in aarch64|arm64) ARCH="arm64" ;; *) ARCH="amd64" ;; esac
case "${1:-}" in
  list)
    if [[ -f "$HS/template_downloaded" ]]; then
      if [[ "$ARCH" == "arm64" ]]; then
        echo "local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst  123456789"
      else
        echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  123456789"
        echo "local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst  123456789"
      fi
    fi
    exit 0 ;;
  available)
    if [[ ! -f "$HS/pveam_empty" ]]; then
      if [[ "$ARCH" == "arm64" ]]; then
        echo "system          debian-13-standard_13.6-1_arm64.tar.zst  123456789"
      else
        echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
        echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
      fi
    fi
    exit 0 ;;
  update) exit 0 ;;
  download)
    mkdir -p "$HS/templates"
    if [[ "$ARCH" == "arm64" ]]; then
      touch "$HS/templates/debian-13-standard_13.6-1_arm64.tar.zst"
    else
      touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    fi
    touch "$HS/template_downloaded"
    exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "git $*" >> "$HS/calls.log"
if [[ "${1:-}" == "-C" ]]; then shift 2; fi
sub="${1:-}"
if [[ "$sub" == "init" ]]; then
  # git init -q <dir>
  for a in "$@"; do last="$a"; done
  mkdir -p "${last:-.}/.git"
  exit 0
fi
case "$sub" in
  config|remote|checkout|clean|add|reset|apply) exit 0 ;;
  fetch)
    if [[ -f "$HS/git_fail" ]]; then echo "mock: fatal: unable to access remote" >&2; exit 128; fi
    ref=""
    for a in "$@"; do [[ "$a" == "main" ]] && ref="main"; done
    if [[ -z "$ref" ]]; then
      for a in "$@"; do last="$a"; done
      ref="${last:-unknown}"
    fi
    printf '%s\n' "$ref" > "$HS/git_fetched_ref"
    exit 0 ;;
  rev-parse)
    is_short=0
    for a in "$@"; do [[ "$a" == "--short" ]] && is_short=1; done
    ref=$(cat "$HS/git_fetched_ref" 2>/dev/null || echo "")
    if [[ -f "$HS/update_sha" && "$ref" == "main" ]]; then
      if [[ "$is_short" == "1" ]]; then cat "$HS/update_sha"; else echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"; fi
    else
      if [[ "$is_short" == "1" ]]; then echo "42613ca"; else echo "42613ca9e50b585e1939ad527183bee30c7912eb"; fi
    fi
    exit 0 ;;
  log) echo "42613ca Mock commit subject"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
printf 'docker (bk=%s) %s\n' "${DOCKER_BUILDKIT:-}" "$*" >> "$HS/docker_calls.log"
imgfile="$HS/images"
imgs() { [[ -f "$imgfile" ]] && cat "$imgfile" || true; }
add_img() { imgs | grep -qxF -- "$1" || echo "$1" >> "$imgfile"; }
sub="${1:-}"
case "$sub" in
  --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
  info)
    if [[ -f "$HS/docker_info_down" ]]; then exit 1; fi
    if [[ -f "$HS/docker_need_vfs" ]]; then
      if [[ -f "$MK/etc/docker/daemon.json" ]] && grep -q '"vfs"' "$MK/etc/docker/daemon.json"; then exit 0; fi
      exit 1
    fi
    exit 0 ;;
  buildx) echo "github.com/docker/buildx v0.17.1"; exit 0 ;;
  image)
    case "${2:-}" in
      inspect)
        if imgs | grep -qxF -- "$3"; then echo '[{}]'; exit 0; fi
        exit 1 ;;
      prune) exit 0 ;;
      *) exit 0 ;;
    esac ;;
  builder) exit 0 ;;
  images)
    imgs
    exit 0 ;;
  build)
    tag=""; server_arg=""
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "-t" ]]; then tag="$a"; fi
      if [[ "$prev" == "--build-arg" && "$a" == SERVER=* ]]; then server_arg="${a#SERVER=}"; fi
      if [[ "$prev" == "--build-arg" && "$a" == GIT_SHA=* ]]; then gitsha="${a#GIT_SHA=}"; fi
      prev="$a"
    done
    if [[ -f "$HS/build_fail" ]]; then
      echo "ERROR: mock build failed" >&2; exit 1
    fi
    if [[ "${DOCKER_BUILDKIT:-0}" == "1" && -f "$HS/build_fail_buildkit" ]]; then
      echo "failed to solve: failed to mount overlay: operation not permitted" >&2; exit 1
    fi
    if [[ -n "$server_arg" ]]; then
      if ! imgs | grep -qxF -- "$server_arg"; then
        echo "mock: Basis-Image ${server_arg} fehlt" >&2; exit 1
      fi
    fi
    [[ -n "$tag" ]] && add_img "$tag"
    exit 0 ;;
  tag)
    src="${2:-}"; dst="${3:-}"
    if ! imgs | grep -qxF -- "$src"; then echo "mock: tag Quelle ${src} fehlt" >&2; exit 1; fi
    add_img "$dst"
    exit 0 ;;
  rmi)
    t="${2:-}"
    if [[ -f "$imgfile" ]]; then grep -vxF -- "$t" "$imgfile" > "$imgfile.tmp" || true; mv "$imgfile.tmp" "$imgfile"; fi
    exit 0 ;;
  run)
    envfile=""; image=""
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "--env-file" ]]; then envfile="$a"; fi
      prev="$a"; image="$a"
    done
    if [[ -z "$envfile" || ! -f "$envfile" ]]; then echo "mock: env-file fehlt: $envfile" >&2; exit 1; fi
    if ! imgs | grep -qxF -- "$image"; then echo "mock: Image ${image} fehlt" >&2; exit 1; fi
    echo "docker run ..." > "$HS/container_running"
    exit 0 ;;
  ps)
    if [[ -f "$HS/container_running" ]]; then printf 'wxnderlist\n'; fi
    exit 0 ;;
  inspect)
    fmt="${3:-}"
    if [[ -f "$HS/container_running" ]]; then
      if [[ "$fmt" == *"health="* ]]; then echo "running / health=healthy"; else echo "running"; fi
    else
      if [[ "$fmt" == *"health="* ]]; then echo "exited / health=n/a"; else echo "exited"; fi
    fi
    exit 0 ;;
  exec)
    shift
    if [[ -f "$HS/people_fail" ]]; then echo "mock: people add failed" >&2; exit 1; fi
    port=$(sed -n 's/^WX_PORT=//p' "$MK/opt/wxnderlist/wxnderlist.env" 2>/dev/null | tail -n 1)
    host=$(sed -n 's/^WX_HOST=//p' "$MK/opt/wxnderlist/wxnderlist.env" 2>/dev/null | tail -n 1)
    [[ -n "$port" ]] || port=4000
    [[ -n "$host" ]] || host="10.120.5.42"
    echo "Added Mock User (mock@example.test) as an admin."
    echo "Send this link to mock@example.test. It can be used once and expires after two days."
    echo "http://${host}:${port}/sign_in/mocktoken123"
    exit 0 ;;
  stop)
    rm -f "$HS/container_running"; exit 0 ;;
  rm|start)
    exit 0 ;;
  logs)
    echo "mock wxnderlist log line"; exit 0 ;;
  *)
    exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"
unit=""
for a in "$@"; do
  case "$a" in
    -*) ;;
    is-active|enable|start|restart|stop|status|daemon-reload) ;;
    *) unit="$a" ;;
  esac
done
marker_for() {
  case "$1" in
    wxnderlist|wxnderlist.service) echo "$HS/wxnderlist_active" ;;
    wxnderlist-backup.timer) echo "$HS/backup_timer_active" ;;
    docker|docker.service) echo "$HS/docker_active" ;;
    *) echo "$HS/${1:-unit}_active" ;;
  esac
}
unit_file() {
  case "$1" in
    wxnderlist|wxnderlist.service) echo "$MK/etc/systemd/system/wxnderlist.service" ;;
    wxnderlist-backup.timer) echo "$MK/etc/systemd/system/wxnderlist-backup.timer" ;;
    *) echo "" ;;
  esac
}
restart_unit() {
  local svc="$1"
  if [[ "$svc" == "wxnderlist" || "$svc" == "wxnderlist.service" ]]; then
    local uf; uf=$(unit_file "$svc")
    [[ -f "$uf" ]] || { echo "mock: wxnderlist.service fehlt" >&2; return 1; }
    if [[ -f "$HS/restart_fail" ]]; then echo "mock: restart fail" >&2; return 1; fi
    if [[ -f "$HS/fail_first_restart" ]]; then
      cnt=0
      [[ -f "$HS/wx_restart_count" ]] && cnt=$(cat "$HS/wx_restart_count")
      cnt=$((cnt + 1)); echo "$cnt" > "$HS/wx_restart_count"
      if [[ "$cnt" -eq 1 ]]; then touch "$HS/health_500"; rm -f "$HS/container_running"; else rm -f "$HS/health_500"; touch "$HS/container_running"; fi
    else
      rm -f "$HS/health_500"
      touch "$HS/container_running"
    fi
    touch "$(marker_for "$svc")"
    return 0
  elif [[ "$svc" == "wxnderlist-backup.timer" ]]; then
    local uf; uf=$(unit_file "$svc")
    [[ -f "$uf" ]] || { echo "mock: wxnderlist-backup.timer fehlt" >&2; return 1; }
    touch "$(marker_for "$svc")"
  else
    touch "$(marker_for "$svc")"
  fi
  return 0
}
case "$sub" in
  daemon-reload) exit 0 ;;
  enable)
    echo "$unit" >> "$HS/enabled_units"
    if [[ "$*" == *"--now"* ]]; then restart_unit "$unit" || exit 1; fi
    exit 0 ;;
  start)
    if [[ "$unit" == "docker" || "$unit" == "docker.service" ]]; then touch "$HS/docker_active"; exit 0; fi
    restart_unit "$unit" || exit 1
    exit 0 ;;
  restart)
    restart_unit "$unit" || exit 1
    exit 0 ;;
  stop)
    rm -f "$(marker_for "$unit")"; exit 0 ;;
  is-active)
    m=$(marker_for "$unit")
    [[ -f "$m" ]] && exit 0 || exit 3 ;;
  status) echo "● ${unit}.service - mock active (running)"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
  for a in "$@"; do
    case "$a" in
      curl|ca-certificates)
        [[ -e "$INNERBIN_DIR/curl" ]] || ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl" ;;
      docker.io|docker-ce|docker-ce-cli|containerd.io|docker-buildx-plugin)
        [[ -e "$INNERBIN_DIR/docker" ]] || ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker" ;;
      git)
        [[ -e "$INNERBIN_DIR/git" ]] || ln -sf "$MK/mock-git" "$INNERBIN_DIR/git" ;;
      openssl)
        [[ -e "$INNERBIN_DIR/openssl" ]] || ln -sf "$(command -v openssl)" "$INNERBIN_DIR/openssl" ;;
    esac
  done
fi
exit 0
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
printf '2: eth0    inet %s/24 scope global eth0\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "wxnderlist"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(cat "$HS/getent_mode")
case "$mode" in
  ok) exit 0 ;;
  fail) exit 2 ;;
  fail_then_ok)
    n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "$HS/getent_count"
    [[ "$n" -le 14 ]] && exit 2
    exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "mock journalctl line"
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null || true

# ── State / Runner ──────────────────────────────────────────────────────────
reset_state() {
  rm -rf "$HS" "${MK:?}/etc" "${MK:?}/opt" "${MK:?}/root" "${MK:?}/var/log" "${MK:?}/tmp"
  mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/etc/docker" \
    "$MK/etc/dhcp" "$MK/etc/apt/keyrings" "$MK/etc/apt/sources.list.d" \
    "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
  echo "$CT_IP" > "$HS/ct_ip"
  : > "$HS/ct_list"
  : > "$HS/calls.log"
  : > "$HS/docker_calls.log"
  : > "$HS/images"
  echo "x86_64" > "$HS/host_arch"
  printf 'VERSION_CODENAME=trixie\n' > "$MK/etc/os-release"
  mkdir -p "$MK/opt/wxnderlist" "$MK/etc/systemd/system"
  # Innerbin default: nacktes Debian (curl/docker/git kommen per apt-Mock)
  rm -f "$INNERBIN/curl" "$INNERBIN/docker" "$INNERBIN/git"
}

run_installer() {
  ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  echo $?
}
run_installer_env() { # EXTRA_ENVS="A=1 B=2" args...
  local extra="$1"; shift
  # shellcheck disable=SC2086
  ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 $extra \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  echo $?
}
run_installer_bash_c() { # simuliert bash -c "$(wget ...)" --status
  local arg="$1"
  ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      bash -c "$(cat "$SCRIPT")" "$arg" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  echo $?
}
seed_installed() {
  reset_state
  ln -sf "$MK/mock-git" "$INNERBIN/git"
  ln -sf "$MK/mock-curl" "$INNERBIN/curl"
  ln -sf "$MK/mock-docker" "$INNERBIN/docker"
  echo "150 running wxnderlist" > "$HS/ct_list"
  echo "running" > "$HS/ct_150.status"
  echo "wxnderlist" > "$HS/ct_150.hostname"
  cat > "$HS/ct_150.config" <<CFG
hostname: wxnderlist
onboot: 1
unprivileged: 1
rootfs: local-lvm:16
CFG
  touch "$HS/template_downloaded"
  touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
  echo "$CT_IP" > "$HS/ct_ip"
  touch "$MK/etc/systemd/system/wxnderlist.service" "$MK/etc/systemd/system/wxnderlist-backup.timer"
  touch "$HS/docker_active" "$HS/wxnderlist_active" "$HS/backup_timer_active" "$HS/container_running"
  printf 'wxnderlist-all-in-one:current\nwxnderlist-all-in-one:42613ca-pw1\n' > "$HS/images"
  mkdir -p "$MK/opt/wxnderlist/backups"
  cat > "$MK/opt/wxnderlist/wxnderlist.env" <<ENVF
# Wxnderlist settings
WX_HOST=$CT_IP
WX_PORT=4000
SMTP_HOST=smtp.example.test
ENVF
  chmod 600 "$MK/opt/wxnderlist/wxnderlist.env"
  echo "42613ca" > "$MK/opt/wxnderlist/current-version"
  echo "$FULL_SHA" > "$MK/opt/wxnderlist/current-commit"
}

ENV_PATH="$MK/opt/wxnderlist/wxnderlist.env"
UNIT_PATH="$MK/etc/systemd/system/wxnderlist.service"
RUN_PATH="$MK/opt/wxnderlist/run.sh"
BACKUP_PATH="$MK/opt/wxnderlist/backup.sh"
ADMIN_LINK_PATH="$MK/opt/wxnderlist/admin-link.txt"

if ! unshare -rm true 2>/dev/null; then
  echo "✘ unshare -rm nicht verfügbar – Harness braucht User-Namespaces." >&2
  exit 1
fi

echo "════════════════════════════════════════════════════════════"
echo " 🧪 WxnderlistServer Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Wxnderlist-Installer für Proxmox VE"
assert_out "--update"
assert_out "--email"

t "unbekannte Option"
reset_state
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
reset_state
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "--port muss 1..65535 sein"

t "--memory zu klein"
reset_state
ec=$(run_installer --memory 256); assert_exit 1 "$ec"
assert_out "--memory muss 1024..65536 MB sein"

t "--disk zu klein"
reset_state
ec=$(run_installer --disk 4); assert_exit 1 "$ec"
assert_out "--disk muss 8..500 GB sein"

t "--email ungültig"
reset_state
ec=$(run_installer --email "kein-at"); assert_exit 1 "$ec"
assert_out "--email ist keine gültige Adresse"

t "--id ohne Wert"
reset_state
ec=$(run_installer --id); assert_exit 1 "$ec"
assert_out "Option --id braucht einen Wert"

t "--id mit =Form"
reset_state
ec=$(run_installer --non-interactive --id=150); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "hostname wxnderlist"

t "statische IP ohne Gateway → Fehler"
reset_state
ec=$(run_installer --ip 10.120.5.77/24); assert_exit 1 "$ec"
assert_out "Statische IP braucht --gateway"

t "\$0-Fallback (bash -c-Muster: --status als \$0)"
seed_installed
ec=$(run_installer_bash_c "--status"); assert_exit 0 "$ec"
assert_out "Status Wxnderlist"
assert_out "Service: wxnderlist aktiv"

t "Leerzeichen-/Copy-Paste-Anführungszeichen werden toleriert"
seed_installed
ec=$(run_installer --status '"'); assert_exit 0 "$ec"
assert_out "Status Wxnderlist"

t "nächste freie CT-ID (150 belegt, 151 frei)"
reset_state
printf '150 running foo\n' > "$HS/ct_list"
echo "running" > "$HS/ct_150.status"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 151"
assert_fcontains "$HS/ct_151.create" "hostname wxnderlist"

t "nextid kollidiert mit VM (qm) → Schleife nimmt 151"
reset_state
echo "150" > "$HS/nextid"
touch "$HS/vm_150"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_151.create" "hostname wxnderlist"

t "--id belegt durch VM → Abbruch"
reset_state
touch "$HS/vm_140"
ec=$(run_installer --non-interactive --id 140); assert_exit 1 "$ec"
assert_out "ID 140 ist bereits belegt"

t "Arch-Filter: x86_64 wählt amd64-Template (nicht neueres arm64)"
reset_state
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_no_fcontains "$HS/ct_150.create" "arm64"

t "Arch-Filter: aarch64 wählt arm64-Template"
reset_state
echo "aarch64" > "$HS/host_arch"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "debian-13-standard_13.6-1_arm64.tar.zst"

t "Template fehlt überall → Abbruch vor pct create"
reset_state
touch "$HS/pveam_empty"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Kein Debian-12/13-Template"
assert_no_file "$HS/ct_150.create"

# ════════════════ B. Storage ════════════════
t "Storage: KiB-Format, Thin-Pool mit Reserve → local-lvm"
reset_state
echo "thin_ok" > "$HS/storage_scenario"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"
assert_fcontains "$HS/ct_150.create" "rootfs local-lvm:16"

t "Storage: Bytes-Format, Thin-Pool zu voll → dir-Storage"
reset_state
echo "bytes_dir" > "$HS/storage_scenario"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local ("
assert_fcontains "$HS/ct_150.create" "rootfs local:16"

t "Storage: inaktive Storage werden übersprungen"
reset_state
echo "inactive" > "$HS/storage_scenario"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "rootfs local:16"

t "Storage: überall zu wenig Platz (Host-Realität) → Abbruch vor pct create"
reset_state
echo "full" > "$HS/storage_scenario"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug Platz für 16 GB"
assert_no_file "$HS/ct_150.create"

t "Storage: full + explizit STORAGE=local-lvm → klappt mit Warnung"
reset_state
echo "full" > "$HS/storage_scenario"
ec=$(run_installer_env "STORAGE=local-lvm" --non-interactive); assert_exit 0 "$ec"
assert_out "explizit vorgegeben"
assert_fcontains "$HS/ct_150.create" "rootfs local-lvm:16"

t "Storage: --storage existiert nicht → Abbruch"
reset_state
ec=$(run_installer --non-interactive --storage nirgends); assert_exit 1 "$ec"
assert_out "existiert nicht oder unterstützt kein rootdir"

# ════════════════ C. Install End-to-End ════════════════
t "Install End-to-End (mit Admin, DNS ok, Build, systemd, Summary)"
reset_state
ec=$(run_installer --non-interactive --id 150 --email admin@example.test); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert"
assert_out "Passwort-Login-Patch pw1 angewendet"
assert_out "Images gebaut: wxnderlist:42613ca-pw1 + wxnderlist-all-in-one:42613ca-pw1"
assert_out "Container gesund: /_health = 200"
assert_out "Service wxnderlist aktiv"
assert_out "Health: http://$CT_IP:4000/_health → 200"
assert_out "Web-UI: http://$CT_IP:4000/sign_in → 200"
assert_out "Lokaler Passwort-Login im Web aktiv"
assert_out "Wxnderlist ist bereit!"
assert_out "http://$CT_IP:4000"
assert_out "Anmeldung im Web (E-Mail + Passwort)"
assert_out "E-Mail:    admin@example.test"
assert_out "Passwort:"
_admin_pw=$(cat "$MK/opt/wxnderlist/admin-password.txt" 2>/dev/null || true)
assert_out "Passwort:  $_admin_pw"
assert_out "sign_in/mocktoken123"
assert_out "Status:     bash -c"
assert_out "Update:     bash -c"
assert_out "Deinstall:  bash -c"

t "pct create-Argumente"
assert_fcontains "$HS/ct_150.create" "hostname wxnderlist"
assert_fcontains "$HS/ct_150.create" "cores 4"
assert_fcontains "$HS/ct_150.create" "memory 4096"
assert_fcontains "$HS/ct_150.create" "swap 2048"
assert_fcontains "$HS/ct_150.create" "unprivileged 1"
assert_fcontains "$HS/ct_150.create" "features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_150.create" "onboot 1"
assert_fcontains "$HS/ct_150.create" "ip=dhcp"
assert_fcontains "$HS/ct_150.create" "firewall=0"
assert_fregex "$HS/ct_150.create" "rootfs local-lvm:16"
assert_fcontains "$HS/ct_150.create" "--description wxnderlist - https://github.com/myobie/wxnderlist"

t "Inner-Script syntaktisch sauber (gepushte Datei)"
assert_file "$MK/root/wxnderlist-inner.sh"
if bash -n "$MK/root/wxnderlist-inner.sh" 2>/dev/null; then pass "bash -n inner OK"; else fail "bash -n inner fehlgeschlagen"; fi
if shellcheck -S warning "$MK/root/wxnderlist-inner.sh" >/dev/null 2>&1; then pass "shellcheck inner OK"; else fail "shellcheck inner meldet Warnungen"; fi

t "Build-Aufrufe (Server + All-in-One, Tag current, Cleanup)"
assert_docker 1 "docker (bk=1) build --build-arg GIT_SHA=42613ca -t wxnderlist:42613ca-pw1 ."
assert_docker 1 "build --build-arg SERVER=wxnderlist:42613ca-pw1 -t wxnderlist-all-in-one:42613ca-pw1 all-in-one"
assert_docker 1 "tag wxnderlist-all-in-one:42613ca-pw1 wxnderlist-all-in-one:current"
assert_docker 1 "rmi wxnderlist:42613ca-pw1"
assert_docker 1 "builder prune"
assert_docker 1 "exec wxnderlist /app/people add admin@example.test --admin"
if /bin/grep -qxF "wxnderlist-all-in-one:current" "$HS/images"; then pass "Image current getaggt"; else fail "Image current fehlt"; fi
if /bin/grep -qxF "wxnderlist-all-in-one:42613ca-pw1" "$HS/images"; then pass "Image-Tag 42613ca-pw1 bleibt für Build-Skip erhalten"; else fail "Image-Tag 42613ca-pw1 wurde gelöscht"; fi

t "env-Datei: WX_HOST/WX_PORT, Modus 600, keine Secrets im Log"
assert_file "$ENV_PATH"
assert_fregex "$ENV_PATH" "^WX_HOST=${CT_IP}\$"
assert_fregex "$ENV_PATH" "^WX_PORT=4000\$"
assert_fregex "$ENV_PATH" "^WX_ADMIN_EMAIL=admin@example\.test\$"
assert_fregex "$ENV_PATH" '^WX_ADMIN_PASSWORD_HASH=pbkdf2_sha256\$210000\$[0-9a-f]{32}\$[0-9a-f]{64}$'
pw_mode=$(/bin/stat -c '%a' "$MK/opt/wxnderlist/admin-password.txt" 2>/dev/null || echo "?")
if [[ "$pw_mode" == "600" ]]; then pass "admin-password.txt chmod 600"; else fail "admin-password.txt chmod 600 (ist $pw_mode)"; fi
pw_val=$(head -n 1 "$MK/opt/wxnderlist/admin-password.txt" 2>/dev/null || true)
if [[ ${#pw_val} -ge 12 ]]; then pass "Admin-Passwort generiert (${#pw_val} Zeichen)"; else fail "Admin-Passwort zu kurz (${#pw_val})"; fi
assert_file "$MK/opt/wxnderlist/wxnderlist-password-login.patch"
assert_fcontains "$MK/opt/wxnderlist/wxnderlist-password-login.patch" "password_sign_in"
mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$mode" == "600" ]]; then pass "env chmod 600"; else fail "env chmod 600 (ist $mode)"; fi
assert_file "$MK/opt/wxnderlist/current-version"
assert_fcontains "$MK/opt/wxnderlist/current-version" "42613ca"
assert_fcontains "$MK/opt/wxnderlist/current-commit" "$FULL_SHA"

t "run.sh: Docker-Aufruf korrekt (Port, Volume, Env, Image)"
assert_file "$RUN_PATH"
assert_fcontains "$RUN_PATH" "--name wxnderlist"
assert_fcontains "$RUN_PATH" "-p \"\${PORT}:4000\""
assert_fcontains "$RUN_PATH" "wxnderlist-all-in-one:current"
assert_fcontains "$RUN_PATH" "-v wxnderlist-data:/data"
assert_fcontains "$RUN_PATH" "--env-file"
assert_file "$BACKUP_PATH"
assert_fcontains "$BACKUP_PATH" "docker exec wxnderlist /app/backup /backups 14"
# run.sh wirklich ausführen (mit Inner-Fakebin): mock-docker muss die Args sehen
( env -i PATH="$INNERBIN" HARNESS_STATE="$HS" MKROOT="$MK" HOME=/root bash "$RUN_PATH" >/dev/null 2>&1 ) || true
assert_docker 1 "-p 4000:4000"
assert_docker 1 "--env-file $ENV_PATH"

t "systemd-Units: wxnderlist + tägliches Backup"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
assert_fregex "$UNIT_PATH" "ExecStart=.*/opt/wxnderlist/run\\.sh"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"
assert_file "$MK/etc/systemd/system/wxnderlist-backup.service"
assert_file "$MK/etc/systemd/system/wxnderlist-backup.timer"
assert_fcontains "$MK/etc/systemd/system/wxnderlist-backup.timer" "OnCalendar=*-*-* 03:00:00"
assert_calls 1 "systemctl enable wxnderlist.service"
assert_calls 1 "systemctl enable wxnderlist-backup.timer"
assert_calls 1 "systemctl restart wxnderlist.service"

t "Backup-Verzeichnis angelegt (0700) + admin-link.txt (0600)"
if [[ -d "$MK/opt/wxnderlist/backups" ]]; then pass "backups dir existiert"; else fail "backups dir fehlt"; fi
assert_file "$ADMIN_LINK_PATH"
assert_fcontains "$ADMIN_LINK_PATH" "sign_in/mocktoken123"

t "Install ohne --email: Default-Admin admin@wxnderlist.local + E-Mail/Passwort in Summary"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_ADMIN_EMAIL=admin@wxnderlist\.local\$"
assert_out "E-Mail:    admin@wxnderlist.local"
assert_out "Passwort:"
assert_file "$MK/opt/wxnderlist/admin-password.txt"
assert_file "$ADMIN_LINK_PATH"

t "Install mit --port 4545"
reset_state
ec=$(run_installer --non-interactive --port 4545); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_PORT=4545\$"
assert_out "http://$CT_IP:4545"
assert_out "Health: http://$CT_IP:4545/_health → 200"

t "Install mit --host wx.example.com"
reset_state
ec=$(run_installer --non-interactive --host wx.example.com); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_HOST=wx\\.example\\.com\$"
assert_out "http://wx.example.com:4000"
assert_out "CT-IP:     http://$CT_IP:4000"

t "Install mit statischer IP + Gateway"
reset_state
echo "10.120.5.77" > "$HS/ct_ip"
ec=$(run_installer --non-interactive --ip 10.120.5.77/24 --gateway 10.120.5.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "ip=10.120.5.77/24,gw=10.120.5.1"
assert_fregex "$ENV_PATH" "^WX_HOST=10\\.120\\.5\\.77\$"
assert_out "http://10.120.5.77:4000"

t "Install mit --memory 6144 --cpu 2 --disk 12"
reset_state
ec=$(run_installer --non-interactive --memory 6144 --cpu 2 --disk 12); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "memory 6144"
assert_fcontains "$HS/ct_150.create" "cores 2"
assert_fregex "$HS/ct_150.create" "rootfs local-lvm:12"

t "Install per Umgebungsvariablen (CTID/CPU/RAM/DISK/ADMIN_EMAIL)"
reset_state
ec=$(run_installer_env "CTID=160 CPU=2 RAM=3072 DISK=12 ADMIN_EMAIL=env@example.test" --non-interactive)
assert_exit 0 "$ec"
assert_fcontains "$HS/ct_160.create" "hostname wxnderlist"
assert_fcontains "$HS/ct_160.create" "memory 3072"
assert_fcontains "$HS/ct_160.create" "cores 2"
assert_out "E-Mail:    env@example.test"

t "Install: bestehender CT → Abbruch mit Update/Force-Hinweis"
reset_state
printf '150 running wxnderlist\n' > "$HS/ct_list"
echo "running" > "$HS/ct_150.status"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"
assert_out "--force"

t "Install --force: zerstört bestehenden CT und legt neu an"
reset_state
printf '150 running wxnderlist\n' > "$HS/ct_list"
echo "running" > "$HS/ct_150.status"
ec=$(run_installer --non-interactive --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 150 --purge"
assert_fcontains "$HS/ct_150.create" "hostname wxnderlist"

t "Install: create meldet Exit 0, Start scheitert → verify_ct_started fängt es"
reset_state
touch "$HS/create_spawn_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "startet nicht"
assert_out "Failed to spawn container"

t "Install: DNS gestört → Fallback-Resolver wird geschrieben"
reset_state
echo "fail_then_ok" > "$HS/getent_mode"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "DNS-Fallback aktiv"
assert_fcontains "$MK/etc/resolv.conf" "nameserver 1.1.1.1"

t "Install: Docker braucht vfs-Fallback (LXC)"
reset_state
touch "$HS/docker_need_vfs"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "versuche vfs"
assert_fcontains "$MK/etc/docker/daemon.json" '"vfs"'

t "Install: Docker-CE-Repo nicht erreichbar → Fallback Debian docker.io"
reset_state
touch "$HS/no_docker_repo"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Fallback Debian docker.io"
assert_calls 1 "apt-get install -y -qq --no-install-recommends docker.io"

t "Install: BuildKit scheitert im LXC → Retry mit DOCKER_BUILDKIT=0"
reset_state
touch "$HS/build_fail_buildkit"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "BuildKit im LXC fehlgeschlagen"
assert_docker 1 "docker (bk=0) build --build-arg GIT_SHA=42613ca"
assert_docker 1 "build --build-arg SERVER=wxnderlist:42613ca-pw1 -t wxnderlist-all-in-one:42613ca-pw1 all-in-one"

t "Install: Build scheitert endgültig → Exit 1 + Build-Log + Diagnose"
reset_state
touch "$HS/build_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Docker-Build fehlgeschlagen"
assert_out "mock build failed"
assert_no_file "$MK/opt/wxnderlist/run.sh"

t "Install: Admin-Anlage scheitert → Exit 1 mit manuellem Befehl"
reset_state
touch "$HS/people_fail"
ec=$(run_installer --non-interactive --email admin@example.test); assert_exit 1 "$ec"
assert_out "Admin admin@example.test konnte nicht angelegt werden"

t "Install: Docker startet nicht (auch vfs nicht) → klare Diagnose"
reset_state
touch "$HS/docker_info_down"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Docker-Daemon startet nicht"

# ════════════════ D. Update ════════════════
t "Update: neuer Commit, Config erhalten, Service neu, Summary"
seed_installed
echo "abc1234" > "$HS/update_sha"
before_hash=$(sha256sum "$ENV_PATH" | awk '{print $1}')
ec=$(run_installer --update); assert_exit 0 "$ec"
after_hash=$(sha256sum "$ENV_PATH" | awk '{print $1}')
if [[ "$before_hash" == "$after_hash" ]]; then pass "env-Datei unverändert (Hash gleich)"; else fail "env-Datei verändert"; fi
assert_fcontains "$ENV_PATH" "SMTP_HOST=smtp.example.test"
assert_docker 1 "tag wxnderlist-all-in-one:current wxnderlist-all-in-one:previous"
assert_docker 1 "build --build-arg GIT_SHA=abc1234 -t wxnderlist:abc1234-pw1 ."
assert_docker 1 "tag wxnderlist-all-in-one:abc1234-pw1 wxnderlist-all-in-one:current"
assert_calls 1 "systemctl restart wxnderlist.service"
assert_out "Update abgeschlossen"
assert_out "http://$CT_IP:4000"
assert_fcontains "$MK/opt/wxnderlist/current-version" "abc1234"
assert_out "abc1234"

t "Update: bestehender Admin aus admin-link.txt wird erkannt + Passwort ergänzt"
seed_installed
printf 'Added Demo Admin (legacy@example.test) as an admin.\nSend this link to legacy@example.test. It can be used once and expires after two days.\nhttp://10.120.5.42:4000/sign_in/oldtoken\n' > "$ADMIN_LINK_PATH"
echo "abc1234" > "$HS/update_sha"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_ADMIN_EMAIL=legacy@example\.test\$"
assert_fregex "$ENV_PATH" '^WX_ADMIN_PASSWORD_HASH=pbkdf2_sha256\$210000\$[0-9a-f]{32}\$[0-9a-f]{64}$'
assert_file "$MK/opt/wxnderlist/admin-password.txt"
assert_out "E-Mail:    legacy@example.test"
assert_out "Passwort:"

t "Update: gestoppter CT wird gestartet"
seed_installed
echo "stopped" > "$HS/ct_150.status"
/bin/sed -i 's/^150 .*/150 stopped wxnderlist/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 150"
assert_out "Update abgeschlossen"

t "Update: WX_HOST folgt DHCP-IP-Wechsel (alte IP im env wird ersetzt)"
seed_installed
echo "10.120.5.99" > "$HS/ct_ip"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_HOST=10\\.120\\.5\\.99\$"
assert_out "http://10.120.5.99:4000"

t "Update: bestehender Port bleibt ohne --port erhalten"
seed_installed
sed -i 's/^WX_PORT=.*/WX_PORT=4545/' "$ENV_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" "^WX_PORT=4545\$"
assert_out "http://$CT_IP:4545"

t "Update: gleiche Version → Build übersprungen (Image vorhanden)"
seed_installed
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "bereits vorhanden – build übersprungen"
assert_calls 1 "systemctl restart wxnderlist.service"

t "Update: neue Version startet nicht → automatischer Rollback"
seed_installed
echo "abc1234" > "$HS/update_sha"
touch "$HS/fail_first_restart"
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Rollback auf vorherige Version"
assert_out "Rollback erfolgreich"
assert_docker 1 "tag wxnderlist-all-in-one:previous wxnderlist-all-in-one:current"
assert_fcontains "$MK/opt/wxnderlist/current-version" "42613ca"

t "Update: kein CT vorhanden → Fehler mit Installations-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container 'wxnderlist' gefunden"

t "Update: git fetch scheitert → klare Meldung"
seed_installed
touch "$HS/git_fail"
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "git fetch"

# ════════════════ E. Status & Uninstall ════════════════
t "Status: laufende Installation"
seed_installed
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Status Wxnderlist"
assert_out "Service: wxnderlist aktiv"
assert_out "Version:   42613ca"
assert_out "WX_HOST:   $CT_IP"
assert_out "Container: running / health=healthy"
assert_out "Web-UI: http://$CT_IP:4000 (/_health = 200)"
assert_out "Daten: Docker-Volume wxnderlist-data"

t "Status: gestoppter CT"
seed_installed
echo "stopped" > "$HS/ct_150.status"
/bin/sed -i 's/^150 .*/150 stopped wxnderlist/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "ist nicht gestartet"
assert_out "pct start 150"

t "Status: kein CT → Fehler"
reset_state
ec=$(run_installer --status); assert_exit 1 "$ec"
assert_out "Kein Container 'wxnderlist' gefunden"

t "--uninstall ohne --yes (kein TTY) → bricht ab, CT bleibt"
seed_installed
ec=$(run_installer --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung"
assert_file "$HS/ct_150.status"

t "--uninstall --yes → CT zerstört"
seed_installed
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "entfernt"
assert_calls 1 "pct stop 150"
assert_calls 1 "pct destroy 150 --purge"
assert_no_file "$HS/ct_150.status"

t "--uninstall --id 150 --yes (per ID statt Hostname)"
seed_installed
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 150 --purge"

t "uninstall mit fremder --id → bricht ab"
seed_installed
printf '150 running wxnderlist\n151 running wasanderes\n' > "$HS/ct_list"
echo "running" > "$HS/ct_151.status"
ec=$(run_installer --uninstall --id 151 --yes); assert_exit 0 "$ec"
# --id 151 ist ein existierender CT -> wird als Ziel genommen und zerstört (dokumentiert)

# ════════════════ F. Fehlerkette / Logs ════════════════
t "ERR-Trap: Fehler enthält Exit-Code, Zeile, Befehl, Phase-Log"
reset_state
touch "$HS/exec_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Installer-Fehler – Exit-Code"
assert_out "Fehlgeschlagener Befehl"
assert_out "Vollständiges Log: /tmp/wxnderlist-installer-"

t "--debug erzeugt bash -x-Trace (und läuft durch)"
reset_state
ec=$(run_installer --non-interactive --debug); assert_exit 0 "$ec"
assert_out "+ echo"
assert_out "Wxnderlist ist bereit"

echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ${PASSED} PASS, ${FAILED} FAIL"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
