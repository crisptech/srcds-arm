# Changelog

All notable changes to this project are documented here.

## Unreleased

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
- Rock the vote for the jailbreak setup: `!rtv` (or `rtv` in chat) asks for a new map. Once more than half of the players asked, the map vote opens right away (without "Extend") and the winning map loads at the end of the round, so nobody loses a round halfway. A box on the right shows how many asked. It opens 2 minutes into a map, passes once per map, and goes straight to the next map if the end-of-map vote already picked one. Tested live with bots: refused during the first 2 minutes, a repeat `!rtv` did not count twice, 2 of 5 did not pass, and when 2 players who had not asked left it passed (2 of 3), the vote had no "Extend", and the map changed 4 seconds after the round ended (or after the time cap when the round did not end).
- Warden for the jailbreak setup: `!w` to become warden, with an entrance (gold screen flash, thunder, "NEW WARDEN" title), a gold glow above their head, a gold floor light and a gold tint so everyone knows who is in charge. Admins can set or remove the warden (`sm_sw`, `sm_rw`).
- Warden laser that everyone sees: a white-hot beam inside a colored glow that glides smoothly (hold E; updated every server tick), three styles (Energy, Lightning, Plasma), a glowing impact with sparks that lights up the surface it hits, and an energy hum, bright painted lines that fade out smoothly 4 seconds after they are drawn (circles too) or stay with "Keep drawings", undo and clear that take effect within a second, a short menu, colored circles to send prisoners to, 10 colors including a smooth rainbow, and a deputy pointer. Drawings do not flicker: in a load test with 150 kept pieces, 10 circles and the pointer, 0 pieces went dark, with no measurable change in server CPU or frame rate.
- `windows\import-maps.ps1`: add custom maps from downloaded `.zip`, `.rar` or `.7z` files. It copies only map and content files, never overwrites existing files, skips maps too big for players to download (over 64 MB), and adds the maps to the map cycle and the vote.
- Players download only the map they join: the new JB Downloads plugin sends each custom map's extra textures, models and sounds only on that map. Jailbreak settings turn map downloads on (up to 64 MB).
- Re-running setup keeps maps you imported in the map cycle.
- Reports for the jailbreak setup: `!report` points players to Discord first, then takes three key presses (who, why, done). Players who just hurt or killed you are listed first, and players who left in the last 10 minutes can still be reported. Each report gets evidence automatically: map, round, both players' teams, alive and rebel status, and the last 30 seconds of damage and kills between them, with rebel status at the moment of each hit. One report per player every 2 minutes, no repeat reports of the same player in a round.
- Admins get a chat alert and a beep, and `!reports` to Slay, CT ban, Kick, Ban (also players who already left) or Dismiss. The reporter is told what was done.
- Reports and admin actions are posted to a Discord channel through a webhook, by a small relay the start script opens. The webhook link stays in a file on your PC, is never shown or logged, and player text cannot ping anyone. Nothing is lost while Discord is down and nothing is posted twice.
- Last guard rule for the jailbreak setup: when only one guard is left alive, every prisoner becomes a rebel and the last guard gets a small boost (25 extra health up to 125, 8% more speed), with a red flash, an alarm and a "LAST GUARD" title. Once per round, only in rounds that had at least 2 guards and with at least 2 prisoners alive. Tested with bots: it started on exactly the death that left one guard, marked 4 of 4 prisoners as rebels, and the boost was gone the next round.
- Adrenaline rush for the last guard: 12 seconds at 20% more speed that eases back to the 8% boost, a heartbeat only they hear (100 beats a minute slowing to 60), a red screen pulse on every beat, a "ADRENALINE" title, and heavy breathing when it wears off. Stock game sounds, nothing to download. Measured live: speed 1.20 for the first 9 seconds, 1.15 and 1.11 while easing, 1.08 from 12 seconds; 15 heartbeats in 12 seconds; the rush stops at once if the guard dies, and speed is back to normal the next round.
- Stats for the jailbreak setup: hours played, rounds, rounds as warden, rebels killed as a guard, guards killed as a prisoner, last requests won, and guard and prisoner wins per map. Only counted with at least 2 players on the teams, never for bots. `!stats` shows your own, `!hidestats` takes you off the public leaderboard. Tested with bots: a rebel kill counted, a kill of a prisoner who was not rebelling did not, and a round with too few players was not counted.
- `tools/stats_export.py` writes a `stats.json` for a server website (live status, five top-10 leaderboards, wins per map, totals) from the stats database, read-only. It can also publish the file to a GitHub Pages repository through the GitHub API (when the stats changed, at most every 10 minutes, and at least every 15 minutes), with the token kept in a file and never shown. 23 new tests.
- The Windows start script opens a "CS:S website stats" window that keeps `server\stats\stats.json` up to date. New setup option `-StatsRepo` publishes it to GitHub.
- CT bans: `sm_ctban`, `sm_unctban`, `sm_ctbans` and `!ctbanned`. Banned players are moved to the prisoners, also when they rejoin, and bans survive restarts.
- Fixed heavy lag on Windows 11: Windows power saving slowed the server down while its window was minimized or in the background (about 20 server frames and 18 updates per second to players instead of 66). The start script now turns that off for the server and gives it high priority, without admin rights. Measured on a live server: 20 to 61 frames and 17.6 to 50.7 updates per second.
- Fast map downloads (FastDL) on Windows: the start script opens a small download server that compresses custom maps to about half their size (626 MB to 294 MB for the 18 jailbreak maps) and serves them over HTTP at the full speed of the connection, instead of the game's own download at about 30 to 80 KB/s (on the server PC: a 39 MB compressed map in 0.1 s). It serves only map and content files and logs every download. New setup option `-DownloadUrl` for the public playit address.
- The jailbreak map cycle now lists 18 jailbreak maps, each one loaded on a real server (all 18 loaded, 2 seconds per map change).
- Removed `sv_deadtalk` from the jailbreak settings: it does not exist in CS:S and only caused an "Unknown command" line in the log.
- Setup compiles the project's own SourceMod plugins and stops with a clear error if one does not compile.
