# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A **Docker image repo**, not an application: the V Rising dedicated server for Flux,
`runonflux/vrising-server-flux`. Ubuntu 22.04, Wine 10.0 staging-tkg with fsync (Kron4ek build,
pinned), SteamCMD, and a supervisor in bash. Same family as `~/work/palworld-server-flux`, which does this for Palworld;
read it for the patterns this one follows.

The rule that shapes everything: **the container supervises its own server.** PID 1 is
`flux-entrypoint.sh`, never the game. The game runs as a child so a stop can be translated into
the one signal it saves on, and a finished generation is followed by the next one in place.

## Commands

```bash
./tests/test-flux.sh
docker build -t vrising-server-flux:local .
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x scripts/*.sh tests/*.sh tests/image/*.sh
./tests/test-image.sh                                  # the Steam update path in the built image, stand-in SteamCMD
```

## The files

- `scripts/flux-entrypoint.sh`: PID 1. Per generation: SteamCMD update, settings defaults, mods,
  Xvfb and the Wine prefix, then `wine64 VRisingServer.exe` in the background, the log tail, the
  interop sync loop and the scheduler. SIGTERM/SIGINT become SIGINT to the game.
- `scripts/flux-scheduler.sh`: the daily restart (`FLUX_RESTART_TIME`).
- `scripts/flux-lib.sh`: shared helpers. **Sourcing it must stay side-effect free**: the tests
  source it directly. Every decision takes its inputs as arguments.
- `scripts/flux-rcon.py`: a Source RCON client, `flux-rcon` on the PATH.
- `scripts/flux-bepinex-cfg.py`: makes BepInEx.cfg hold the three settings BepInEx needs here.

## Things that will bite you

- **Only SIGINT saves quickly.** SIGTERM is ignored by the game under Wine, and RCON `shutdown`
  takes whole minutes. Verified on a real server; see README "How a stop and a restart work".
- **Wine is pinned** (`WINE_VERSION` in the Dockerfile). An unpinned rebuild pulled Wine 11,
  which has no `wine64` launcher, and every start failed with exit 127. Move it deliberately,
  test on a real server, and keep the CI smoke test in step.
- **The Wine must have fsync** (since 2026-10-16). WineHQ's Wine routes every thread wait through
  wineserver; TKG builds from 10.16 on and WineHQ 11 are ntsync-only (needs `/dev/ntsync`, which
  Flux cannot pass). Wine's output goes to /dev/null, so the proof it is on is a
  `/dev/shm/wine-*-fsync` file in the running container. Verified with BepInEx 6 + VCF and with
  the PS5 build (ce-1).
- **The games hub depends on these paths and names.** It reads the build number from the newest
  `persistentdata/*.log`, detects the server with `pgrep -f VRisingServer.exe`, and its Mods tab
  writes to `/mnt/vrising/mods`. So our own log lives in `/var/log/flux/flux.log` (a container path, not a volume: the spec has no
  `ml:` mount and `persistentdata`/the install are synced; 5 MB then one `.1`), never next to the
  game's logs, and the game log keeps the `<date>-VRisingServer.log` name.
- **The hub's old BepInEx.cfg sed was broken** (doubled CR after `[IL2CPP]`, so
  `PreloadIL2CPPInteropAssemblies` was never written). `flux-bepinex-cfg.py` repairs that file;
  keep the CRLF handling when touching it.
- **RCON answers before the world has loaded.** Anything sent then may fail; never make a
  restart depend on an RCON reply.
- **No `validate` on the first SteamCMD attempt** (143 s vs 27 s per start); retries validate.
  Don't put it back unconditionally: every daily restart pays it.
- **Steam refuses an anonymous login the manifest of any build but the public one**, and SteamCMD needs the installed
  build's manifest to update from it. SteamCMD's home on this image is `~/Steam` (Ubuntu's `steamcmd` package as root,
  NOT `~/.local/share/Steam`; measured with a real `app_update 90`), so its `depotcache` is a link to
  `$FLUX_SERVER_DIR/flux-steam/depotcache` (`flux_link_depotcache`): it lives as long as the install it describes. An
  update that still ends `state is 0x6` is retried once as a new install over the files, without `validate` (the
  `appmanifest` kept as `.pre-fresh`, put back if the install does not finish or at the next start after a stop). The
  retry's wipe of `steamapps` spares `.pre-fresh`. The generic retry (wipe `steamapps`, then `validate`) is unchanged for
  other failures, and still loses the build's record; before the 0x6 path it also got past 0x6 only by re-hashing the install.
  `steamcmd | tee` runs in the FOREGROUND: a stop during a real download is handled only after it returns (Flux's 10 s
  SIGKILLs it first; the next start restores `.pre-fresh`). The stop tests pass only because the stand-in exits after 3 s.
- **`/entrypoint.sh` is a compatibility symlink.** Hub specs made for the previous image carry
  `commands` ending in `exec /entrypoint.sh`; removing it breaks those apps.
- **Flux stops a container with Docker's default 10 seconds** (FluxOS sets no StopTimeout).
  SIGINT saves within that: 3.7 to 6.3 s over four real stops (2026-09-26/27). The margin is
  not huge; anything added to the stop path has to fit in it.
- **A stop seconds after the world loads writes no save** (the log has "Finalizing" but not
  "Saving the world on exit!"). Stopped after the first autosave, it always saved. Don't read
  that first case as a broken stop when testing.
- **`flux_log_migrate` moves an old `persistentdata/flux/flux.log` off the synced volume at start; `flux_banner` prints the FluxCloud banner at container start and every generation (text tested).**
- **The scheduled CI run publishes only with something to apply** (`.github/ci/needs-rebuild.sh`): urgent security updates, or commits on main since the published `:latest` (label `org.opencontainers.image.revision`) that touch the image inputs; anything else waits for the first Monday of the month. Wine is a pinned tarball, not apt: a Wine security fix is a deliberate `WINE_VERSION` bump.
- **The image must keep `curl` and `unzip`.** The games hub's Mods tab installs BepInEx and every
  Thunderstore mod by running `curl ... && unzip ...` inside the container (appexec); without them
  every install fails with "BepInEx could not be installed on the server" (found 2026-11-19 on a
  customer ticket). Never add them to the `apt-get remove` list; the CI smoke test checks `command -v`.
