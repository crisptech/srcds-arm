# CS:S jailbreak server on your Windows PC (with playit.gg)

No cloud account, no card and no port forwarding. The server runs on your PC, and
[playit.gg](https://playit.gg) gives it a public address that players can join.

The catch: the server is only online while your PC is on and both windows (server and playit)
are running.

## 1. Install the server

From the repo folder in PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -Jailbreak
```

It downloads SteamCMD and the CS:S server from Valve (about 2 GB the first time), Metamod:Source,
SourceMod and SM_Hosties, then writes the jailbreak settings. Everything goes into the `server\`
folder of this repo. Re-running it updates the game and keeps your settings.

| Option | Meaning | Default |
|---|---|---|
| `-Jailbreak` | add SM_Hosties, `jailbreak.cfg`, the jailbreak map cycle and the map vote | off |
| `-Slots N` | max players | `32` |
| `-Port N` | game port | `27016` |
| `-Map NAME` | start map | first jailbreak map found, else `de_dust2` |
| `-Arch auto\|x64\|x86` | 64-bit or 32-bit server | `auto` (64-bit when SourceMod supports it) |
| `-NoSourceMod` | plain server without plugins | |
| `-SkipGameUpdate` | do not run SteamCMD (re-configure only) | |
| `-DownloadUrl URL` | where players download custom maps (FastDL, see below); `off` turns it off. Kept on re-runs | `http://<your LAN address>:27080/` |
| `-StatsRepo owner/name` | GitHub repository (GitHub Pages) that gets the website's `stats.json`, see [Website stats](#website-stats); `off` stops it. Kept on re-runs | `off` |

## 2. Add jailbreak maps

Download jailbreak maps (for example from GameBanana) into a folder, stop the server, and run:

```powershell
powershell -ExecutionPolicy Bypass -File windows\import-maps.ps1 -From C:\path\to\that\folder
```

It unpacks each `.zip`, `.rar` or `.7z`, copies only map and content files (never programs or
scripts, and never over a file that is already there), skips maps over 64 MB (players cannot
download those in game), and adds the maps to the map cycle. Then start the server.

Players download a custom map the first time they join it, and only that map: the JB Downloads
plugin sends each map's extra textures, models and sounds only on that map.

### Fast map downloads (FastDL)

Downloading a map from the game server itself is slow: the game sends it in small packets at about
30 to 80 KB/s, so a 30 MB map takes 5 to 15 minutes. So `start-server.cmd` also opens a small
**CS:S FastDL** window (it needs [Python 3](https://www.python.org/downloads/)). It compresses the
maps to about half their size (the 18 jailbreak maps: 626 MB to 294 MB) and serves them over
HTTP, which the game downloads at the full speed of the connection. Keep that window open with
the server. It only serves map and content files, never your settings, and logs every download
to `server\fastdl\fastdl.log`. New maps are compressed within a minute.

Out of the box the download address is your PC's LAN address, which works for players on your
PC and home network. For everyone else, also make it public with playit.gg:

1. On the playit website, **Add tunnel**: type **TCP**, local address your LAN address, local
   port `27080`. playit shows an address like `something.ply.gg:23456`.
2. Run the setup again with that address, then restart the server:

   ```powershell
   powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -Jailbreak -SkipGameUpdate -DownloadUrl http://something.ply.gg:23456/
   ```

If a player cannot reach the download address, the game should fall back to the slow download
from the game server (not tested yet), so set up the TCP tunnel before you share the server.

Near the end of each map, players vote for the next one (up to 10 choices, live count on screen,
`!nominate` to put a map in the vote, `!rtv` to vote on a new map now). Details and settings:
[examples/jailbreak/README.md](../examples/jailbreak/README.md#map-vote).

## 3. Start the server

Double-click `server\start-server.cmd`. A console window opens; the server is ready when it
shows `VAC secure mode is activated`. If it crashes, it restarts by itself after 5 seconds.
Close the window to stop it.

With the jailbreak setup it also opens three small minimized windows: **CS:S FastDL** (fast map
downloads), **CS:S Discord reports** (posts `!report` reports to Discord) and **CS:S website
stats** (writes the stats for your website). Keep them open.

You can minimize the window. Windows 11 normally slows down programs in the background, which
made the server lag badly (about 20 updates a second instead of 66), so the start script turns
that off for the server and raises its priority. The console shows a `boost:` line when it did.

Windows Firewall may ask whether to allow `srcds`. With playit.gg you can click **Cancel**:
playit talks to the server from inside your PC, so no inbound rule is needed.

Check it from PowerShell (use your LAN address from the setup output):

```powershell
python tools\srcds_query.py info 192.168.1.10:27016
python tools\srcds_query.py rcon 127.0.0.1:27016 "sm plugins list" --password-file server\rcon-password.txt
```

**Playing on the same PC:** fine. The server uses port 27016 (plus 27026 as its client port) so it
does not clash with the CS:S game, which takes 27015, 27005 and 27020. SourceTV is turned off,
because its ports clash with the game and with Steam.
Join your own server with `connect 192.168.1.10:27016` (your LAN address), not with Create Server.

## Admin panel

Double-click `server\admin-panel.cmd`. It opens the panel in your browser, already signed in
(it needs [Python 3](https://www.python.org/downloads/)). Keep its window open while you use it;
closing it does not stop the game server.

- **Overview:** start, stop, restart, change map, message everyone, bots, update game files.
- **Players:** kick or ban.
- **Health check:** every part of the setup explained in plain words, including whether playit is
  running, whether your PC's network address changed, whether the PC goes to sleep, and whether
  players can reach your public playit address.
- **Console:** the server log and a box for console commands.
- **Settings:** your public playit address and `server.cfg`.

The panel only listens on this PC (`127.0.0.1`) and needs the secret link that `admin-panel.cmd`
opens, so other people cannot reach it.

## Website stats

The **CS:S website stats** window writes `server\stats\stats.json` every 5 minutes: whether the
server is online, the map and player count, the top 10 wardens, guards, prisoners, last request
winners and playtime, and wins per map ([what is counted](../examples/jailbreak/README.md#stats-and-the-website-leaderboard)).

To show them on a website hosted on GitHub Pages, it can put that file into a GitHub repository:

1. Create a small public repository just for the data (for example `jailbreak-data`) and turn on
   GitHub Pages for it (Settings, Pages, branch `main`). The file will be at
   `https://<owner>.github.io/<repository>/stats.json`.
2. Create a **fine-grained** token (GitHub, Settings, Developer settings, Personal access tokens,
   Fine-grained tokens): only that repository, permission **Contents: Read and write**, nothing
   else. Save it, alone, in `server\github-token.txt`. Treat it like a password; it is never shown
   or logged.
3. Run the setup again with the repository, then restart the server:

   ```powershell
   powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -Jailbreak -SkipGameUpdate -StatsRepo owner/jailbreak-data
   ```

It publishes when the stats changed (at most every 10 minutes) and at least every 15 minutes, as
one normal commit each time. If the token is wrong or lacks access, the window says so in plain
words and keeps trying. While your PC is off nothing is published, so the website shows the stats
as out of date.

## 4. Make it public with playit.gg

1. Create a free account at <https://playit.gg> and download the playit program for Windows.
2. Run playit and follow its link to connect it to your account.
3. On the playit website, open your agent and **Add tunnel**:
   - Tunnel type: **UDP**. CS:S game traffic is UDP; the free plan covers this.
   - Local address: your PC's LAN address (the setup prints it, e.g. `192.168.1.10`),
     local port: `27016`. Do **not** use `127.0.0.1`: srcds ignores server-browser queries from it.
   - If your router hands out a different LAN address later, update the tunnel. Giving the PC a
     fixed address in the router (DHCP reservation) avoids that.
4. playit shows the public address, like `something.ply.gg:12345`. Players join from the CS:S
   console with `connect something.ply.gg:12345`, or add it to their favorites.

Good to know:

- The server will probably **not show up in the public server browser**: Steam lists it under your
  home address, which players cannot reach. Share the playit address instead (Discord, forums,
  Steam groups) and ask players to add it to favorites.
- Traffic takes a detour through playit's nearest relay, which adds some ping.
- playit and the server both have to be running. Start playit first, then the server.

## Files

| Path | What |
|---|---|
| `server\start-server.cmd` | start the server |
| `server\css\cstrike\cfg\server.cfg` | your server settings (hostname etc.) |
| `server\css\cstrike\cfg\jailbreak.cfg` | jailbreak rules (rewritten by setup) |
| `server\css\cstrike\cfg\sourcemod\sm_hosties2.cfg` | last request settings (created on first start) |
| `server\rcon-password.txt` | RCON password, keep it private |
| `server\fastdl\` | compressed maps for FastDL and its download log (`fastdl.log`) |
| `server\discord-webhook.txt` | you create it: the Discord webhook link for reports, keep it private ([details](../examples/jailbreak/README.md#reports)) |
| `server\stats\stats.json` | stats for your website, rewritten every 5 minutes |
| `server\github-token.txt` | you create it (only with `-StatsRepo`): GitHub token for publishing the stats, keep it private |
