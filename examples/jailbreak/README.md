# Jailbreak example

Turns a srcds-arm CS:S server into a jailbreak server. Prisoners (T) follow orders from the
guards (CT). The last prisoner alive gets a "last request" duel.

## What gets installed

| Piece | What it does | How |
|---|---|---|
| [SM_Hosties v2.2.0](https://github.com/dataviruset/sm-hosties) | Last requests, rebel tracking, rules commands | automatic |
| `cfg/jailbreak.cfg` | Jailbreak-friendly server settings (no friendly fire, 9-minute rounds, no buying) | automatic |
| `cfg/mapcycle.txt` | Map rotation, built from the maps actually on the server | automatic |
| JB Downloads (`plugins/jb_downloads.sp`) | Players download a custom map's extra files only on that map | automatic (compiled during setup) |
| JB Warden (`plugins/jb_warden.sp`) | Warden (`!w`) with a laser pointer, painting and colored circles | automatic (compiled during setup) |
| JB Map Vote (`plugins/jb_mapvote.sp`) | End-of-map vote with up to 10 maps and a live vote count on screen, plus `!rtv` (rock the vote) | automatic (compiled during setup) |
| JB Reports (`plugins/jb_reports.sp`) | `!report` with automatic evidence, admin alerts and a `!reports` menu, posted to Discord | automatic (compiled during setup) |
| JB CT Ban (`plugins/jb_ctban.sp`) | Keeps players off the guards for a while or for good | automatic (compiled during setup) |
| JB Last Guard (`plugins/jb_lastguard.sp`) | Last guard alive: every prisoner rebels, the guard gets a small boost | automatic (compiled during setup) |
| JB Stats (`plugins/jb_stats.sp`) | Stats per player and per map for a website leaderboard, `!stats` | automatic (compiled during setup) |
| CT/T ratio plugin | Keeps about 1 guard per 3 prisoners | manual, see below |

## Steps

1. Install the server with SourceMod and FastDL:

   ```bash
   sudo ./install.sh --name jb --slots 32 --sourcemod --fastdl
   ```

2. Copy your jailbreak maps (`.bsp`) into `/srv/srcds/jb/cstrike/maps/` and add their names to
   `examples/jailbreak/mapcycle.txt`.
3. Run the jailbreak setup:

   ```bash
   sudo examples/jailbreak/install.sh jb
   ```

   It installs Hosties, applies `jailbreak.cfg`, keeps only the maps it finds, sets the first one
   as the start map, compresses maps for FastDL and restarts the server.

4. Check the plugins are running:

   ```bash
   python3 /opt/srcds-arm/tools/srcds_query.py rcon 127.0.0.1:27015 "sm plugins list" --password-file /etc/srcds-arm/jb.rcon
   ```

## Warden and laser

The first living guard to type `!w` becomes the warden. The warden stops being warden on death,
on leaving the guards, with `!uw`, or when an admin types `sm_rw`. Everything resets each round.

Taking warden is an event: everyone's screen flashes gold, a thunder boom plays, and "NEW WARDEN"
with their name appears in the middle of the screen. While they are warden, a gold glow floats
above their head (everyone else sees it), a gold light glows on the floor around them, and their
model has a light gold tint, so prisoners always know who is giving orders.

The warden's laser, seen by everyone:

- **Point:** hold **E** (or bind a key to `+jblaser`). A white-hot core beam inside a wider colored
  glow, running from a glow at the warden's hand to a bright impact glow with sparks. The spot it
  hits is lit up in the laser's color, and a low energy hum plays while it is on. It moves every
  server tick (about 66 times a second) and the game smooths it between updates, so it glides.
- **3 styles:** Energy (smooth flowing beam), Lightning (crackling) and Plasma (thick and soft).
- **Paint:** in paint mode the laser leaves a bright line (colored glow with a white core). Each
  piece fades out 4 seconds after it was drawn: the white core cools off first, then the glow
  dims smoothly over 0.6 seconds, so a line disappears in the order it was drawn. Turn on **Keep
  drawings** and lines stay until cleared; turn it off again and the drawing wipes away in the
  order it was drawn. Undo removes the last line and Clear removes everything, both within a
  second. Drawings clear at the end of the round.
- **Circles:** drop a colored circle at the crosshair ("everyone in the red circle"), one per
  color, small, medium or large, with a ping animation. Circles follow Keep drawings too: when
  it is off they fade out with the lines, growing slightly as they go.
- **10 colors** including a rainbow that cycles smoothly (painted rainbow lines keep their colors).
- **Deputy:** the warden can lend a white pointer to one other guard.
- `!laser` opens a short menu: Paint, Color, Style, Circle here, Keep drawings, Undo, Clear all,
  More. Color and style change each time you press their key. More has the circle size, whether
  E fires the laser (turn it off to keep E for doors and use `+jblaser`), and the deputy.

Lasers on other servers usually redraw the beam as one-off effects a few times a second, which
the game does not smooth, so they look jerky; and the game silently drops one-off effects past
roughly 32 per network update, so drawings flicker or lose pieces. Here the pointer is made of
real game objects (two beams between two glows, plus a light) updated every tick. Painted lines and
circles are sent with a 1-second life and re-sent 0.1 seconds before it runs out, spread over every
tick with a budget of 8 effects per tick, which is also why removing them takes at most a second.
Fading uses the beam's own fade-out, so each player's game fades it smoothly with one effect per
piece. Timing test, 150 pieces drawn 5 times faster than real painting plus 10 circles: every
fade started on time and 0 pieces blinked.
Straight stretches of a drawing are one piece, so a long line costs one effect, not dozens.
Load test with a pointer, 150 kept pieces and all 10 circles: 0 pieces went dark, at most 8 effects
per tick, and no measurable change in server CPU or frame rate. The pointer costs 6 game objects while held, the warden's
glow and floor light 2 more, and all of them are removed afterwards (measured: back to the same
count).

| Command / setting | What | Default |
|---|---|---|
| `!w`, `!uw` | become / stop being the warden | |
| `!laser` | laser menu (warden) | |
| `+jblaser` | hold to use the laser (for a key bind) | |
| `sm_rw` | admins: remove the warden | |
| `sm_sw <name>` | admins: make a living guard the warden | |
| `jb_warden_status` | server console: warden, laser and effect counters | |
| `jb_laser_budget` | most painted-line and circle effects per server tick | `8` |
| `jb_laser_max_segments` | most painted pieces at once (oldest go first) | `150` |
| `jb_laser_paint_fade` | seconds before painted lines and circles fade out (unless Keep drawings is on) | `4.0` |
| `jb_laser_paint_width` | width of painted lines | `6.0` |
| `jb_laser_width` | pointer beam width | `2.0` |
| `jb_laser_use_key` | holding E points the laser | `1` |
| `jb_laser_light` | the laser lights up what it hits | `1` |
| `jb_laser_sound` | hum while held, zap when it turns on, blip for circles | `1` |
| `jb_laser_sparks` | sparks where the laser lands | `1` |
| `jb_warden_flash` | flash, sound and title when someone takes warden | `1` |
| `jb_warden_marker` | gold glow above the warden's head | `1` |
| `jb_warden_aura` | gold light on the floor around the warden | `1` |
| `jb_warden_tint` | light gold tint on the warden's model | `1` |

Settings go in `cfg/sourcemod/jb_warden.cfg` (created on first start). The sprites and sounds all
ship with CS:S (the hum is the Half-Life 2 gravity gun), so players download nothing.

## Reports

`!report` (or `!calladmin`) first points players to Discord, where reports can include clips
and screenshots, with an option to put the invite link in their chat. Reporting in game takes
three key presses:

1. **Who:** players who just hurt or killed you are at the top ("killed you 12 s ago"), then
   everyone else, then players who left in the last 10 minutes.
2. **Why:** Freekill, Gunplant / baiting, Mic spam, Cheating, Racism / harassment, Warden broke
   rules, or Other (type the reason in chat; only admins see it).
3. Done. The player is told the report number and whether an admin is online.

Every report gets evidence attached automatically: map, round and time into the round, both
players' teams and whether they are alive or a rebel, and the last 30 seconds of damage and
kills between the two (plus the reported player's other kills), for example
`bob (CT) hit alice (T) 3 times for 160 damage, then killed them, with m4a1, 18 s ago. alice was not a rebel.`
The rebel status is the one at the moment of each hit, which is what decides a freekill.

Limits: one report per player every 2 minutes, and nobody can report the same player twice in
one round.

Admins hear a beep and see the report in chat. `!reports` lists open reports; each one shows
who, why and what happened, with **Slay**, **CT ban** (1 hour, 1 day, 1 week, permanent),
**Kick**, **Ban** (same lengths, works even after they left) and **Dismiss**. The player who
reported is told what was done.

**Discord:** reports and admin actions are posted to a Discord channel by
`tools/report_relay.py` (the start script opens it in a minimized "CS:S Discord reports"
window). In Discord, create a webhook for your reports channel (channel settings, Integrations,
Webhooks) and save its link, alone, in `server\discord-webhook.txt`. Treat that link like a
password: anyone who has it can post in your channel. The relay never shows or logs it, only
accepts real Discord webhook links, and does not ping anyone (`@everyone` in a player name or
report stays plain text). Reports wait in the file until they are posted, so nothing is lost
while Discord or your internet is down, and nothing is posted twice.

Reports are stored as one JSON line each in `addons/sourcemod/data/jb_reports/reports.jsonl`.

| Command / setting | What | Default |
|---|---|---|
| `!report`, `!calladmin` | report a player | |
| `!reports` | admins: open reports and actions | |
| `jb_report_discord` | your Discord invite link, shown by `!report` (empty = skip the Discord step) | empty |
| `jb_report_cooldown` | seconds between two reports by one player | `120` |
| `jb_report_evidence_seconds` | seconds of damage and kills attached | `30` |
| `jb_report_left_minutes` | how long players who left can still be reported | `10` |
| `jb_report_allow_bots` | let players report bots (testing) | `0` |
| `jb_report_status` | server console: counts and state | |

Settings go in `cfg/sourcemod/jb_reports.cfg` (created on first start).

## CT bans

A CT banned player cannot join the guards: they are put on the prisoners and told for how long
and why, also when they rejoin the server. Banning a guard moves them to the prisoners at once.
Bans survive restarts (`addons/sourcemod/data/jb_ctbans.txt`).

| Command | Who | What |
|---|---|---|
| `sm_ctban <name> <minutes> [reason]` | admins | CT ban a player; `0` minutes = permanent |
| `sm_unctban <name or SteamID64>` | admins | lift a CT ban |
| `sm_ctbans` | admins | list active CT bans |
| `!ctbanned` | everyone | shows whether you are CT banned and for how long |

## Last guard

When only one guard is left alive, orders are over and the round becomes a fight to the finish:

- every living prisoner becomes a rebel (in SM_Hosties too, so killing them is never a freekill),
- the last guard gets a small boost: 25 extra health (never above 125) and 8% more speed,
- an adrenaline rush on top: for 12 seconds the guard is 20% faster (easing back to 8% in the
  last 3 seconds), hears their own heartbeat (100 beats a minute, slowing to 60 as the rush wears
  off), sees the screen pulse red on every beat, and catches their breath when it is over. Only
  the guard hears and sees the heartbeat; the sounds are stock game sounds, so nothing is
  downloaded,
- everyone sees it: a short red flash, an alarm, a "LAST GUARD" title with their name, and a chat
  line. The guard sees "ADRENALINE" instead and is told exactly what they got.

It only happens once per round, only when the round had at least 2 guards (a round that starts
with one guard is not a "last guard" round), and only with at least 2 prisoners alive (with one
prisoner left, the last request takes over). Guards who leave the server or the team count like
guards who died. The boost ends with the round, and the rush stops at once if the guard dies.

| Setting | Meaning | Default |
|---|---|---|
| `jb_lastguard_enable` | turn the rule on or off | `1` |
| `jb_lastguard_min_cts` | guards the round must have had | `2` |
| `jb_lastguard_min_ts` | living prisoners needed | `2` |
| `jb_lastguard_health` | extra health | `25` |
| `jb_lastguard_max_health` | the extra health never goes above this | `125` |
| `jb_lastguard_speed` | speed multiplier after the rush (1.0 = normal) | `1.08` |
| `jb_lastguard_rush_time` | seconds of adrenaline rush (0 = no rush) | `12` |
| `jb_lastguard_rush_speed` | speed multiplier during the rush | `1.20` |
| `jb_lastguard_effects` | flash, alarm, title, heartbeat, red pulse and breathing | `1` |
| `jb_lastguard_status` | server console: state, counts, rebels, guard health and speed, rush and heartbeats | |

Settings go in `cfg/sourcemod/jb_lastguard.cfg` (created on first start).

## Stats and the website leaderboard

The server keeps stats for every player (by Steam ID) and every map:

| Stat | Counts |
|---|---|
| Hours played | time on the guards or the prisoners (not spectating) |
| Rounds | rounds played to the end |
| Rounds as warden | rounds in which the player was warden |
| Rebels killed | rebels killed as a guard (killing a prisoner who was not rebelling does not count) |
| Guards killed | guards killed as a prisoner |
| Last requests won | last requests where the player was left standing |
| Per map | rounds, guard wins, prisoner wins |

Rounds, kills, warden rounds and last requests only count while at least 2 players are on the
teams, so nobody can farm stats on an empty server. Bots never count.

Players type `!stats` to see their own numbers, and `!hidestats` to leave the public leaderboard
(their stats are still kept, and they can type it again to come back).

The stats live in `addons/sourcemod/data/sqlite/jb_stats.sq3`. `tools/stats_export.py` turns them
into a `stats.json` for a website: live server status, top 10 wardens, guards, prisoners, last
request winners and playtime, wins per map, and totals.

```bash
python3 tools/stats_export.py --db .../addons/sourcemod/data/sqlite/jb_stats.sq3 --out stats.json --server 127.0.0.1:27015
```

It writes a fresh file every 5 minutes (`--interval`), or once with `--once`. It only reads the
database and replaces `stats.json` in one step, so a website never sees half a file. With
`--github-repo owner/name --github-token-file FILE` it also puts the file into a GitHub repository
for GitHub Pages (one normal commit when the stats changed, at most every 10 minutes, and at least
every 15 minutes). On Windows the start script runs it for you: see
[Website stats](../../windows/README.md#website-stats).

| Command / setting | What | Default |
|---|---|---|
| `!stats` | your own stats | |
| `!hidestats` | leave or rejoin the website leaderboard | |
| `jb_stats_min_players` | players on the teams needed for rounds, kills, warden rounds and last requests to count | `2` |
| `jb_stats_bots` | count bots too (testing only, they would show up on the leaderboard) | `0` |
| `jb_stats_status` | server console: database state and counters not yet written | |
| `jb_stats_flush` | server console: write the counters now (normally at each round end) | |

Settings go in `cfg/sourcemod/jb_stats.cfg` (created on first start). For other plugins, JB Warden
now offers `JB_GetWarden()` and the `JB_OnWardenSet(client)` forward.

## Map vote

When 3 minutes of the map are left, everyone gets a menu with up to 10 choices on keys 1-0:
nominated maps first, the rest picked at random from the map cycle (recently played maps are left
out), and "Extend this map" as the last choice. A box on the right of the screen shows the live
count, sorted by votes. The vote closes after 25 seconds, or as soon as everyone has voted. Ties
are broken at random; if nobody votes, a random map wins.

**Rock the vote:** players who want a new map now type `!rtv` (or just `rtv`). The box on the right
shows how many have asked ("2 of 3 want a new map"). Once more than half of the players have
asked, the same vote opens right away, without "Extend", and the winning map loads at the end of
the round, so nobody loses a round halfway. `!rtv` opens 2 minutes after a map starts and can pass
once per map. Players who leave stop counting, so the rest can still reach a majority. If the
end-of-map vote already picked the next map, `!rtv` moves to that map without a second vote.

| Command | Who | What |
|---|---|---|
| `!rtv` or `rtv` | everyone | ask for a vote to change the map now |
| `!nominate` or `!nominate NAME` | everyone | put a map in the next vote (one per player) |
| `!revote` | everyone | change your vote while it is open |
| `sm_jbvote` | admins | start the vote now |
| `sm_jbvote_cancel` | admins | cancel a running vote |
| `jb_mapvote_status` | server console / RCON | current vote, choices and counts, rock the vote count |
| `jb_rtv_test USERID` | server console / RCON | testing: that player or bot types `!rtv` |

Settings go in `cfg/sourcemod/jb_mapvote.cfg` (created on first start):

| Setting | Meaning | Default |
|---|---|---|
| `jb_mapvote_maps` | maps in the vote, 1-10 (one slot goes to "Extend" when it is on) | `9` |
| `jb_mapvote_extend` | offer "Extend this map" once per map | `1` |
| `jb_mapvote_extend_minutes` | minutes added when Extend wins | `15` |
| `jb_mapvote_start` | start the vote when this many minutes are left | `3` |
| `jb_mapvote_duration` | seconds the vote stays open | `25` |
| `jb_mapvote_exclude` | leave the last N played maps out of the random picks | `3` |
| `jb_rtv_enable` | allow `!rtv` | `1` |
| `jb_rtv_ratio` | `!rtv` passes when more than this share of the players asked (0.5 = a majority) | `0.5` |
| `jb_rtv_delay` | seconds after a map starts before `!rtv` works | `120` |
| `jb_rtv_wait_max` | after `!rtv` picks a map, change at the end of the round, but no later than this many seconds | `300` |

The vote needs a time limit (`mp_timelimit`, 30 minutes in `jailbreak.cfg`).

## Extra plugins (manual)

AlliedModders hosts most jailbreak add-ons as forum attachments without stable download links,
so they are not downloaded automatically. Put the `.smx` files into
`/srv/srcds/jb/cstrike/addons/sourcemod/plugins/` and restart (`sudo systemctl restart srcds@jb`).
Most plugins compiled for SourceMod 1.7 or newer load on 1.12. After adding one, check
`sm plugins list` for errors, especially on the 64-bit build.
