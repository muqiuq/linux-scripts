#!/usr/bin/env bash
#
# fix-docker-boot-dns.sh — stop Docker containers from booting without DNS on
# Debian hosts that get their address (and nameserver) by DHCP via ifupdown.
#
# Default action is READ-ONLY. Nothing is changed unless you pass --apply.
#
#   ./fix-docker-boot-dns.sh                        # audit only, prints a report
#   ./fix-docker-boot-dns.sh --apply                # back up + fix what's broken
#   ./fix-docker-boot-dns.sh --apply --dry-run      # show what --apply would do
#   ./fix-docker-boot-dns.sh --apply --restart-containers
#   ./fix-docker-boot-dns.sh --list-backups
#
# Options:
#   --apply                write the fix (backup + revert.sh first)
#   --dry-run, -n          walk the --apply path, show diffs, write nothing
#   --iface NAME           interface to fix (default: the one with the default route)
#   --timeout SECONDS      how long Docker waits for a nameserver at boot (default 60)
#   --restart-containers   restart running containers that have no upstream DNS now
#   --list-backups         list earlier backups and exit
#   -h, --help             this text
#
# The problem:
#   Docker hands every container the nameservers that are in the host's
#   /etc/resolv.conf at the moment it starts that container, and a running
#   container keeps them. When the primary interface is "allow-hotplug",
#   ifup@<iface>.service brings it up in the background, networking.service
#   does not wait for it, and network-online.target is reached before the DHCP
#   lease. Docker then starts its containers with no upstream DNS server
#   (dockerd logs "DNS resolver has no external nameservers"). Everything
#   inside the containers that resolves an outside name fails until they are
#   restarted. The host itself resolves fine, which makes it confusing.
#
# What it checks / fixes:
#   1. The default-route interface is "auto", not only "allow-hotplug", in
#      /etc/network/interfaces (or a file it sources). With "auto",
#      networking.service waits for the lease before network-online.target,
#      and Docker starts after that target.
#   2. A docker.service drop-in that waits (up to --timeout seconds) until the
#      host has a nameserver before dockerd starts. Safety net only: after the
#      timeout Docker starts anyway, and when a nameserver is present the
#      check takes milliseconds.
#   3. Running containers that have no upstream DNS right now (reported;
#      restarted only with --restart-containers).
#
# Hosts that use NetworkManager or systemd-networkd are only audited for their
# wait-online service; the interface change applies to ifupdown only.
#
# Every run that changes something writes a timestamped backup plus a
# ready-to-run revert.sh. It never restarts networking and never reboots: the
# interface change takes effect at the next boot.

set -Eeuo pipefail
IFS=$'\n\t'

# ----------------------------------------------------------------------------
# Settings
# ----------------------------------------------------------------------------
WAIT_TIMEOUT=60
IFACE=""

INTERFACES_FILE=/etc/network/interfaces
DROPIN_DIR=/etc/systemd/system/docker.service.d
DROPIN_FILE=$DROPIN_DIR/wait-for-dns.conf
HELPER_FILE=/usr/local/sbin/docker-wait-for-dns
BACKUP_ROOT=/root/docker-boot-dns-backups
LOCK_FILE=/run/fix-docker-boot-dns.lock
SCRIPT_NAME=fix-docker-boot-dns.sh

APPLY=0
DRY_RUN=0
RESTART_CONTAINERS=0
BACKUP_DIR=""
CHANGES_MADE=0
declare -a FINDINGS_OK=() FINDINGS_BAD=() FINDINGS_INFO=() ACTIONS=()
declare -a IFACE_FIXES=()        # "file<TAB>iface" pairs to rewrite
declare -a BROKEN_CONTAINERS=()  # container names without upstream DNS
NEED_IFACE=0
NEED_DROPIN=0

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_BOLD=$'\033[1m'
else
  C_RESET=; C_RED=; C_GRN=; C_YEL=; C_BLU=; C_BOLD=
fi

log()  { printf '%s\n' "$*"; }
info() { printf '%s[ .. ]%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()   { printf '%s[ ok ]%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s[warn]%s %s\n' "$C_YEL" "$C_RESET" "$*"; }
err()  { printf '%s[fail]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
hdr()  { printf '\n%s== %s ==%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die()  { err "$*"; exit 1; }

on_error() {
  local rc=$? line=${BASH_LINENO[0]:-?}
  err "aborted at line $line (exit $rc)"
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    err "originals are safe in: $BACKUP_DIR"
    err "roll back with:        $BACKUP_DIR/revert.sh"
  fi
  exit "$rc"
}
trap on_error ERR

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
  exit 0
}

unit_enabled() { systemctl is-enabled "$1" 2>/dev/null || true; }
unit_active()  { systemctl is-active  "$1" 2>/dev/null || true; }

# ----------------------------------------------------------------------------
# Argument parsing
# ----------------------------------------------------------------------------
while (($#)); do
  case "$1" in
    --apply)              APPLY=1 ;;
    --dry-run|-n)         DRY_RUN=1 ;;
    --iface)              shift; IFACE="${1:?--iface needs a value}" ;;
    --timeout)            shift; WAIT_TIMEOUT="${1:?--timeout needs a value}" ;;
    --restart-containers) RESTART_CONTAINERS=1 ;;
    --list-backups)
        if [[ -d "$BACKUP_ROOT" ]]; then
          find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | sort
        else
          log "no backups yet ($BACKUP_ROOT does not exist)"
        fi
        exit 0 ;;
    -h|--help)            usage ;;
    *)                    die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

[[ "$WAIT_TIMEOUT" =~ ^[0-9]+$ ]] && ((WAIT_TIMEOUT > 0 && WAIT_TIMEOUT <= 600)) \
  || die "--timeout must be a number of seconds between 1 and 600"

((DRY_RUN)) && APPLY=1   # dry-run walks the apply path, it just doesn't write

# ----------------------------------------------------------------------------
# Preflight
# ----------------------------------------------------------------------------
preflight() {
  [[ $EUID -eq 0 ]] || die "must run as root (try: sudo $0)"
  [[ -d /run/systemd/system ]] || die "systemd is not running — this script needs it"
  systemctl cat docker.service >/dev/null 2>&1 \
    || die "docker.service not found — is Docker Engine installed?"
  command -v ip >/dev/null 2>&1 || die "'ip' (iproute2) not found"

  exec 9>"$LOCK_FILE"
  flock -n 9 || die "another instance is running (lock: $LOCK_FILE)"
}

# ----------------------------------------------------------------------------
# What the helper and the drop-in should look like
# ----------------------------------------------------------------------------
helper_content() {
  cat <<'HELPER'
#!/bin/sh
# docker-wait-for-dns — installed by fix-docker-boot-dns.sh
#
# Runs as ExecStartPre of docker.service. Waits until the host has a
# nameserver, so containers started at boot get an upstream DNS server.
# Never fails: after the timeout it exits 0 and Docker starts anyway.
#
#   docker-wait-for-dns [TIMEOUT_SECONDS]   (default 60)

timeout="${1:-60}"

# True if file $1 has a nameserver line. systemd-resolved's local stub does
# not count: Docker skips it and reads resolved's own upstream file instead.
has_ns() {
  [ -r "$1" ] || return 1
  awk '$1 == "nameserver" && $2 != "127.0.0.53" && $2 != "127.0.0.54" { f = 1 }
       END { exit !f }' "$1"
}

i=0
while [ "$i" -lt "$timeout" ]; do
  if has_ns /etc/resolv.conf || has_ns /run/systemd/resolve/resolv.conf; then
    [ "$i" -gt 0 ] && echo "docker-wait-for-dns: nameserver available after ${i}s"
    exit 0
  fi
  sleep 1
  i=$((i + 1))
done

echo "docker-wait-for-dns: no nameserver after ${timeout}s, starting Docker anyway" >&2
exit 0
HELPER
}

dropin_content() {
  cat <<DROPIN
# Installed by $SCRIPT_NAME.
# Containers get the nameservers the host has when Docker starts them, so
# wait for the network and for a nameserver first. See $HELPER_FILE.
# The leading "-" means Docker still starts if the helper is missing.
[Unit]
Wants=network-online.target
After=network-online.target

[Service]
ExecStartPre=-$HELPER_FILE $WAIT_TIMEOUT
DROPIN
}

# ----------------------------------------------------------------------------
# ifupdown: which files make up the interfaces configuration
# ----------------------------------------------------------------------------
interfaces_files() {
  local kw arg f
  [[ -f "$INTERFACES_FILE" ]] || return 0
  printf '%s\n' "$INTERFACES_FILE"
  while IFS=$' \t' read -r kw arg _; do
    [[ -n "${arg:-}" ]] || continue
    [[ "$arg" == /* ]] || arg="/etc/network/$arg"
    case "$kw" in
      source)
        # Unquoted on purpose: the argument is a glob.
        for f in $arg; do [[ -f "$f" ]] && printf '%s\n' "$f"; done ;;
      source-directory)
        for f in "$arg"/*; do
          [[ -f "$f" && "$(basename -- "$f")" =~ ^[a-zA-Z0-9_-]+$ ]] && printf '%s\n' "$f"
        done ;;
    esac
  done < "$INTERFACES_FILE"
  return 0
}

# Files that hold an "allow-hotplug ... <iface> ..." line.
hotplug_files_for() {
  local iface="$1" f
  while read -r f; do
    awk -v ifc="$iface" '$1 == "allow-hotplug" { for (i = 2; i <= NF; i++) if ($i == ifc) f = 1 }
                         END { exit !f }' "$f" && printf '%s\n' "$f"
  done < <(interfaces_files)
  return 0
}

# ----------------------------------------------------------------------------
# Container DNS state, read from the host side (works without a shell inside)
# ----------------------------------------------------------------------------
# Prints ok | broken | skip
container_dns_state() {
  local path="$1" mode="$2"
  [[ "$mode" == none || "$mode" == container:* ]] && { echo skip; return; }
  [[ -r "$path" ]] || { echo skip; return; }
  if grep -Eq '^nameserver[[:space:]]+127\.0\.0\.11([[:space:]]|$)' "$path"; then
    # Docker's embedded resolver: upstreams are listed in a comment.
    if grep -Eq '^#[[:space:]]*ExtServers:[[:space:]]*\[[^]]+\]' "$path"; then echo ok; else echo broken; fi
  else
    if grep -Eq '^nameserver[[:space:]]+[^[:space:]]' "$path"; then echo ok; else echo broken; fi
  fi
}

# ----------------------------------------------------------------------------
# Audit
# ----------------------------------------------------------------------------
audit() {
  hdr "Host resolver"
  if [[ -L /etc/resolv.conf ]]; then
    log "  /etc/resolv.conf -> $(readlink /etc/resolv.conf)"
  fi
  local ns
  ns="$(awk '$1 == "nameserver" { printf "%s ", $2 }' /etc/resolv.conf 2>/dev/null || true)"
  log "  nameservers now: ${ns:-<none>}"
  [[ -n "$ns" ]] || FINDINGS_BAD+=("the host has no nameserver in /etc/resolv.conf right now")

  hdr "Network stack"
  local nm_active nd_active ifup_enabled
  nm_active="$(unit_active NetworkManager.service)"
  nd_active="$(unit_active systemd-networkd.service)"
  ifup_enabled="$(unit_enabled networking.service)"
  log "  networking.service (ifupdown): ${ifup_enabled:-not-found}"
  log "  NetworkManager:                ${nm_active:-inactive}"
  log "  systemd-networkd:              ${nd_active:-inactive}"

  local -a ifaces=()
  if [[ -n "$IFACE" ]]; then
    ifaces=("$IFACE")
  else
    mapfile -t ifaces < <( { ip -4 route show default; ip -6 route show default; } 2>/dev/null \
                           | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1) }' | sort -u)
  fi
  if ((${#ifaces[@]} == 0)); then
    FINDINGS_BAD+=("no default route found — cannot tell which interface to check (use --iface)")
  else
    log "  default-route interface(s): ${ifaces[*]}"
  fi

  local auto_list="" hotplug_list="" iface f
  if command -v ifquery >/dev/null 2>&1 && [[ -f "$INTERFACES_FILE" ]]; then
    auto_list="$(ifquery --list 2>/dev/null || true)"
    hotplug_list="$(ifquery --allow=hotplug --list 2>/dev/null || true)"
  fi

  hdr "Interface start mode"
  for iface in "${ifaces[@]}"; do
    if grep -qxF -- "$iface" <<<"$auto_list"; then
      log "  $iface: auto (ifupdown)"
      FINDINGS_OK+=("$iface is 'auto' — networking.service waits for it before network-online.target")
    elif grep -qxF -- "$iface" <<<"$hotplug_list"; then
      log "  $iface: allow-hotplug only (ifupdown)"
      local -a files=()
      mapfile -t files < <(hotplug_files_for "$iface")
      if ((${#files[@]} == 0)); then
        FINDINGS_BAD+=("$iface is allow-hotplug, but no 'allow-hotplug $iface' line was found to change — edit it by hand")
        continue
      fi
      FINDINGS_BAD+=("$iface is only 'allow-hotplug' — network-online.target is reached before its DHCP lease")
      for f in "${files[@]}"; do IFACE_FIXES+=("$f"$'\t'"$iface"); done
      NEED_IFACE=1
    elif [[ "$nm_active" == active ]]; then
      log "  $iface: not in ifupdown config, NetworkManager is running"
      if [[ "$(unit_enabled NetworkManager-wait-online.service)" == enabled ]]; then
        FINDINGS_OK+=("NetworkManager-wait-online.service is enabled")
      else
        FINDINGS_BAD+=("NetworkManager-wait-online.service is not enabled (not changed by this script; fix: systemctl enable NetworkManager-wait-online.service)")
      fi
    elif [[ "$nd_active" == active ]]; then
      log "  $iface: not in ifupdown config, systemd-networkd is running"
      if [[ "$(unit_enabled systemd-networkd-wait-online.service)" == enabled ]]; then
        FINDINGS_OK+=("systemd-networkd-wait-online.service is enabled")
      else
        FINDINGS_BAD+=("systemd-networkd-wait-online.service is not enabled (not changed by this script; check its options before enabling it)")
      fi
    else
      warn "  $iface: not managed by ifupdown, NetworkManager or systemd-networkd — skipped"
    fi
  done

  hdr "docker.service"
  local want_dropin want_helper
  want_dropin="$(dropin_content)"
  want_helper="$(helper_content)"
  if [[ -f "$DROPIN_FILE" ]] && [[ "$(cat "$DROPIN_FILE")" == "$want_dropin" ]] \
     && [[ -f "$HELPER_FILE" && -x "$HELPER_FILE" ]] && [[ "$(cat "$HELPER_FILE")" == "$want_helper" ]]; then
    log "  $DROPIN_FILE: present (timeout ${WAIT_TIMEOUT}s)"
    FINDINGS_OK+=("Docker waits for a nameserver before it starts")
  else
    if [[ -f "$DROPIN_FILE" ]]; then
      log "  $DROPIN_FILE: present but different — will be replaced (a backup is kept)"
    else
      log "  $DROPIN_FILE: missing"
    fi
    FINDINGS_BAD+=("Docker does not wait for a nameserver before it starts")
    NEED_DROPIN=1
  fi
  if journalctl -b -u docker.service --no-pager 2>/dev/null | grep -qi 'no external nameservers'; then
    FINDINGS_INFO+=("dockerd logged 'no external nameservers' during this boot — the race happened here")
  fi

  hdr "Running containers"
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    warn "  docker CLI missing or daemon not reachable — containers not checked"
    return
  fi
  local -a ids=() rows=()
  mapfile -t ids < <(docker ps -q)
  if ((${#ids[@]} == 0)); then
    log "  none running"
    return
  fi
  mapfile -t rows < <(docker inspect -f '{{.Name}}|{{.ResolvConfPath}}|{{.HostConfig.NetworkMode}}' "${ids[@]}")
  local row name path mode state
  for row in "${rows[@]}"; do
    IFS='|' read -r name path mode <<<"$row"
    name="${name#/}"
    state="$(container_dns_state "$path" "$mode")"
    case "$state" in
      ok)     log "  $name: upstream DNS ok" ;;
      skip)   log "  $name: skipped (network mode $mode)" ;;
      broken) log "  ${C_YEL}$name: NO upstream DNS${C_RESET}"; BROKEN_CONTAINERS+=("$name") ;;
    esac
  done
  if ((${#BROKEN_CONTAINERS[@]})); then
    FINDINGS_BAD+=("${#BROKEN_CONTAINERS[@]} running container(s) have no upstream DNS: ${BROKEN_CONTAINERS[*]}")
  else
    FINDINGS_OK+=("all running containers have upstream DNS")
  fi
}

# ----------------------------------------------------------------------------
# Backup
# ----------------------------------------------------------------------------
make_backup() {
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  if ((DRY_RUN)); then
    info "[dry-run] would create backup in $BACKUP_DIR"
    return
  fi
  mkdir -p "$BACKUP_DIR/files"
  chmod 700 "$BACKUP_ROOT" "$BACKUP_DIR"
  : > "$BACKUP_DIR/created.txt"

  {
    echo "date:        $(date -Is)"
    echo "kernel:      $(uname -r)"
    echo "default via: $(ip route show default 2>/dev/null | head -1)"
    echo "resolv.conf:"
    sed 's/^/  /' /etc/resolv.conf 2>/dev/null || true
  } > "$BACKUP_DIR/state.txt"

  cat > "$BACKUP_DIR/revert.sh" <<'REVERT'
#!/usr/bin/env bash
# Undo fix-docker-boot-dns.sh: remove the files it created, put back the
# files it changed. Takes effect at the next boot (or Docker restart).
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -s "$here/created.txt" ]]; then
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    rm -f -- "$f" && echo "removed  $f"
  done < "$here/created.txt"
fi
if [[ -d "$here/files" ]]; then
  while IFS= read -r -d '' f; do
    dest="/${f#"$here/files/"}"
    cp -a -- "$f" "$dest" && echo "restored $dest"
  done < <(find "$here/files" -type f -print0)
fi
rmdir --ignore-fail-on-non-empty /etc/systemd/system/docker.service.d 2>/dev/null || true
systemctl daemon-reload
echo "done — takes effect at the next boot"
REVERT
  chmod 700 "$BACKUP_DIR/revert.sh"
  ok "backup written: $BACKUP_DIR"
}

# Remember a file before we touch it: copy it if it exists, otherwise note
# that we are creating it, so revert.sh can remove it.
backup_file() {
  local f="$1"
  ((DRY_RUN)) && return 0
  if [[ -e "$f" ]]; then
    [[ -e "$BACKUP_DIR/files$f" ]] || cp -a --parents -- "$f" "$BACKUP_DIR/files/"
  else
    grep -qxF -- "$f" "$BACKUP_DIR/created.txt" || printf '%s\n' "$f" >> "$BACKUP_DIR/created.txt"
  fi
}

# Show a diff, then write $2 into $1 (keeping the inode, owner and mode when
# the file already exists). Returns 1 if nothing changed or in dry-run.
write_file() {
  local dest="$1" tmp="$2" mode="${3:-0644}"
  if [[ -f "$dest" ]] && cmp -s "$dest" "$tmp"; then
    ok "$dest already correct — no change"
    rm -f "$tmp"; return 1
  fi
  log ""
  log "--- proposed change for $dest ---"
  if [[ -f "$dest" ]]; then diff -u "$dest" "$tmp" || true; else sed 's/^/+ /' "$tmp"; fi
  log "--- end ---"
  log ""
  if ((DRY_RUN)); then
    info "[dry-run] not writing $dest"
    rm -f "$tmp"; return 1
  fi
  backup_file "$dest"
  if [[ -f "$dest" ]]; then
    cat "$tmp" > "$dest"
  else
    install -D -m "$mode" "$tmp" "$dest"
  fi
  rm -f "$tmp"
  ok "$dest written"
  return 0
}

# ----------------------------------------------------------------------------
# Fix 1: allow-hotplug -> auto
# ----------------------------------------------------------------------------
fix_interfaces() {
  local entry file iface tmp note
  for entry in "${IFACE_FIXES[@]}"; do
    file="${entry%%$'\t'*}"
    iface="${entry#*$'\t'}"
    note="# $SCRIPT_NAME $(date +%F): was allow-hotplug, so boot did not wait for DHCP"
    tmp="$(mktemp)"
    # Replace "allow-hotplug <iface>" with "auto <iface>". If the line lists
    # several interfaces, only <iface> is moved to its own "auto" line.
    awk -v ifc="$iface" -v note="$note" '
      $1 == "allow-hotplug" {
        hit = 0; rest = ""
        for (i = 2; i <= NF; i++) { if ($i == ifc) hit = 1; else rest = rest " " $i }
        if (hit) {
          match($0, /^[ \t]*/); ind = substr($0, 1, RLENGTH)
          print ind note
          if (rest != "") print ind "allow-hotplug" rest
          print ind "auto " ifc
          next
        }
      }
      { print }
    ' "$file" > "$tmp"

    if write_file "$file" "$tmp"; then
      # Make sure ifupdown still parses the result and now sees it as auto.
      if ! ifquery --list 2>/dev/null | grep -qxF -- "$iface"; then
        cp -a -- "$BACKUP_DIR/files$file" "$file"
        die "after the edit ifupdown does not list $iface as auto — $file restored, nothing else changed"
      fi
      ACTIONS+=("$iface: allow-hotplug -> auto in $file")
      CHANGES_MADE=1
    fi
  done
}

# ----------------------------------------------------------------------------
# Fix 2: docker.service waits for a nameserver
# ----------------------------------------------------------------------------
fix_dropin() {
  local tmp changed=0
  tmp="$(mktemp)"; helper_content > "$tmp"
  if write_file "$HELPER_FILE" "$tmp" 0755; then
    chmod 0755 "$HELPER_FILE"
    changed=1
  elif ! ((DRY_RUN)) && [[ ! -x "$HELPER_FILE" ]]; then
    backup_file "$HELPER_FILE"; chmod 0755 "$HELPER_FILE"; changed=1
  fi

  tmp="$(mktemp)"; dropin_content > "$tmp"
  write_file "$DROPIN_FILE" "$tmp" 0644 && changed=1

  ((changed)) || return 0

  systemctl daemon-reload
  if systemctl show docker.service -p ExecStartPre | grep -qF "$HELPER_FILE"; then
    ok "docker.service picked up the drop-in"
  else
    warn "docker.service does not show the drop-in — check: systemctl cat docker.service"
  fi
  # The helper must return at once while the host has a nameserver.
  if timeout 5 "$HELPER_FILE" 1 >/dev/null 2>&1; then
    ok "$HELPER_FILE runs"
  else
    warn "$HELPER_FILE did not run cleanly — Docker still starts (the ExecStartPre is optional)"
  fi
  ACTIONS+=("Docker waits up to ${WAIT_TIMEOUT}s for a nameserver ($DROPIN_FILE)")
  CHANGES_MADE=1
}

# ----------------------------------------------------------------------------
# Fix 3: restart containers that are stuck without DNS
# ----------------------------------------------------------------------------
restart_containers() {
  local name ns
  ns="$(awk '$1 == "nameserver"' /etc/resolv.conf 2>/dev/null || true)"
  if [[ -z "$ns" ]]; then
    warn "the host has no nameserver right now — restarting containers would not help"
    return
  fi
  for name in "${BROKEN_CONTAINERS[@]}"; do
    if ((DRY_RUN)); then
      info "[dry-run] would run: docker restart $name"
      continue
    fi
    info "restarting $name"
    if docker restart "$name" >/dev/null; then
      ACTIONS+=("restarted container $name")
      CHANGES_MADE=1
    else
      warn "docker restart $name failed"
    fi
  done
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
preflight

log "${C_BOLD}Docker boot DNS audit${C_RESET}"
((APPLY)) || info "read-only mode; pass --apply to fix what's reported"
((DRY_RUN)) && info "dry-run: nothing will be written"

audit

hdr "Summary"
for f in "${FINDINGS_OK[@]:-}";   do [[ -n "$f" ]] && ok "$f";   done
for f in "${FINDINGS_INFO[@]:-}"; do [[ -n "$f" ]] && info "$f"; done
for f in "${FINDINGS_BAD[@]:-}";  do [[ -n "$f" ]] && warn "$f"; done

DO_CONTAINERS=$(( RESTART_CONTAINERS && ${#BROKEN_CONTAINERS[@]} > 0 ))

if (( ! NEED_IFACE && ! NEED_DROPIN && ! DO_CONTAINERS )); then
  hdr "Result"
  if ((${#BROKEN_CONTAINERS[@]})); then
    warn "boot order is fixed, but some containers still have no DNS."
    warn "restart them (or re-run with --apply --restart-containers)."
    exit 1
  fi
  ok "nothing to do"
  exit 0
fi

if ((! APPLY)); then
  hdr "Result"
  warn "issues found. Re-run with --apply (or --apply --dry-run to preview)."
  ((${#BROKEN_CONTAINERS[@]})) && warn "add --restart-containers to also restart the containers without DNS."
  exit 1
fi

hdr "Applying"
if ((NEED_IFACE || NEED_DROPIN)); then
  make_backup
  ((NEED_IFACE))  && fix_interfaces
  ((NEED_DROPIN)) && fix_dropin
fi
((DO_CONTAINERS)) && restart_containers

hdr "Result"
if ((DRY_RUN)); then
  info "dry-run complete — no changes made"
  exit 0
fi

if ((CHANGES_MADE)); then
  for a in "${ACTIONS[@]:-}"; do [[ -n "$a" ]] && ok "$a"; done
  log ""
  log "Nothing was restarted on the network side; the changes take effect at the next boot."
  log ""
  log "After the next reboot, check:"
  log "  journalctl -b -u docker | grep -i 'no external nameservers'    # should print nothing"
  log "  journalctl -b -u docker | grep docker-wait-for-dns             # how long Docker waited"
  log "  $0                                                             # audit again"
  if [[ -n "$BACKUP_DIR" ]]; then
    log ""
    log "Roll back at any time:"
    log "  $BACKUP_DIR/revert.sh"
  fi
  if ((${#BROKEN_CONTAINERS[@]})) && ! ((RESTART_CONTAINERS)); then
    log ""
    warn "containers without DNS were left running as they are: ${BROKEN_CONTAINERS[*]}"
    warn "restart them yourself, or re-run with --apply --restart-containers"
  fi
else
  ok "no changes were necessary"
fi
