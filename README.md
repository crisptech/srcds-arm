# srcds-arm

Run a **Counter-Strike: Source** dedicated server on **Linux** with one command: on ARM64,
including the free Oracle Cloud Ampere A1 VM, or on a normal x86_64 server such as a cheap VPS.

Valve only ships the CS:S server for x86 PCs. On x86_64 srcds-arm runs it as is; on ARM it runs it through
[box64](https://github.com/ptitSeb/box64), an x86-64 emulator, and handles all the setup that
usually takes an afternoon of forum posts.

> **Status: early (0.4.0).** The Windows setup runs a live public server (with a jailbreak add-on),
> and the Linux installer has been run end to end on an x86_64 VPS. The ARM64 path is written and
> unit-tested, but has not been run on a real Ampere VM yet. Performance claims wait for benchmark numbers in [docs/perf/](docs/perf/README.md).

## Features

- **One command:** downloads the game, creates a service, opens the firewall (and on ARM builds box64).
- **No 32-bit layer:** runs the 64-bit CS:S server (Valve added it in 2025) and downloads it with the
  native ARM64 [DepotDownloader](https://github.com/SteamRE/DepotDownloader). No SteamCMD, box86 or
  armhf libraries needed.
- **Tuned box64 profile** for srcds, switchable with `--box64 tuned|default` so the gain can be measured.
- **Runs as a service:** `srcds@NAME` starts on boot, restarts on crash, and runs as an unprivileged user. Several servers can share one machine.
- **Watchdog:** `srcds-watchdog@NAME` restarts a frozen server, installs Valve game updates after
  warning players, and restarts the server once a day when nobody is on.
- **Daily backups:** `srcds-backup@NAME.timer` saves the SourceMod databases (player data such as
  wallets and stats), plugin data and configs every night and keeps the last 7.
- **No surprise restarts:** Ubuntu's automatic upgrades no longer restart the game server mid-game;
  the watchdog's quiet daily restart picks up new libraries instead.
- **Firewall handled:** opens the ports in iptables/ufw and saves them (Oracle images block game ports by default).
- **SourceMod** (optional): Metamod:Source + SourceMod 1.12; upgrades keep your configs.
- **Real tick rates** (optional): CS:S ignores `-tickrate` and always runs at 66.7 ticks per second.
  `--tickrate 100` builds and installs a small Metamod:Source plugin (`tickrate/`) that makes the
  engine use the rate you ask for. Measured on a 2-core x86_64 VPS: 66.7 -> 100 ticks per second.
- **FastDL** (optional): nginx serving compressed maps so players download custom maps quickly.
- **Docker image** for arm64.
- **Query and RCON tool:** `tools/srcds_query.py`, no dependencies, works from Windows too.
- **Benchmark harness:** server FPS, CPU, RAM and boot time, as a markdown table.
- **Admin panel** in your browser: start/stop, maps, players, kick/ban, console, settings, and a
  full health check written for people who are not server admins.
- **Add-ons:** a game mode such as a jailbreak server installs on top of srcds-arm with its own
  installer and can start its helper programs with the server, so the toolkit itself stays generic.

## Requirements

- Debian or Ubuntu Linux on ARM64 (aarch64) or x86_64 (tested: Ubuntu 24.04 on a 2-core x86_64 VPS;
  ARM target: Ubuntu 24.04 on Oracle Ampere A1)
- 2 CPU cores and 4 GB RAM or more recommended; about 5 GB of disk
- Root access (sudo)

New to cloud servers? Follow the [Oracle Cloud step-by-step guide](docs/oracle-setup.md).

No cloud account or card? Run the server on your Windows PC instead and make it public with
playit.gg, no port forwarding needed: [windows/README.md](windows/README.md). It includes a map
importer for downloaded `.zip`/`.rar`/`.7z` maps, fast map downloads for players (FastDL), a fix
for the lag Windows 11 causes by slowing down background programs, and a watchdog that keeps the
server running for days on its own (frozen server, closed windows, Valve updates, daily restart).

## Install

```bash
git clone https://github.com/crisptech/srcds-arm.git
cd srcds-arm
sudo ./install.sh --name css --slots 24 --sourcemod
```

| Option | Meaning | Default |
|---|---|---|
| `--name NAME` | instance name (paths, service name) | `css` |
| `--port PORT` | game port, UDP + TCP | `27015` |
| `--slots N` | max players (1-64) | `24` |
| `--map MAP` | start map | `de_dust2` |
| `--arch x64\|x86` | 64-bit server, or the 32-bit one (on ARM through box64's box32 mode). SourceMod add-ons are most often built for 32-bit, so pick `x86` on x86_64 if you use them | `x64` |
| `--box64 tuned\|default` | ARM only: srcds-arm's box64 profile or box64 defaults | `tuned` |
| `--sourcemod` | install Metamod:Source + SourceMod | off |
| `--sourcetv` | open the SourceTV port (game port + 5) | off |
| `--fastdl` / `--fastdl-port` | serve custom content over HTTP | off / `27080` |
| `--public-ip IP` | IP used in `sv_downloadurl` (auto-detected with `--fastdl`) | |
| `--daily-restart HH:MM\|off` | watchdog restarts the server once a day at this time (server time zone) when nobody is on | `05:00` |
| `--tickrate N` | ticks per second, 10-128. Anything but 66 needs `--sourcemod` and `--arch x86` on x86_64 (see [Tick rate](#tick-rate)) | `66` |
| `--no-firewall` | leave iptables/ufw alone | |
| `--no-start` | install without starting | |
| `--no-admin` | do not install the admin panel | |
| `--skip-download` | re-configure without touching game files | |

Re-running the installer is safe: it skips finished steps and keeps your `server.cfg`.

## Day-to-day

```bash
systemctl status srcds@css                 # is it running?
journalctl -u srcds@css -f                 # live server console output
sudo systemctl restart srcds@css           # restart
sudo /opt/srcds-arm/scripts/update.sh css  # update game files (after a Valve update)
sudo /opt/srcds-arm/scripts/fastdl-sync.sh css  # after adding maps, with --fastdl
sudo /opt/srcds-arm/scripts/backup.sh css  # back up player data now (also runs daily)
sudo /opt/srcds-arm/scripts/tickrate.sh css 100  # change the tick rate (restart to apply)
sudo cat /etc/srcds-arm/css.rcon           # RCON password
```

To restore a backup, stop the server, unpack the archive and copy `sqlite/*.sq3` into
`cstrike/addons/sourcemod/data/sqlite/` and the other folders over `cstrike/`, then
`sudo chown -R srcds:srcds /srv/srcds/css` and start it again. Copy archives off the server now
and then (`scp`), so a lost server does not take its backups with it.

Query and RCON from anywhere with Python 3:

```bash
python3 tools/srcds_query.py info 203.0.113.10:27015
python3 tools/srcds_query.py players 203.0.113.10:27015
python3 tools/srcds_query.py rcon 127.0.0.1:27015 "status" --password-file /etc/srcds-arm/css.rcon
python3 tools/srcds_query.py stats 127.0.0.1:27015 --password-file /etc/srcds-arm/css.rcon
```

Server settings go in `/srv/srcds/css/cstrike/cfg/server.cfg`. Extra launch options go in
`EXTRA_ARGS` in `/etc/srcds-arm/css.env`.

### Tick rate

Counter-Strike: Source has always run at 66.7 ticks per second, whatever `-tickrate` says: the game
code decides the rate, not the command line. Many servers that advertise 100 tick still run at 66.
`scripts/tickrate.sh NAME RATE` (or `--tickrate` at install) makes a real change:

1. builds `tickrate/tickrate_mm.cpp`, a small Metamod:Source plugin, against the Metamod:Source
   build the server runs and Valve's CS:S headers (the first time it installs `g++-multilib` and
   fetches about 40 MB of sources into `/opt/srcds-arm/tickrate/deps`);
2. installs it to `cstrike/addons/tickrate/` with `addons/metamod/tickrate.vdf`;
3. sets `TICKRATE` in `/etc/srcds-arm/NAME.env` (the launcher passes `-tickrate`) and
   `sv_maxupdaterate` / `sv_maxcmdrate` in `server.cfg`, so players can send and receive at that rate.

Restart the server, then check the console for `SV_ActivateServer: setting tickrate to 100.0`, or
`stats` over RCON for an FPS near 100. `scripts/tickrate.sh NAME 66` removes the plugin again.
It works with the 32-bit server (`--arch x86`) on x86_64; the 64-bit and ARM builds are not done yet.

Measured on a 2-core x86_64 VPS (AMD EPYC), 32 SourceMod plugins, same map:

| | 66 tick (before) | 100 tick (after) |
|---|---|---|
| server FPS, idle | 66.7 | 100.0 to 102.5 |
| CPU, idle (one core) | 3.6% | 4.6% |
| CPU, 16 bots (one core) | 39.6% | 38.1% |
| memory | 249 MB | 247 MB |

## Admin panel

A web panel for running the server without the command line, installed by default
(`--no-admin` to skip). It shows:

- **Overview:** online or not, players, map, server speed. Start, stop or restart, change the map,
  message everyone, add bots, update game files, install SourceMod.
- **Players:** kick or ban (1 hour, 1 day, 1 week or forever).
- **Health check:** about 30 checks covering the game, reachability from the internet, the
  machine, add-ons and security. Problems come first. Each check says in plain words what it is,
  what was found and how to fix it. **Download report** saves it as a file with IP addresses and passwords hidden, so you
  can share it when asking for help.
- **Console:** the live server log and a box for console commands.
- **Settings:** edit `server.cfg` in the browser. The old version is kept as a backup.

**Private by design.** The panel only listens on `127.0.0.1` on the server. Nothing extra is open
to the internet. You reach it through an encrypted SSH tunnel, and every request also needs a
secret token.

**Server on your own Windows PC:** double-click `server\admin-panel.cmd` (made by
`windows\setup.ps1`). See [windows/README.md](windows/README.md).

**Server in the cloud, opened from Windows:** double-click `admin/open-admin.cmd` from this repo. The first time it
asks for the server IP, SSH user and key file, then saves them. Each time it:

1. tests from your PC whether players can reach the game port (shown in the Health check),
2. opens the SSH tunnel,
3. opens the panel in your browser, already signed in.

Keep its window open while you use the panel. Run `open-admin.cmd -Reset` to change the saved details.

From macOS or Linux: `ssh -L 27099:127.0.0.1:27099 ubuntu@SERVER_IP`, then on the server
`sudo cat /etc/srcds-arm/admin.token`, and open `http://127.0.0.1:27099/#token=THE_TOKEN`.

Try it without a server: `python admin/panel.py --demo`, then open
`http://127.0.0.1:27099/#token=demo` (example data, any OS).

## Docker

```bash
docker build -f docker/Dockerfile -t srcds-arm .
docker run -d --name css --restart unless-stopped \
  -p 27015:27015/udp -p 27015:27015/tcp -v srcds-data:/data \
  -e SLOTS=24 -e MAP=de_dust2 srcds-arm
```

Environment variables: `NAME`, `PORT`, `SLOTS`, `MAP`, `ARCH`, `BOX64_PROFILE`, `EXTRA_ARGS`,
`RCON_PASSWORD`, and `UPDATE=1` to re-validate game files on start. The firewall is up to the host.

## Add-ons

srcds-arm sets up the server itself: game files, SourceMod, fast map downloads, the admin panel and
the start script. Game modes and server-specific plugins live in their own repository and install
on top, for example Crisp Jailbreak (a jailbreak setup with its own plugins, Discord reports and
website stats). Re-running srcds-arm's setup never undoes an add-on:

- Plugins, configs and the map cycle an add-on installs stay in place; setup only refreshes
  SourceMod's own files and never overwrites configs.
- On Windows, `start-server.cmd` runs every `server\start-extras\*.cmd` before it starts the game,
  so an add-on can open its own helper windows (for example a Discord relay) with the server.
- Setup keeps the start map when it is still on the server, else it takes the first map of the
  map cycle, so an add-on's map cycle decides where a fresh server starts.
- Settings an add-on stores in `server\srcds-arm.json` are kept on re-runs.

## Benchmarks

```bash
sudo bench/run.sh --name css --label ours-tuned --bots 0,16,31 --duration 600
python3 bench/report.py bench/results/*.csv
```

Takes about 35 minutes with these settings. Results and method: [docs/perf](docs/perf/README.md).

## Where things live

| Path | What |
|---|---|
| `/srv/srcds/NAME/` | game files |
| `/etc/srcds-arm/NAME.env` | instance settings |
| `/etc/srcds-arm/NAME.rcon` | RCON password (root/srcds only) |
| `/etc/srcds-arm/srcds.box64rc` | box64 profile |
| `/etc/srcds-arm/admin.token` | admin panel sign-in token (root only) |
| `/opt/srcds-arm/` | toolkit, DepotDownloader, box64 source (ARM) |
| `/srv/srcds/steamcmd/` | SteamCMD, only for its current `steamclient.so` (x86_64) |
| `/var/log/srcds-arm/watchdog-NAME.log` | what the watchdog did and why |
| `/var/backups/srcds-arm/NAME/` | daily backups, newest 7 (root only) |
| `/srv/srcds/NAME/cstrike/addons/tickrate/` | tick rate plugin (only with `--tickrate`) |

## Development

```bash
python -m unittest discover -s tests -v     # unit tests (any OS)
shellcheck install.sh scripts/*.sh scripts/srcds-start bench/*.sh docker/*.sh
```

## License

MIT, see [LICENSE](LICENSE). Counter-Strike: Source and its server files belong to Valve and are
downloaded from Steam, not shipped with this project.
