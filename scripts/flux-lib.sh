#!/bin/bash
# Shared helpers for the V Rising image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs
# as arguments, so the decision can be tested without a server, Wine or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. The three volumes are the ones the marketplace spec mounts and the games hub's panel
# reads (games-website src/games/vrising): do not move them.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/mnt/vrising/server}"
FLUX_DATA_DIR="${FLUX_DATA_DIR:-/mnt/vrising/persistentdata}"
FLUX_MODS_DIR="${FLUX_MODS_DIR:-/mnt/vrising/mods}"
# Our own log is NOT under persistentdata: the hub finds the game's log as the newest
# `persistentdata/*.log` (it reads the build number out of it), and that volume is synced.
# The marketplace spec has no `ml:` mount (the install is `m:`, synced too), so flux.log lives
# in a plain container path that is not a volume: /var/log/flux.
# flux.log is on a LOCAL volume, never a synced one: it is written on every line, and on a synced
# volume that would be constant Syncthing traffic. One rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-/var/log/flux}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
# The game's own logs, one per start, named by start time. Nothing ever deleted them.
FLUX_GAME_LOG_KEEP="${FLUX_GAME_LOG_KEEP:-10}"
FLUX_GAME_PROCESS="${FLUX_GAME_PROCESS:-VRisingServer.exe}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-1829350}"
FLUX_RCON="${FLUX_RCON:-/opt/flux/flux-rcon.py}"
# SteamCMD's own folder. On this image (Ubuntu's steamcmd package, run as root) it is ~/Steam, NOT
# ~/.local/share/Steam: measured 2026-12-19 by an anonymous app_update of app 90 in the built image,
# which created /root/Steam/depotcache and /root/Steam/logs/content_log.txt. depotcache/ holds the
# manifest of each installed depot build, which SteamCMD needs to update from that build
# (flux_link_depotcache); the content log says why an update job failed where its console does not.
FLUX_STEAM_HOME="${FLUX_STEAM_HOME:-${HOME}/Steam}"
FLUX_STEAM_CONTENT_LOG="${FLUX_STEAM_CONTENT_LOG:-${FLUX_STEAM_HOME}/logs/content_log.txt}"
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-/tmp/flux-restart-requested}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# Once per start: a flux.log an older image left on the synced data volume ($@) is appended to
# the new one and deleted there, so Syncthing stops carrying it.
flux_log_migrate() {
  local old
  [ -n "${FLUX_LOG}" ] || return 0
  for old in "$@"; do
    [ -f "${old}" ] && [ "${old}" != "${FLUX_LOG}" ] || continue
    mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null
    if [ -s "${old}" ]; then
      cat "${old}" >>"${FLUX_LOG}" 2>/dev/null || continue
    fi
    rm -f "${old}" "${old}.tmp"
  done
  return 0
}

# ---------------------------------------------------------------------------------------------
# Steam branch. `default` is the PC game. `ce-1` is the build for the PlayStation 5 version,
# the same Windows server on another branch of the same app (Stunlock's 1.1.x-ps5
# instructions). Anything else is refused rather than passed to SteamCMD.
# ---------------------------------------------------------------------------------------------

# $1 = the requested branch. Prints the SteamCMD arguments for it (nothing for the default
# branch). Returns 1 for a value that is not a branch name.
flux_steam_branch_args() {
  local branch="${1:-default}"
  case "${branch}" in
    default | public | '') return 0 ;;
  esac
  if [[ ! "${branch}" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    return 1
  fi
  printf -- '-beta %s' "${branch}"
}

# $1 = SteamCMD's depotcache path, $2 = a folder on the install volume. Makes $1 a link to $2, keeping
# what $1 already held. SteamCMD updates an installed build from that build's depot manifest; when the
# manifest is not in its depotcache it asks Steam for it, and Steam refuses an anonymous login every
# manifest but the public branch's current one. The cache therefore lives as long as the install it
# describes, not as long as the container.
flux_link_depotcache() {
  mkdir -p "$2" || return 1
  [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ] && return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    cp -pR "$1"/. "$2"/ || return 1
    rm -rf "$1"
  fi
  mkdir -p "$(dirname "$1")" && ln -sfn "$2" "$1"
}

# $1 = a file. Prints its size in bytes, 0 when it does not exist.
flux_file_size() {
  if [ -f "$1" ]; then wc -c <"$1" | tr -d ' '; else echo 0; fi
}

# $1 = an appmanifest_<app>.acf. Prints the build it records.
flux_installed_build() {
  awk -F'"' '$2 == "buildid" { print $4; exit }' "$1"
}

# stdin = lines of SteamCMD's content log, $1 = the app. True when Steam refused the request code
# for one of the app's depot manifests: the installed build's manifest is not in the depotcache, so
# no update can succeed while appmanifest_<app>.acf names that build.
flux_manifest_denied() {
  awk -v app="BYldRequestDepotManifest(App: $1," '
    index($0, app) && index($0, "Failed to get manifest request code, '"'"'Access Denied'"'"'") { found = 1 }
    END { exit !found }
  '
}

# ---------------------------------------------------------------------------------------------
# The scheduled restart.
# ---------------------------------------------------------------------------------------------

# $1 = "HH:MM" (24 hour). Prints the minutes after midnight. Returns 1 for anything else,
# including an empty value, which means "no scheduled restart".
flux_restart_minute_of_day() {
  local value="$1" h m
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]}))
  m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%s' $((h * 60 + m))
}

# $1 = minute of the day the restart is set for, $2 = the current minute of the day,
# $3 = the current second of that minute. Prints how many seconds until the next restart, in
# the same timezone both minutes were taken in. A restart due this very minute is tomorrow's:
# otherwise a server that restarts at 05:00 and is back up at 05:00:40 restarts again.
flux_seconds_until() {
  local target="$1" now_min="$2" now_sec="${3:-0}" delta
  delta=$(((target - now_min) * 60 - now_sec))
  [ "${delta}" -le 0 ] && delta=$((delta + 86400))
  printf '%s' "${delta}"
}

# $1 = the warning the owner asked for, in minutes. Prints it clamped to 0..30: V Rising's
# announcerestart takes whole minutes, and a longer warning mostly keeps a server that is due
# for its update from getting it.
flux_warn_minutes() {
  local value="${1:-5}"
  [[ "${value}" =~ ^[0-9]+$ ]] || value=5
  [ "${value}" -gt 30 ] && value=30
  printf '%s' "${value}"
}

# ---------------------------------------------------------------------------------------------
# The supervisor's restart budget: a server that keeps dying is not fixed by restarting it in
# the same container forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. Only a server that ended on its own counts against the
# budget: a scheduled restart is the plan working, and a stop was asked for.
flux_restart_counts() {
  case "$1" in
    scheduled*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The game's logs.
# ---------------------------------------------------------------------------------------------

# $1 = number to keep, then the log files NEWEST FIRST. Prints the ones to delete.
flux_logs_to_prune() {
  local keep="$1" i=0 f
  shift
  for f in "$@"; do
    i=$((i + 1))
    [ "${i}" -gt "${keep}" ] && printf '%s\n' "${f}"
  done
  return 0
}

flux_prune_game_logs() {
  local f logs=()
  # shellcheck disable=SC2012  # names are ours: <date>-VRisingServer.log, no spaces
  mapfile -t logs < <(ls -t "${FLUX_DATA_DIR}"/*-VRisingServer.log 2>/dev/null)
  while IFS= read -r f; do
    [ -n "${f}" ] && rm -f "${f}"
  done < <(flux_logs_to_prune "${FLUX_GAME_LOG_KEEP}" "${logs[@]}")
}

# ---------------------------------------------------------------------------------------------
# The running server.
# ---------------------------------------------------------------------------------------------

flux_game_pid() {
  pgrep -f "${FLUX_GAME_PROCESS}" 2>/dev/null | head -1
}

# One RCON command, quietly. Prints the reply; returns the client's status.
flux_rcon() {
  python3 "${FLUX_RCON}" "$@" 2>/dev/null
}
