# Changelog

All notable changes to this project are documented here.

## Unreleased

## 0.2.0 - 2026-12-07

- Watchdog for the Windows server (`windows\watchdog.py`, starts with the server): starts the server again when it froze, was closed or is not running, restarts closed helper windows (FastDL, add-ons), installs Valve game updates with a 2-minute warning to players, and restarts the server once a day at 5:00 when nobody is on (`-DailyRestart`), keeping the last console log as `console.log.1`. Its log is `server\watchdog.log`. Measured on the live server: back 3.4 s after sign-in, 5.6 s after a crash, 24 to 31 s after its window was closed, 127 s after it froze, helper windows back in 72 s, game update with 8 s downtime, daily restart 1.5 s.
- `server\stop-server.cmd` and Stop in the admin panel stop the server on purpose; the watchdog then leaves it stopped until it is started again.
- New setup option `-Autostart on`: the server starts when you sign in to Windows (a file in your Startup folder, no admin rights needed), so it comes back after a Windows update restart or a power cut.
- New setup option `-SteamList off` keeps the Windows server off Steam's public server list, which shows the PC's home IP address even behind a tunnel such as playit.gg. Default on: with it off, the server also stops answering server info queries, so websites, the admin panel and Steam favorites show it as offline (players can still join; tested live).
- Health check: whether the watchdog is running and whether the server starts with Windows.
- Helper windows now start from `server\start-helpers.cmd`.

## 0.1.0 - 2026-12-06

- One-command installer for a Counter-Strike: Source server on ARM64 Linux (box64 v0.4.4, built from source).
- Game files are downloaded with the native ARM64 DepotDownloader, so SteamCMD and 32-bit emulation are not needed for the 64-bit server.
- systemd service per server (`srcds@NAME`) with auto-restart and hardening. Several servers can run on one machine.
- Opens the game ports in iptables or ufw and keeps the rules after reboot (Oracle Cloud images block them by default).
- Optional Metamod:Source + SourceMod 1.12 install that keeps your configs on upgrade.
- Optional FastDL: nginx plus a script that compresses custom maps and content.
- Docker image for arm64.
- `srcds_query.py`: dependency-free server query (A2S) and RCON client, usable from the command line or as a library.
- Benchmark harness (`bench/`) for server FPS, CPU, RAM and boot time, with a markdown report.
- Step-by-step Oracle Cloud Always Free guide.
- Admin panel (web, private): server status, start/stop/restart, change map, message players, bots, kick and ban, live log, console commands, `server.cfg` editor with backups, and background jobs for game updates, SourceMod and FastDL.
- Health check in the admin panel: about 30 checks of the game server, reachability, machine, add-ons and security, each explained in plain language with a fix. Downloadable report with IP addresses and passwords hidden.
- `open-admin.cmd` for Windows: tests from your PC whether players can reach the server, opens an SSH tunnel and signs you in to the panel.
- `--no-admin` installer option.
- Windows setup (`windows\setup.ps1`): CS:S server on a Windows PC with SourceMod, a self-restarting start script, and a playit.gg guide for hosting without port forwarding.
- The Windows server uses port 27016 and turns SourceTV off, so it runs next to the CS:S game and Steam on the same PC.
- Admin panel works with the Windows server: double-click `server\admin-panel.cmd`. Start, stop and restart control the server window, and the log comes from the server's console log.
- Windows health checks: playit running, PC network address unchanged, PC sleep setting, and ports taken by another program (for example the CS:S game), each with a plain-language fix.
- Public address setting in the admin panel: the health check tests whether players can really reach your playit address.
- Starting the server from the panel when its port is taken now says which program is using it, instead of failing silently.
- Setup refuses to run while the server is running, with a clear message, instead of failing on locked files.
- Adding bots from the admin panel works without a human player online.
- `windows\import-maps.ps1`: add custom maps from downloaded `.zip`, `.rar` or `.7z` files. It copies only map and content files, never overwrites existing files, skips maps too big for players to download (over 64 MB), and adds the maps to the map cycle and the vote.
- Players download only the map they join: the new JB Downloads plugin sends each custom map's extra textures, models and sounds only on that map.
- Re-running setup keeps maps you imported in the map cycle.
- Fixed heavy lag on Windows 11: Windows power saving slowed the server down while its window was minimized or in the background (about 20 server frames and 18 updates per second to players instead of 66). The start script now turns that off for the server and gives it high priority, without admin rights. Measured on a live server: 20 to 61 frames and 17.6 to 50.7 updates per second.
- Fast map downloads (FastDL) on Windows: the start script opens a small download server that compresses custom maps to about half their size (626 MB to 294 MB for 18 test maps) and serves them over HTTP at the full speed of the connection, instead of the game's own download at about 30 to 80 KB/s (on the server PC: a 39 MB compressed map in 0.1 s). It serves only map and content files and logs every download. New setup option `-DownloadUrl` for the public playit address.
- Setup compiles the project's own SourceMod plugins and stops with a clear error if one does not compile.
- Add-ons: game modes install on top of srcds-arm with their own installer (for example Crisp Jailbreak). On Windows, `start-server.cmd` runs every `server\start-extras\*.cmd` before the game starts, so an add-on can open its own helper windows with the server. Settings an add-on keeps in `server\srcds-arm.json` survive re-runs.
- Setup keeps the start map when it is still on the server, else it starts on the first map of the map cycle, so an add-on's map cycle decides where a fresh server starts.
