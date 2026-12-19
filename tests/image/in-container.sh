#!/bin/bash
# shellcheck disable=SC2016  # wait_for conditions are single-quoted and eval-ed later, on purpose
# Runs INSIDE the image (tests/test-image.sh). The repository's tests/ folder is mounted at /t
# and scripts/ at /s. Covers the Steam update path of the supervisor, around a stand-in SteamCMD.
set -uo pipefail
export LC_ALL=C

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }
wait_for() {
  local _
  for _ in $(seq 1 $(($2 * 5))); do
    eval "$1" && return 0
    sleep 0.2
  done
  return 1
}

# --- What the scripts need is in the image -----------------------------------------------------
for tool in steamcmd wine64 winecfg wineserver pgrep pkill tail tee find python3; do
  check "${tool} is installed" "0" "$(status command -v "${tool}")"
done
check "the image's scripts are the repository's" "0" "$(status diff -r --exclude=__pycache__ /s /opt/flux)"
check "SteamCMD runs as root with HOME=/root" "/root" "${HOME}"

# --- The supervisor, around a stand-in Steam and a stand-in server -----------------------------
# The stand-ins go in a folder put FIRST on the PATH: /opt/wine/bin is ahead of /usr/local/bin.
# steamcmd behaves like the real one where it matters: its folder on this image is ~/Steam (measured
# with the real SteamCMD, README "Measured"); an installed build is updated from its manifest in
# ~/Steam/depotcache, and without it the manifest is asked of Steam, which refuses any build but the
# public one (/tmp/standin-build): that ends "state is 0x6" and the refusal is in the content log.
bin=/opt/standin/bin
mkdir -p "${bin}" /root/.wine/drive_c
cat >"${bin}/steamcmd" <<'STUB'
#!/bin/bash
dir=""
for a in "$@"; do [ "${prev:-}" = "+force_install_dir" ] && dir="$a"; prev="$a"; done
echo "$*" >>/tmp/steamcmd-calls
[ -n "${dir}" ] || exit 0
acf="${dir}/steamapps/appmanifest_1829350.acf"
steam="${HOME}/Steam"
# A download that is still running when the stop arrives (only while a record of the install exists /
# only for the install over the top, as asked).
if [ -f /tmp/.slow ] || { [ -f /tmp/.slow-fresh ] && [ ! -f "${acf}" ] && [ -f "${dir}/VRisingServer.exe" ]; }; then
  sleep 3; echo "Error! App '1829350' state is 0x202 after update job."; exit 8
fi
if [ -f /tmp/.fail-fresh ] && [ ! -f "${acf}" ] && [ -f "${dir}/VRisingServer.exe" ]; then
  echo "Error! App '1829350' state is 0x202 after update job."; exit 8
fi
public="$(cat /tmp/standin-build 2>/dev/null || echo 100)"
installed="$(awk -F'"' '$2 == "buildid" { print $4 }' "${acf}" 2>/dev/null)"
if [ -n "${installed}" ] && [ "${installed}" != "${public}" ] && [ ! -f "${steam}/depotcache/1829351_${installed}.manifest" ]; then
  mkdir -p "${steam}/logs"
  echo "[now] CDepotDownloadMgr::BYldRequestDepotManifest(App: 1829350, Depot: 1829351, Manifest: ${installed}, branch: ): Failed to get manifest request code, 'Access Denied'" >>"${steam}/logs/content_log.txt"
  echo "Error! App '1829350' state is 0x6 after update job."
  exit 8
fi
mkdir -p "${dir}/steamapps" "${steam}/depotcache"
: >"${dir}/VRisingServer.exe"
printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n}\n' "${public}" >"${acf}"
: >"${steam}/depotcache/1829351_${public}.manifest"
if [ "${installed}" = "${public}" ]; then echo "Success! App '1829350' already up to date."; else echo "Success! App '1829350' fully installed."; fi
STUB
cat >"${bin}/wine64" <<'STUB'
#!/usr/bin/env python3
# Its arguments name the server's exe, so the supervisor finds it the way it finds the real one. It
# ends AT ONCE on SIGINT and SIGTERM (the real server saves first). Python, not bash: a background
# job of a non-interactive bash starts with SIGINT ignored, and a bash script cannot trap that.
import os, signal, sys, time
a = sys.argv[1:]
log = a[a.index("-logFile") + 1]
open(log, "a").write("stand-in server up\n")
signal.signal(signal.SIGINT, lambda *_: os._exit(0))
signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
while True:
    time.sleep(0.2)
STUB
printf '#!/bin/bash\nexit 0\n' >"${bin}/winecfg"
printf '#!/bin/bash\nwhile :; do sleep 5; done\n' >"${bin}/Xvfb"
chmod +x "${bin}"/*
export PATH="${bin}:${PATH}"
export FLUX_RESTART_BACKOFF=1

srv=/mnt/vrising/server
data=/mnt/vrising/persistentdata
mkdir -p "${srv}" "${data}"
acf="${srv}/steamapps/appmanifest_1829350.acf"
build() { awk -F'"' '$2 == "buildid" { print $4 }' "${acf}"; }
# One container start: until the server is started, then a stop. $1 = the log. Sets entry_rc.
start_once() {
  : >/tmp/steamcmd-calls
  /opt/flux/flux-entrypoint.sh >"$1" 2>&1 &
  local pid=$!
  wait_for 'grep -q "starting the server (generation" '"$1" 60
  kill -TERM "${pid}"
  wait_for '! kill -0 '"${pid}"' 2>/dev/null' 20
  wait "${pid}"
  entry_rc=$?
}

echo 100 >/tmp/standin-build
start_once /tmp/entry1.log
check "a first start installs the server" "100" "$(build)"
check "and starts it" "1" "$(grep -c 'starting the server (generation 1)' /tmp/entry1.log)"
check "a stop ends the container with 0" "0" "${entry_rc}"
check "SteamCMD's depot cache is on the install volume" "${srv}/flux-steam/depotcache" "$(readlink /root/Steam/depotcache)"
check "with the installed build's manifest" "0" "$(status test -f "${srv}/flux-steam/depotcache/1829351_100.manifest")"
check "which is the folder SteamCMD really writes to" "0" "$(status test -f /root/Steam/depotcache/1829351_100.manifest)"

# A new container (SteamCMD's own folder starts empty) and a new build on Steam.
rm -rf /root/Steam
echo 200 >/tmp/standin-build
start_once /tmp/entry2.log
check "a new container updates from the kept cache" "200" "$(build)"
check "in one SteamCMD call" "1" "$(wc -l </tmp/steamcmd-calls)"
check "the depot cache is linked again" "${srv}/flux-steam/depotcache" "$(readlink /root/Steam/depotcache)"

# An install whose cache is gone: Steam refuses its manifest, and the update goes on without it.
rm -f /root/Steam/depotcache/*
echo 300 >/tmp/standin-build
start_once /tmp/entry3.log
check "an install without its cached manifest still updates" "300" "$(build)"
check "on the second call" "2" "$(wc -l </tmp/steamcmd-calls)"
check "which does not validate" "0" "$(grep -c validate /tmp/steamcmd-calls)"
check "the log names the refused build" "1" "$(grep -c 'Steam refused the manifest of build 200' /tmp/entry3.log)"
check "and nothing is left aside" "1" "$(status test -e "${acf}.pre-fresh")"

# Steam refuses and the install over the top then fails: the install keeps its appmanifest.
rm -f /root/Steam/depotcache/*
echo 400 >/tmp/standin-build
touch /tmp/.fail-fresh
start_once /tmp/entry4.log
rm -f /tmp/.fail-fresh
check "a failed install over the top keeps the install's appmanifest" "300" "$(build)"
check "and the server starts on it" "1" "$(grep -c 'starting the build already installed' /tmp/entry4.log)"
check "the copy kept aside is still there until an update finishes" "0" "$(status test -e "${acf}.pre-fresh")"

# A container stopped in the middle of that install: the old build's record is put back.
rm -f /root/Steam/depotcache/*
touch /tmp/.slow-fresh
: >/tmp/steamcmd-calls
/opt/flux/flux-entrypoint.sh >/tmp/entry5.log 2>&1 &
pid=$!
wait_for 'grep -q "updating as a new install" /tmp/entry5.log' 30
kill -TERM "${pid}"
wait_for '! kill -0 '"${pid}"' 2>/dev/null' 30
wait "${pid}"
rc=$?
rm -f /tmp/.slow-fresh
check "a stop during the install over the top ends as a stop" "0" "${rc}"
check "without starting the server" "0" "$(grep -c 'starting the server' /tmp/entry5.log)"
check "and keeps the build's record" "300" "$(build)"
# The same, but the container was killed: only .pre-fresh is left, and the next start puts it back.
mv -f "${acf}" "${acf}.pre-fresh"
# Steam is now on build 400: only the restored record of build 300 makes the stand-in refuse its
# manifest (no record, and it would install 400 in one call).
echo 400 >/tmp/standin-build
start_once /tmp/entry6.log
check "after a kill the next start restores the record and updates from it" "400" "$(build)"
check "in two SteamCMD calls (the refused one, then the install over the top)" "2" "$(wc -l </tmp/steamcmd-calls)"
check "the log names the restored build as refused" "1" "$(grep -c 'Steam refused the manifest of build 300' /tmp/entry6.log)"

# A stop during the FIRST install (no files yet) is a stop too, not a failure to prepare the server.
rm -rf "${srv:?}"/*
touch /tmp/.slow
: >/tmp/steamcmd-calls
/opt/flux/flux-entrypoint.sh >/tmp/entry8.log 2>&1 &
pid=$!
wait_for 'test -s /tmp/steamcmd-calls' 20
kill -TERM "${pid}"
wait_for '! kill -0 '"${pid}"' 2>/dev/null' 30
wait "${pid}"
rc=$?
rm -f /tmp/.slow
check "a stop during the first install ends the container with 0, not 42" "0" "${rc}"
check "and says so" "1" "$(grep -c 'stopped on request before the server started' /tmp/entry8.log)"
# An installed server again, for a stop during an ordinary update.
echo 300 >/tmp/standin-build
start_once /tmp/entry8b.log
check "the server is installed again" "300" "$(build)"
# A stop during an ordinary update is a stop too (exit 0, no server started).
touch /tmp/.slow
: >/tmp/steamcmd-calls
/opt/flux/flux-entrypoint.sh >/tmp/entry7.log 2>&1 &
pid=$!
wait_for 'test -s /tmp/steamcmd-calls' 20
kill -TERM "${pid}"
wait_for '! kill -0 '"${pid}"' 2>/dev/null' 30
wait "${pid}"
rc=$?
rm -f /tmp/.slow
check "a stop during the Steam download ends the container with 0" "0" "${rc}"
check "and says so" "1" "$(grep -c 'stopped on request before the server started' /tmp/entry7.log)"
check "and starts nothing" "0" "$(grep -c 'starting the server' /tmp/entry7.log)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]
