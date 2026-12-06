# Changelog

All notable changes to this project are documented here.

## Unreleased

- One-command installer for a Counter-Strike: Source server on ARM64 Linux (box64 v0.4.4, built from source).
- Game files are downloaded with the native ARM64 DepotDownloader, so SteamCMD and 32-bit emulation are not needed for the 64-bit server.
- systemd service per server (`srcds@NAME`) with auto-restart and hardening. Several servers can run on one machine.
- Opens the game ports in iptables or ufw and keeps the rules after reboot (Oracle Cloud images block them by default).
- Optional Metamod:Source + SourceMod 1.12 install that keeps your configs on upgrade.
- Optional FastDL: nginx plus a script that compresses custom maps and content.
- Docker image for arm64.
- `srcds_query.py`: dependency-free server query (A2S) and RCON client, usable from the command line or as a library.
- Benchmark harness (`bench/`) for server FPS, CPU, RAM and boot time, with a markdown report.
- Jailbreak example: SM_Hosties v2, jailbreak server settings and a map rotation.
- Step-by-step Oracle Cloud Always Free guide.
- Admin panel (web, private): server status, start/stop/restart, change map, message players, bots, kick and ban, live log, console commands, `server.cfg` editor with backups, and background jobs for game updates, SourceMod and FastDL.
- Health check in the admin panel: about 30 checks of the game server, reachability, machine, add-ons and security, each explained in plain language with a fix. Downloadable report with IP addresses and passwords hidden.
- `open-admin.cmd` for Windows: tests from your PC whether players can reach the server, opens an SSH tunnel and signs you in to the panel.
- `--no-admin` installer option.
- Windows setup (`windows\setup.ps1`): CS:S server on a Windows PC with SourceMod and the jailbreak setup, a self-restarting start script, and a playit.gg guide for hosting without port forwarding.
- The Windows server uses port 27016 and turns SourceTV off, so it runs next to the CS:S game and Steam on the same PC.
- Admin panel works with the Windows server: double-click `server\admin-panel.cmd`. Start, stop and restart control the server window, and the log comes from the server's console log.
- Windows health checks: playit running, PC network address unchanged, PC sleep setting, and ports taken by another program (for example the CS:S game), each with a plain-language fix.
- Public address setting in the admin panel: the health check tests whether players can really reach your playit address.
- Starting the server from the panel when its port is taken now says which program is using it, instead of failing silently.
- Setup refuses to run while the server is running, with a clear message, instead of failing on locked files.
- Adding bots from the admin panel works without a human player online.
- Map vote for the jailbreak setup: near the end of each map, players pick the next one from up to 10 choices (nominations, random maps, "Extend this map") with a live vote count on the right of the screen. `!nominate`, `!revote`, and admin commands to start or cancel it.
- Warden for the jailbreak setup: `!w` to become warden, with an entrance (gold screen flash, thunder, "NEW WARDEN" title), a gold glow above their head, a gold floor light and a gold tint so everyone knows who is in charge. Admins can set or remove the warden (`sm_sw`, `sm_rw`).
- Warden laser that everyone sees: a white-hot beam inside a colored glow that glides smoothly (hold E; updated every server tick), three styles (Energy, Lightning, Plasma), a glowing impact with sparks that lights up the surface it hits, and an energy hum, bright painted lines that fade out smoothly 4 seconds after they are drawn (circles too) or stay with "Keep drawings", undo and clear that take effect within a second, a short menu, colored circles to send prisoners to, 10 colors including a smooth rainbow, and a deputy pointer. Drawings do not flicker: in a load test with 150 kept pieces, 10 circles and the pointer, 0 pieces went dark, with no measurable change in server CPU or frame rate.
- `windows\import-maps.ps1`: add custom maps from downloaded `.zip`, `.rar` or `.7z` files. It copies only map and content files, never overwrites existing files, skips maps too big for players to download (over 64 MB), and adds the maps to the map cycle and the vote.
- Players download only the map they join: the new JB Downloads plugin sends each custom map's extra textures, models and sounds only on that map. Jailbreak settings turn map downloads on (up to 64 MB).
- Re-running setup keeps maps you imported in the map cycle.
- Fixed heavy lag on Windows 11: Windows power saving slowed the server down while its window was minimized or in the background (about 20 server frames and 18 updates per second to players instead of 66). The start script now turns that off for the server and gives it high priority, without admin rights. Measured on a live server: 20 to 61 frames and 17.6 to 50.7 updates per second.
- Fast map downloads (FastDL) on Windows: the start script opens a small download server that compresses custom maps to about half their size (626 MB to 294 MB for the 18 jailbreak maps) and serves them over HTTP at the full speed of the connection, instead of the game's own download at about 30 to 80 KB/s (on the server PC: a 39 MB compressed map in 0.1 s). It serves only map and content files and logs every download. New setup option `-DownloadUrl` for the public playit address.
- The jailbreak map cycle now lists 18 jailbreak maps, each one loaded on a real server (all 18 loaded, 2 seconds per map change).
- Removed `sv_deadtalk` from the jailbreak settings: it does not exist in CS:S and only caused an "Unknown command" line in the log.
- Setup compiles the project's own SourceMod plugins and stops with a clear error if one does not compile.
