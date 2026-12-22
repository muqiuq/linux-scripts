#!/usr/bin/env bash
#
# upgrade-debian-11-to-12.sh — upgrade Debian 11 (bullseye) to Debian 12
# (bookworm), following chapter 4 of the Debian 12 release notes,
# "Upgrades from Debian 11 (bullseye)":
#   https://www.debian.org/releases/bookworm/releasenotes
#
# Default action is READ-ONLY: it checks the system and shows the planned
# changes to the APT sources. Nothing is changed unless you pass --apply.
#
#   ./upgrade-debian-11-to-12.sh                       # audit, show the plan
#   ./upgrade-debian-11-to-12.sh --apply               # run the upgrade
#   ./upgrade-debian-11-to-12.sh --apply --yes --non-interactive
#
# Options:
#   --apply               run the upgrade
#   --yes, -y             don't ask before the big steps
#   --non-interactive     never prompt: keep the local version of changed
#                         config files (dpkg --force-confdef --force-confold)
#   --third-party MODE    what to do with non-Debian APT sources:
#                           disable  comment them out (default; release notes 4.2.10)
#                           rewrite  replace bullseye with bookworm in them
#                           keep     leave them as they are
#   --skip-pre-update     don't bring Debian 11 up to date first (use this when
#                         the bullseye mirrors can no longer be reached)
#   --allow-held          continue although packages are on hold
#   --allow-removals      continue although the upgrade removes important packages
#   --cleanup             afterwards, autoremove and purge removed packages' configs
#   --reboot              reboot when the upgrade finished cleanly
#   --no-multiplexer      allow running outside tmux/screen (not recommended)
#   -h, --help            this text
#
# Steps of --apply (release notes section in brackets):
#   1. finish interrupted dpkg runs                           [4.2.12]
#   2. bring Debian 11 to its latest point release            [4.2.1, 4.2.2]
#   3. back up /etc, /var/lib/dpkg, APT state, selections     [4.1.1]
#   4. switch the APT sources to bookworm; disable backports,
#      proposed-updates, install media and third-party sources;
#      add non-free-firmware where non-free is used           [4.2.3-4.2.10, 4.3]
#   5. apt-get update, check that 12.x is what will be installed
#   6. check free disk space against APT's own estimate       [4.4.3]
#   7. show packages the upgrade would remove, ask            [4.5.2]
#   8. download every package before installing anything
#   9. minimal upgrade (upgrade without new packages)         [4.4.5]
#  10. full upgrade (dist-upgrade)                            [4.4.6]
#  11. install systemd-resolved / systemd-boot if they were in
#      use: bookworm moved them out of the systemd package    [5.1]
#  12. make sure a kernel metapackage is installed            [4.6.1]
#
# Resilience:
#   - Restarts itself inside tmux (or screen), so a dropped SSH connection
#     does not kill the upgrade. Reattach with: tmux attach -t debian-upgrade-12
#   - Records the whole session with script(1) in /var/log/debian-upgrade-12/
#     [4.4.1].
#   - Re-run it after any failure: every step checks the real state of the
#     system and continues where it stopped.
#   - Failed apt-get steps are repaired (dpkg --configure -a, apt-get -f
#     install) and retried, the last tries with APT::Immediate-Configure=0
#     [4.5.1].
#   - Pauses the apt-daily timers so unattended-upgrades can't take the lock.
#   - Until packages have been upgraded, restore-sources.sh in the backup puts
#     the old sources back. After that there is no way back: Debian does not
#     support downgrades.
#   - Never reboots unless you pass --reboot.

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
TAG="[debian-upgrade-12]"
MUX_NAME=debian-upgrade-12
LOG_DIR=/var/log/debian-upgrade-12
BACKUP_ROOT=/root/debian-upgrade-12-backups
LOCK_FILE=/run/debian-upgrade-12.lock
MIN_FREE_MB=2000       # rough check for / and /var before APT can estimate
MIN_FREE_BOOT_MB=150   # separate /boot: room for one more kernel + initrd

# If the upgrade wants to remove one of these, stop (see --allow-removals).
CRITICAL_PKGS=(openssh-server sudo systemd systemd-sysv ifupdown network-manager
               isc-dhcp-client grub-pc grub-efi-amd64 grub-efi-arm64
               linux-image-amd64 linux-image-arm64 linux-image-cloud-amd64)

APPLY=0
YES=0
NONINTERACTIVE=0
THIRD_PARTY=disable
SKIP_PRE_UPDATE=0
ALLOW_HELD=0
ALLOW_REMOVALS=0
CLEANUP=0
REBOOT=0
NO_MUX=0
ORIG_ARGS=("$@")

SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
LOG_FILE="${DEBIAN_UPGRADE_12_LOG:-}"
BACKUP_DIR=""
WORK=""

declare -a BLOCKERS=() WARNINGS=() NOTES=() EXTRA_PKGS=() STOPPED_TIMERS=()
declare -a SRC_FILES=() SRC_NEW=()
NEED_SWITCH=0
OS_ID="" OS_VER="" OS_NAME="" DEB_VERSION=""
IN_CONTAINER=0
ARCH="$(dpkg --print-architecture 2>/dev/null || echo unknown)"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_CYA=$'\033[36m'; C_BOLD=$'\033[1m'
else
  C_RESET=; C_RED=; C_GRN=; C_YEL=; C_BLU=; C_CYA=; C_BOLD=
fi

STEP_NO=0
log()  { printf '%s\n' "$*"; }
info() { printf '%s[ .. ]%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()   { printf '%s[ ok ]%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s[warn]%s %s\n' "$C_YEL" "$C_RESET" "$*"; }
err()  { printf '%s[fail]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
hdr()  { printf '\n%s== %s ==%s\n' "$C_BOLD" "$*" "$C_RESET"; }
step() { STEP_NO=$((STEP_NO + 1)); printf '\n%s[%d]%s %s%s%s\n' "$C_CYA" "$STEP_NO" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"; }
die()  { err "$*"; exit 1; }

resume_hint() {
  err "Fix the cause, then run the same command again — it continues where it stopped."
  [[ -n "$LOG_FILE" ]]   && err "session log: $LOG_FILE"
  [[ -n "$BACKUP_DIR" ]] && err "backup:      $BACKUP_DIR"
  return 0
}

on_error() {
  local rc=$? line=${BASH_LINENO[0]:-?}
  err "aborted at line $line (exit $rc)"
  ((APPLY)) && resume_hint
  exit "$rc"
}
trap on_error ERR

on_exit() {
  local t
  for t in "${STOPPED_TIMERS[@]}"; do systemctl start "$t" 2>/dev/null || true; done
  [[ -n "$WORK" && -d "$WORK" ]] && rm -rf -- "$WORK"
  return 0
}
trap on_exit EXIT

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
  exit 0
}

confirm() {
  ((YES)) && return 0
  local answer
  read -r -p "$1 [y/N] " answer < /dev/tty || return 1
  [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]
}

pkg_installed() {
  dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while (($#)); do
  case "$1" in
    --apply)            APPLY=1 ;;
    --yes|-y)           YES=1 ;;
    --non-interactive)  NONINTERACTIVE=1 ;;
    --third-party)      shift; THIRD_PARTY="${1:?--third-party needs a value}" ;;
    --skip-pre-update)  SKIP_PRE_UPDATE=1 ;;
    --allow-held)       ALLOW_HELD=1 ;;
    --allow-removals)   ALLOW_REMOVALS=1 ;;
    --cleanup)          CLEANUP=1 ;;
    --reboot)           REBOOT=1 ;;
    --no-multiplexer)   NO_MUX=1 ;;
    -h|--help)          usage ;;
    *)                  die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

case "$THIRD_PARTY" in
  disable|rewrite|keep) ;;
  *) die "--third-party must be disable, rewrite or keep" ;;
esac

[[ $EUID -eq 0 ]] || die "must run as root"

# ---------------------------------------------------------------------------
# --apply: get into tmux/screen and record the session [4.1.5, 4.4.1]
# ---------------------------------------------------------------------------
if ((APPLY)); then
  if [[ ! -t 0 || ! -t 1 ]]; then
    ((YES && NONINTERACTIVE)) || die "no terminal — to run unattended pass --yes --non-interactive"
  fi

  if [[ -z "${TMUX:-}" && -z "${STY:-}" && -t 0 ]] && ! ((NO_MUX)); then
    # Keep the window open at the end so the result stays readable.
    wrapper='bash "$@"; rc=$?; echo; read -r -p "[finished, exit $rc] press Enter to close " _; exit $rc'
    if command -v tmux >/dev/null 2>&1; then
      info "restarting inside tmux session '$MUX_NAME'"
      info "if the connection drops, log in again and run: tmux attach -t $MUX_NAME"
      sleep 3
      exec tmux new-session -A -s "$MUX_NAME" bash -c "$wrapper" _ "$SCRIPT_PATH" "${ORIG_ARGS[@]}"
    elif command -v screen >/dev/null 2>&1; then
      info "restarting inside screen session '$MUX_NAME'"
      info "if the connection drops, log in again and run: screen -r $MUX_NAME"
      sleep 3
      exec screen -S "$MUX_NAME" bash -c "$wrapper" _ "$SCRIPT_PATH" "${ORIG_ARGS[@]}"
    else
      die "run this inside tmux or screen so a dropped connection can't kill the upgrade (apt install tmux), or pass --no-multiplexer"
    fi
  fi

  if [[ -z "$LOG_FILE" ]] && command -v script >/dev/null 2>&1; then
    mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
    LOG_FILE="$LOG_DIR/upgrade-$(date +%Y%m%d-%H%M%S).log"
    export DEBIAN_UPGRADE_12_LOG="$LOG_FILE"
    exec script -q -e -f -c "$(printf '%q ' bash "$SCRIPT_PATH" "${ORIG_ARGS[@]}")" "$LOG_FILE"
  fi
fi

exec 9>"$LOCK_FILE"
flock -n 9 || die "another instance is running (lock: $LOCK_FILE)"

WORK="$(mktemp -d)"

# ---------------------------------------------------------------------------
# APT settings
# ---------------------------------------------------------------------------
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o APT::Color=0)
DPKG_OPTS=()
if ((NONINTERACTIVE)); then
  APT_OPTS+=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  DPKG_OPTS=(--force-confdef --force-confold)
  export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none
  export NEEDRESTART_SUSPEND=1 UCF_FORCE_CONFFOLD=1
fi

# ---------------------------------------------------------------------------
# System facts
# ---------------------------------------------------------------------------
read_os() {
  OS_ID="$(. /etc/os-release && echo "${ID:-}")"
  OS_VER="$(. /etc/os-release && echo "${VERSION_ID:-}")"
  OS_NAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
  DEB_VERSION="$(cat /etc/debian_version 2>/dev/null || true)"
}

in_container() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt -cq && return 0
    return 1
  fi
  [[ -f /.dockerenv || -f /run/.containerenv ]]
}

free_mb() { df -Pm -- "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
same_fs() { [[ "$(stat -c %d -- "$1")" == "$(stat -c %d -- "$2")" ]]; }

dpkg_ok() { [[ -z "$(dpkg --audit 2>/dev/null)" ]]; }

# Kernel metapackages: linux-image-* without a version number in the name.
kernel_metas() {
  dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' 2>/dev/null \
    | awk '$1 == "ii" && $2 !~ /^linux-image-[0-9]/ && $2 !~ /-dbg$/ { print $2 }' || true
}

# ---------------------------------------------------------------------------
# APT sources: plan the switch to bookworm [4.3]
#
# One-line (.list) and deb822 (.sources) files are both handled. An entry
# counts as Debian when its host is *.debian.org or its path ends in /debian
# or /debian-security, and it uses only Debian component names.
# ---------------------------------------------------------------------------
sources_files() {
  local f
  [[ -f /etc/apt/sources.list ]] && echo /etc/apt/sources.list
  for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ -f "$f" ]] && echo "$f"
  done
  return 0
}

AWK_LIB='
function is_deb_comp(c) { return c == "main" || c == "contrib" || c == "non-free" || c == "non-free-firmware" }
function map_suite(s) {
  if (s == "bullseye")                                     return "bookworm"
  if (s == "bullseye-updates")                             return "bookworm-updates"
  if (s == "bullseye-security" || s == "bullseye/updates") return "bookworm-security"
  return ""
}
function drop_suite(s)  { return s ~ /^bullseye-(backports|backports-sloppy|proposed-updates)$/ }
function alias_suite(s) { return s ~ /^(stable|oldstable|oldoldstable|testing|unstable|sid|experimental)([-\/].*)?$/ }
function host_of(u,   h) {
  h = u; sub(/^[a-z0-9+]*:\/\//, "", h); sub(/\/.*$/, "", h); sub(/^.*@/, "", h); sub(/:.*$/, "", h)
  return tolower(h)
}
function path_of(u,   p) { p = u; sub(/^[a-z0-9+]*:\/\/[^\/]*/, "", p); sub(/\/+$/, "", p); return p }
function is_debian(uri, comps,   c, n, i, h, p) {
  n = split(comps, c, /[ \t]+/)
  if (n == 0) return 0
  for (i = 1; i <= n; i++) if (c[i] != "" && !is_deb_comp(c[i])) return 0
  h = host_of(uri); p = path_of(uri)
  if (h ~ /freexian\.com$/) return 0
  return (h ~ /(^|\.)debian\.org$/ || p ~ /\/debian(-security)?$/)
}
# archive.debian.org only carries retired releases: use the live archive.
function fix_uri(u,   scheme, p) {
  if (host_of(u) != "archive.debian.org") return u
  scheme = u; sub(/:\/\/.*$/, "", scheme); p = path_of(u)
  if (p ~ /debian-security$/) return scheme "://security.debian.org/debian-security"
  return scheme "://deb.debian.org/debian"
}
# Firmware moved to its own component in bookworm [release notes 4.2.8].
function add_nff(comps) {
  if (comps ~ /(^|[ \t])non-free([ \t]|$)/ && comps !~ /non-free-firmware/) return comps " non-free-firmware"
  return comps
}
'

ONELINE_AWK='
{
  raw = $0; line = $0
  if (line ~ /^[ \t]*(#|$)/) { print raw; next }
  sub(/^[ \t]+/, "", line)
  if (line ~ /cdrom:/) {
    print "# " tag " disabled: installation media"; print "# " raw; next
  }
  n = split(line, t, /[ \t]+/)
  if (t[1] != "deb" && t[1] != "deb-src") { print raw; next }
  i = 2; opts = ""
  if (t[2] ~ /^\[/) {
    opts = t[2]
    while (opts !~ /\]$/ && i < n) { i++; opts = opts " " t[i] }
    i++
  }
  uri = t[i]; suite = t[i + 1]; comps = ""
  for (j = i + 2; j <= n; j++) comps = comps (comps == "" ? "" : " ") t[j]
  head = t[1] (opts == "" ? "" : " " opts)

  if (is_debian(uri, comps)) {
    if (alias_suite(suite)) {
      print FILENAME ": suite \"" suite "\" is an alias, use the codename bullseye" > "/dev/stderr"
      bad = 1; print raw; next
    }
    m = map_suite(suite)
    if (m != "")           { print head " " fix_uri(uri) " " m " " add_nff(comps); next }
    if (drop_suite(suite)) { print "# " tag " disabled: backports / proposed-updates"; print "# " raw; next }
    print raw; next
  }
  if (mode == "disable" || (host_of(uri) ~ /freexian\.com$/ && suite ~ /bullseye/)) {
    print "# " tag " disabled: third-party source"; print "# " raw; next
  }
  if (mode == "rewrite" && suite ~ /bullseye/) {
    s = suite; gsub(/bullseye/, "bookworm", s); print head " " uri " " s (comps == "" ? "" : " " comps); next
  }
  print raw
}
END { if (bad) exit 3 }
'

DEB822_AWK='
function flush(   i, key, v, uri, us, nus, ss, k, s, m, changed, disable, reason, newsuites, newcomps, newuris, ns) {
  if (n == 0) return
  split("", idx); split("", val)
  for (i = 1; i <= n; i++) {
    if (buf[i] ~ /^[A-Za-z][A-Za-z0-9-]*:/) {
      key = tolower(substr(buf[i], 1, index(buf[i], ":") - 1))
      v = substr(buf[i], index(buf[i], ":") + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
      idx[key] = i; val[key] = v
    }
  }
  disable = 0; reason = ""; newsuites = ""; newcomps = ""; newuris = ""
  if (("uris" in idx) && ("suites" in idx) && tolower(val["enabled"]) != "no") {
    nus = split(val["uris"], us, /[ \t]+/); uri = us[1]
    if (is_debian(uri, val["components"])) {
      k = split(val["suites"], ss, /[ \t]+/); changed = 0; ns = ""
      for (i = 1; i <= k; i++) {
        s = ss[i]
        if (alias_suite(s)) {
          print FILENAME ": suite \"" s "\" is an alias, use the codename bullseye" > "/dev/stderr"; bad = 1
        }
        m = map_suite(s)
        if (m != "")          { ns = ns (ns == "" ? "" : " ") m; changed = 1 }
        else if (drop_suite(s)) changed = 1
        else                    ns = ns (ns == "" ? "" : " ") s
      }
      if (changed) {
        if (ns == "") { disable = 1; reason = "backports / proposed-updates" }
        else {
          newsuites = ns
          if ("components" in idx) newcomps = add_nff(val["components"])
          for (i = 1; i <= nus; i++) newuris = newuris (newuris == "" ? "" : " ") fix_uri(us[i])
        }
      }
    } else if (mode == "disable" || (host_of(uri) ~ /freexian\.com$/ && val["suites"] ~ /bullseye/)) {
      disable = 1; reason = "third-party source"
    } else if (mode == "rewrite" && val["suites"] ~ /bullseye/) {
      newsuites = val["suites"]; gsub(/bullseye/, "bookworm", newsuites)
    }
  }
  if (disable) print "# " tag " disabled: " reason
  for (i = 1; i <= n; i++) {
    if (newsuites != "" && i == idx["suites"])                       { print "Suites: " newsuites; continue }
    if (newcomps != "" && i == idx["components"])                    { print "Components: " newcomps; continue }
    if (newuris != "" && i == idx["uris"])                           { print "URIs: " newuris; continue }
    if (disable && ("enabled" in idx) && i == idx["enabled"])        { print "Enabled: no"; continue }
    print buf[i]
  }
  if (disable && !("enabled" in idx)) print "Enabled: no"
  n = 0
}
/^[ \t]*$/ { flush(); print; next }
{ buf[++n] = $0 }
END { flush(); if (bad) exit 3 }
'

plan_sources() {
  local f out rc prog mode i=0
  SRC_FILES=(); SRC_NEW=(); NEED_SWITCH=0
  # Third-party sources are only touched while the system is still on 11, so
  # a later run does not disable sources you re-enabled for bookworm.
  mode="$THIRD_PARTY"
  [[ "$OS_VER" == 11 ]] || mode=keep
  while read -r f; do
    i=$((i + 1)); out="$WORK/sources.$i"
    if [[ "$f" == *.sources ]]; then prog="$AWK_LIB$DEB822_AWK"; else prog="$AWK_LIB$ONELINE_AWK"; fi
    rc=0
    awk -v mode="$mode" -v tag="$TAG" "$prog" "$f" > "$out" 2> "$out.err" || rc=$?
    if ((rc == 3)); then
      while read -r line; do BLOCKERS+=("$line"); done < "$out.err"
      continue
    elif ((rc != 0)); then
      die "could not parse $f: $(cat "$out.err")"
    fi
    if ! cmp -s "$f" "$out"; then
      SRC_FILES+=("$f"); SRC_NEW+=("$out"); NEED_SWITCH=1
    fi
  done < <(sources_files)
}

show_source_plan() {
  local i
  for i in "${!SRC_FILES[@]}"; do
    log ""
    diff -u --label "${SRC_FILES[$i]} (now)" --label "${SRC_FILES[$i]} (planned)" \
      "${SRC_FILES[$i]}" "${SRC_NEW[$i]}" || true
  done
}

# ---------------------------------------------------------------------------
# APT helpers
# ---------------------------------------------------------------------------
repair_dpkg() {
  info "repairing: dpkg --configure -a, apt-get -f install"
  dpkg "${DPKG_OPTS[@]}" --configure -a || true
  apt-get "${APT_OPTS[@]}" -y -f install || true
}

# apt-get update, retried. apt-get exits 0 on some fetch errors, so the
# output is checked as well.
apt_update() {
  local attempt out="$WORK/apt-update.out"
  for attempt in 1 2 3; do
    if LC_ALL=C apt-get "${APT_OPTS[@]}" update 2>&1 | tee "$out" \
       && ! grep -Eq '^(Err:|E: |W: Failed to fetch|W: Some index files failed)' "$out"; then
      return 0
    fi
    warn "apt-get update reported errors (attempt $attempt/3)"
    ((attempt < 3)) && sleep $((attempt * 15))
  done
  return 1
}

# apt-get with repair between attempts. The last attempts use
# APT::Immediate-Configure=0 [release notes 4.5.1].
apt_retry() {
  local attempt
  local -a extra=()
  for attempt in 1 2 3; do
    if apt-get "${APT_OPTS[@]}" "${extra[@]}" -y "$@"; then return 0; fi
    warn "apt-get $* failed (attempt $attempt/3)"
    ((attempt < 3)) || break
    repair_dpkg
    extra=(-o APT::Immediate-Configure=0)
    sleep 5
  done
  return 1
}

pause_apt_timers() {
  local t
  for t in apt-daily.timer apt-daily-upgrade.timer; do
    if systemctl is-active -q "$t" 2>/dev/null; then
      systemctl stop "$t" && STOPPED_TIMERS+=("$t")
    fi
  done
  ((${#STOPPED_TIMERS[@]})) && info "paused ${STOPPED_TIMERS[*]} (started again on exit)"
  return 0
}

# Prints "<download MB> <install MB>" from APT's own estimate, -1 if unknown.
apt_space_estimate() {
  local out
  # Trivial-Only makes apt-get stop (exit 1) after printing the summary.
  out="$(LC_ALL=C apt-get "${APT_OPTS[@]}" -o APT::Get::Trivial-Only=true dist-upgrade 2>&1 || true)"
  awk '
    function mb(num, unit) {
      gsub(",", "", num); num += 0
      if (unit == "B")  return num / 1e6
      if (unit == "kB") return num / 1e3
      if (unit == "MB") return num
      if (unit == "GB") return num * 1e3
      return -1
    }
    /^Need to get / {
      l = $0; sub(/^Need to get /, "", l); sub(/ of archives.*$/, "", l)
      if (index(l, "/")) l = substr(l, index(l, "/") + 1)
      split(l, a, " "); dl = mb(a[1], a[2])
    }
    /^After this operation, / {
      l = $0; sub(/^After this operation, /, "", l); split(l, a, " ")
      inst = (l ~ /freed/) ? 0 : mb(a[1], a[2])
    }
    END { printf "%d %d\n", (dl == "" ? -1 : dl), (inst == "" ? -1 : inst) }
  ' <<<"$out"
}

# ---------------------------------------------------------------------------
# Checks (read-only)
# ---------------------------------------------------------------------------
run_checks() {
  local x n

  read_os
  in_container && IN_CONTAINER=1

  hdr "System"
  log "  OS:        ${OS_ID:-?} ${OS_VER:-?} (${OS_NAME:-?}), /etc/debian_version ${DEB_VERSION:-?}"
  log "  arch:      $ARCH"
  log "  kernel:    $(uname -r)$( ((IN_CONTAINER)) && echo '  (container: kernel and boot checks skipped)')"

  [[ "$OS_ID" == debian ]] || BLOCKERS+=("this is not Debian (ID=$OS_ID)")
  case "$OS_VER" in
    11|12) ;;
    *) BLOCKERS+=("Debian ${OS_VER:-?} — this script only upgrades 11 to 12") ;;
  esac
  if pkg_installed proxmox-ve || pkg_installed pve-manager; then
    BLOCKERS+=("Proxmox VE detected — use pve7to8 and the Proxmox 7 to 8 upgrade guide instead")
  fi

  hdr "Package state [4.2.12]"
  if dpkg_ok; then
    log "  dpkg --audit: clean"
  else
    log "  dpkg --audit: problems found"
    WARNINGS+=("dpkg reports unfinished or broken packages; --apply runs dpkg --configure -a first")
  fi

  x="$(apt-mark showhold 2>/dev/null || true)"
  if [[ -n "$x" ]]; then
    log "  on hold: $(echo $x)"
    if ((ALLOW_HELD)); then
      WARNINGS+=("packages on hold may stop the upgrade: $(echo $x)")
    else
      BLOCKERS+=("packages on hold: $(echo $x) — release with 'apt-mark unhold <pkg>' or pass --allow-held")
    fi
  else
    log "  on hold: none"
  fi

  if compgen -G '/etc/apt/preferences.d/*' >/dev/null || [[ -s /etc/apt/preferences ]]; then
    log "  APT pinning: $(ls /etc/apt/preferences /etc/apt/preferences.d/* 2>/dev/null | tr '\n' ' ')"
    WARNINGS+=("APT pinning is configured — check it does not hold back bookworm packages [4.2.11]")
  fi

  if [[ "$OS_VER" == 11 ]]; then
    x="$(apt list '?narrow(?installed, ?not(?origin(Debian)))' 2>/dev/null | tail -n +2 | cut -d/ -f1 || true)"
    n=$(grep -c . <<<"$x" || true)
    if ((n)); then
      log "  not from Debian ($n): $(head -15 <<<"$x" | tr '\n' ' ')$( ((n > 15)) && echo '...')"
      NOTES+=("$n installed package(s) are not from Debian; they may block or break the upgrade [4.2.6]")
    fi
  fi

  x="$(find /etc \( -name '*.dpkg-new' -o -name '*.dpkg-old' -o -name '*.dpkg-dist' \
                  -o -name '*.ucf-old' -o -name '*.ucf-new' -o -name '*.ucf-dist' \
                  -o -name '*.merge-error' \) 2>/dev/null | head -20 || true)"
  if [[ -n "$x" ]]; then
    log "  leftover config files: $(tr '\n' ' ' <<<"$x")"
    NOTES+=("leftover .dpkg-*/.ucf-* files in /etc — merge or remove them before upgrading [4.2.7]")
  fi

  hdr "Special cases for bookworm"
  if [[ ! -L /bin ]]; then
    log "  /usr is not merged yet: usrmerge converts the system during the upgrade"
    NOTES+=("/usr will be merged during the upgrade (usrmerge)")
  fi
  x="$(systemctl is-enabled systemd-resolved.service 2>/dev/null || true)"
  if [[ "$x" == enabled* || "$(systemctl is-active systemd-resolved.service 2>/dev/null || true)" == active ]] \
     && ! pkg_installed systemd-resolved; then
    log "  systemd-resolved is in use: it is a separate package in bookworm and gets installed"
    EXTRA_PKGS+=(systemd-resolved)
  fi
  if ! ((IN_CONTAINER)) && [[ -d /sys/firmware/efi ]] && bootctl is-installed >/dev/null 2>&1 \
     && ! pkg_installed systemd-boot; then
    log "  systemd-boot is in use: it is a separate package in bookworm and gets installed"
    EXTRA_PKGS+=(systemd-boot)
  fi
  if ! ((IN_CONTAINER)); then
    x="$(kernel_metas)"
    if [[ -n "$x" ]]; then
      log "  kernel metapackage: $(echo $x)"
    elif [[ "$ARCH" == amd64 || "$ARCH" == arm64 ]]; then
      log "  no kernel metapackage: linux-image-$ARCH gets installed so you get the bookworm kernel [4.6.1]"
      EXTRA_PKGS+=("linux-image-$ARCH")
    else
      WARNINGS+=("no kernel metapackage installed — install the right linux-image-<flavour> or you stay on the old kernel [4.6.1]")
    fi
  fi
  ((${#EXTRA_PKGS[@]})) || log "  nothing special"

  hdr "Disk space [4.4.3]"
  local dir need
  for dir in / /var; do
    x="$(free_mb "$dir")"
    log "  $dir: ${x:-?} MB free"
    if [[ -n "$x" ]] && ((x < MIN_FREE_MB)); then
      WARNINGS+=("$dir has only $x MB free; an upgrade usually needs ~$MIN_FREE_MB MB (exact check after the sources are switched)")
    fi
  done
  if ! ((IN_CONTAINER)) && mountpoint -q /boot 2>/dev/null; then
    x="$(free_mb /boot)"
    log "  /boot: ${x:-?} MB free (separate file system)"
    if [[ -n "$x" ]] && ((x < MIN_FREE_BOOT_MB)); then
      BLOCKERS+=("/boot has only $x MB free, need $MIN_FREE_BOOT_MB MB — remove old kernels (apt purge linux-image-<old version>)")
    fi
  fi
  if [[ "$OS_VER" == 11 ]]; then
    need="$(du -smc /etc /var/lib/dpkg 2>/dev/null | awk 'END { print $1 }' || true)"
    x="$(free_mb "$(dirname "$BACKUP_ROOT")")"
    if [[ -n "$need" && -n "$x" ]] && ((x < need * 2 + 50)); then
      BLOCKERS+=("not enough room for the backup in $(dirname "$BACKUP_ROOT") (need about $((need * 2 + 50)) MB, have $x MB)")
    fi
  fi

  hdr "APT sources [4.3]"
  plan_sources
  if ((NEED_SWITCH)); then
    log "  planned changes:"
    show_source_plan
  else
    log "  no changes needed"
    [[ "$OS_VER" == 11 ]] && NOTES+=("the Debian sources do not mention bullseye — assuming they were already switched by hand")
  fi
  if [[ "$OS_VER" == 11 && "$THIRD_PARTY" == keep ]]; then
    WARNINGS+=("third-party sources are kept as they are (--third-party keep)")
  fi

  if ((APPLY)) && [[ -z "${TMUX:-}" && -z "${STY:-}" ]]; then
    WARNINGS+=("not running inside tmux or screen — a dropped connection can break the upgrade")
  fi
}

print_summary() {
  local f
  hdr "Summary"
  for f in "${NOTES[@]}";    do info "$f"; done
  for f in "${WARNINGS[@]}"; do warn "$f"; done
  for f in "${BLOCKERS[@]}"; do err  "$f"; done
  ((${#BLOCKERS[@]} + ${#WARNINGS[@]} + ${#NOTES[@]})) || ok "no problems found"
}

# Status after the upgrade (or when run on 12).
post_status() {
  local x latest
  hdr "Debian 12 status"
  x="$(LC_ALL=C apt-get -s dist-upgrade 2>/dev/null | grep -c '^Inst' || true)"
  if ((x)); then warn "$x package(s) still to upgrade"; else ok "all packages are up to date"; fi
  dpkg_ok && ok "dpkg --audit: clean" || warn "dpkg --audit reports problems"

  if ! ((IN_CONTAINER)); then
    latest="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|^/boot/vmlinuz-||' | sort -V | tail -1 || true)"
    if [[ -n "$latest" && "$latest" != "$(uname -r)" ]] || [[ -e /run/reboot-required ]]; then
      warn "reboot needed (running $(uname -r), newest installed ${latest:-?})"
    else
      ok "running the newest installed kernel ($(uname -r))"
    fi
  fi

  x="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{ print $1 }' | tr '\n' ' ' || true)"
  [[ -n "${x// /}" ]] && warn "failed units: $x"

  x="$(apt list '~o' 2>/dev/null | tail -n +2 | cut -d/ -f1 | tr '\n' ' ' || true)"
  [[ -n "${x// /}" ]] && info "obsolete packages (no longer in any source) [4.8]: $x"

  x="$(dpkg -l 2>/dev/null | awk '/^rc/ { print $2 }' | tr '\n' ' ' || true)"
  [[ -n "${x// /}" ]] && info "removed packages with config files left (purge with --cleanup): $x"

  x="$(grep -rlF "# $TAG disabled" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null || true)"
  if [[ -n "$x" ]]; then
    info "sources were disabled during the upgrade (marked '$TAG') — re-enable them for bookworm where needed:"
    sed 's/^/         /' <<<"$x"
  fi
  if dpkg -l 'firmware-*' 2>/dev/null | grep -q '^ii' \
     && ! grep -rqs 'non-free-firmware' /etc/apt/sources.list /etc/apt/sources.list.d; then
    info "firmware packages are installed but no source has non-free-firmware [5.1]"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Upgrade steps (--apply)
# ---------------------------------------------------------------------------
make_backup() {
  local rc
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR/apt"
  chmod 700 "$BACKUP_ROOT" "$BACKUP_DIR"
  info "backing up to $BACKUP_DIR"

  # tar exits 1 when a file changed while it was read; that's fine here.
  rc=0; tar -C / -czf "$BACKUP_DIR/etc.tar.gz" etc 2>/dev/null || rc=$?
  ((rc <= 1)) || die "backup of /etc failed (tar exit $rc)"
  rc=0; tar -C / -czf "$BACKUP_DIR/var-lib-dpkg.tar.gz" var/lib/dpkg 2>/dev/null || rc=$?
  ((rc <= 1)) || die "backup of /var/lib/dpkg failed (tar exit $rc)"
  [[ -f /var/lib/apt/extended_states ]] && cp -a /var/lib/apt/extended_states "$BACKUP_DIR/"
  dpkg --get-selections '*' > "$BACKUP_DIR/dpkg-selections.txt"
  apt-mark showmanual > "$BACKUP_DIR/apt-manual.txt" 2>/dev/null || true
  cp -a /etc/apt/sources.list* "$BACKUP_DIR/apt/" 2>/dev/null || true
  {
    echo "date:     $(date -Is)"
    echo "debian:   $DEB_VERSION"
    echo "kernel:   $(uname -r)"
    echo "links:";  ip -br link 2>/dev/null | sed 's/^/  /' || true
    echo "address:"; ip -br addr 2>/dev/null | sed 's/^/  /' || true
  } > "$BACKUP_DIR/state.txt"

  cat > "$BACKUP_DIR/restore-sources.sh" <<'RESTORE'
#!/usr/bin/env bash
# Put back the APT sources from before the upgrade.
# Only useful BEFORE packages were upgraded: Debian does not support downgrades.
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rm -f /etc/apt/sources.list
find /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) -delete
[[ -f "$here/apt/sources.list" ]] && cp -a "$here/apt/sources.list" /etc/apt/
[[ -d "$here/apt/sources.list.d" ]] && cp -a "$here/apt/sources.list.d/." /etc/apt/sources.list.d/
apt-get update
echo "old sources restored"
RESTORE
  chmod 700 "$BACKUP_DIR/restore-sources.sh"
  ln -sfn "$BACKUP_DIR" "$BACKUP_ROOT/latest"
  ok "backup written: $BACKUP_DIR"
}

check_space() {
  local dl inst arch_dir=/var/cache/apt/archives fa fu
  read -r dl inst <<<"$(apt_space_estimate)"
  if ((dl < 0 || inst < 0)); then
    warn "could not read APT's space estimate — relying on the earlier rough check"
    return 0
  fi
  fa="$(free_mb "$arch_dir")"; fu="$(free_mb /usr)"
  : "${fa:=0}" "${fu:=0}"
  log "  APT estimate: download $dl MB, additional space $inst MB"
  log "  free: $arch_dir $fa MB, /usr $fu MB"
  if same_fs "$arch_dir" /usr; then
    ((fa >= dl + inst + 300))
  else
    ((fa >= dl + 100 && fu >= inst + 200))
  fi
}

apply_upgrade() {
  local x n removed p
  local -a critical=() purge_list=()

  pause_apt_timers

  step "Finish interrupted package operations [4.2.12]"
  if dpkg_ok; then
    ok "nothing to finish"
  else
    repair_dpkg
    dpkg_ok || die "dpkg still reports problems (see: dpkg --audit) — fix them by hand first"
    ok "package database is consistent"
  fi

  if [[ "$OS_VER" == 11 ]] && ! ((NEED_SWITCH)) && [[ ! -e "$BACKUP_ROOT/latest" ]]; then
    step "Back up the system state [4.1.1]"
    make_backup
  fi

  if [[ "$OS_VER" == 11 ]] && ((NEED_SWITCH)); then
    step "Bring Debian 11 to its latest point release [4.2.1]"
    if ((SKIP_PRE_UPDATE)); then
      warn "skipped (--skip-pre-update)"
    else
      apt_update || die "apt-get update failed on Debian 11. If the bullseye mirrors are gone, point them to archive.debian.org or re-run with --skip-pre-update"
      apt_retry dist-upgrade || die "upgrading Debian 11 failed"
      read_os
      ok "Debian 11 is up to date ($DEB_VERSION)"
    fi

    step "Back up the system state [4.1.1]"
    make_backup

    step "Switch the APT sources to bookworm [4.3]"
    show_source_plan
    log ""
    confirm "Write these changes to the APT sources?" || die "stopped — nothing was changed apart from the backup"
    for x in "${!SRC_FILES[@]}"; do
      cat "${SRC_NEW[$x]}" > "${SRC_FILES[$x]}"
      ok "updated ${SRC_FILES[$x]}"
    done
  fi

  step "Update the package lists [4.4.2]"
  apt_update || die "apt-get update failed with the bookworm sources. To undo: ${BACKUP_DIR:-$BACKUP_ROOT/latest}/restore-sources.sh"
  x="$(LC_ALL=C apt-cache policy base-files 2>/dev/null | awk '/Candidate:/ { print $2 }')"
  case "$x" in
    12.*) ok "base-files $x will be installed — the target is Debian 12" ;;
    *)    die "base-files candidate is '${x:-none}', expected 12.x — check the sources in /etc/apt" ;;
  esac

  step "Check free disk space [4.4.3]"
  if ! check_space; then
    info "not enough room — cleaning the APT cache"
    apt-get clean
    check_space || die "not enough free disk space for the upgrade — free some space and re-run"
  fi
  ok "enough free space"

  step "Review what the upgrade does [4.5.2]"
  x="$(LC_ALL=C apt-get "${APT_OPTS[@]}" -s dist-upgrade 2>&1)" || die "simulating the upgrade failed:"$'\n'"$x"
  n=$(grep -c '^Inst' <<<"$x" || true)
  removed="$(awk '/^Remv/ { print $2 }' <<<"$x" | sort -u)"
  log "  $n package(s) to install or upgrade"
  if [[ -n "$removed" ]]; then
    log "  $(grep -c . <<<"$removed") package(s) to REMOVE:"
    fmt -w 76 <<<"$(echo $removed)" | sed 's/^/    /'
    for p in "${CRITICAL_PKGS[@]}"; do
      grep -qxF "$p" <<<"$removed" && critical+=("$p")
    done
  else
    log "  no packages are removed"
  fi
  if ((${#critical[@]})); then
    err "the upgrade would remove important packages: ${critical[*]}"
    ((ALLOW_REMOVALS)) || die "stopped. Find out why (apt-get -s dist-upgrade), or pass --allow-removals"
  fi
  if ((n)) || [[ -n "$removed" ]]; then
    confirm "Start the upgrade? There is no way back once packages are upgraded." \
      || die "stopped before upgrading. To undo the source change: ${BACKUP_DIR:-$BACKUP_ROOT/latest}/restore-sources.sh"
  fi

  step "Download all packages first"
  apt_retry --download-only dist-upgrade || die "downloading the packages failed"
  if ((${#EXTRA_PKGS[@]})); then
    apt_retry --download-only install "${EXTRA_PKGS[@]}" || die "downloading ${EXTRA_PKGS[*]} failed"
  fi
  ok "all packages are in the local cache"

  step "Minimal upgrade: upgrade without new packages [4.4.5]"
  apt_retry upgrade || die "the minimal upgrade failed"

  step "Full upgrade [4.4.6]"
  apt_retry dist-upgrade || die "the full upgrade failed"

  if ((${#EXTRA_PKGS[@]})); then
    step "Install packages split out or missing: ${EXTRA_PKGS[*]} [4.6.1, 5.1]"
    apt_retry install "${EXTRA_PKGS[@]}" || die "installing ${EXTRA_PKGS[*]} failed"
  fi

  step "Check the result"
  dpkg_ok || { repair_dpkg; dpkg_ok || die "dpkg --audit still reports problems"; }
  apt-get "${APT_OPTS[@]}" check >/dev/null || die "apt-get check reports broken dependencies"
  read_os
  [[ "$OS_VER" == 12 ]] || die "the system still reports Debian $OS_VER after the upgrade"
  ok "Debian $DEB_VERSION ($OS_NAME)"

  if ((CLEANUP)); then
    step "Clean up [4.7.1, 4.8]"
    apt-get "${APT_OPTS[@]}" -s autoremove --purge | awk '/^Purg|^Remv/ { print "    " $2 }'
    if confirm "Remove the packages listed above?"; then
      apt_retry autoremove --purge || warn "autoremove failed"
    fi
    x="$(dpkg -l | awk '/^rc/ { print $2 }')"
    if [[ -n "$x" ]]; then
      log "  config files left by removed packages: $(echo $x)"
      if confirm "Purge them?"; then
        mapfile -t purge_list <<<"$x"
        apt_retry purge "${purge_list[@]}" || warn "purge failed"
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
log "${C_BOLD}Debian 11 -> 12 upgrade${C_RESET}"
((APPLY)) || info "read-only mode; pass --apply to run the upgrade"
[[ -n "$LOG_FILE" ]] && info "session log: $LOG_FILE"

run_checks
print_summary

if ((${#BLOCKERS[@]})); then
  hdr "Result"
  err "fix the problems above first"
  exit 1
fi

if ! ((APPLY)); then
  hdr "Result"
  if [[ "$OS_VER" == 12 ]]; then
    post_status
  else
    ok "ready. Run with --apply inside tmux or screen (it starts tmux itself if installed)."
    info "read the release notes first: https://www.debian.org/releases/bookworm/releasenotes"
  fi
  exit 0
fi

if [[ "$OS_VER" == 11 ]]; then
  log ""
  warn "Make sure you have a backup or snapshot of this machine that you can restore."
  confirm "Upgrade this system from Debian 11 to Debian 12 now?" || die "stopped — nothing was changed"
fi

apply_upgrade
post_status

hdr "Result"
ok "the upgrade to Debian 12 finished"
[[ -n "$LOG_FILE" ]]   && info "session log: $LOG_FILE"
[[ -n "$BACKUP_DIR" ]] && info "backup:      $BACKUP_DIR"
info "after the reboot, run this script again without --apply to check the result"

if ((REBOOT)); then
  warn "rebooting in 10 seconds (Ctrl-C to cancel)"
  sleep 10
  systemctl reboot
else
  warn "no reboot was performed — reboot to start the new kernel and services"
fi
