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
| JB Map Vote (`plugins/jb_mapvote.sp`) | End-of-map vote with up to 10 maps and a live vote count on screen | automatic (compiled during setup) |
| CT/T ratio plugin | Keeps about 1 guard per 3 prisoners | manual, see below |
| Warden plugin | Lets one guard be the "warden" who gives orders | manual, optional |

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

## Map vote

When 3 minutes of the map are left, everyone gets a menu with up to 10 choices on keys 1-0:
nominated maps first, the rest picked at random from the map cycle (recently played maps are left
out), and "Extend this map" as the last choice. A box on the right of the screen shows the live
count, sorted by votes. The vote closes after 25 seconds, or as soon as everyone has voted. Ties
are broken at random; if nobody votes, a random map wins.

| Command | Who | What |
|---|---|---|
| `!nominate` or `!nominate NAME` | everyone | put a map in the next vote (one per player) |
| `!revote` | everyone | change your vote while it is open |
| `sm_jbvote` | admins | start the vote now |
| `sm_jbvote_cancel` | admins | cancel a running vote |
| `jb_mapvote_status` | server console / RCON | current vote, choices and counts |

Settings go in `cfg/sourcemod/jb_mapvote.cfg` (created on first start):

| Setting | Meaning | Default |
|---|---|---|
| `jb_mapvote_maps` | maps in the vote, 1-10 (one slot goes to "Extend" when it is on) | `9` |
| `jb_mapvote_extend` | offer "Extend this map" once per map | `1` |
| `jb_mapvote_extend_minutes` | minutes added when Extend wins | `15` |
| `jb_mapvote_start` | start the vote when this many minutes are left | `3` |
| `jb_mapvote_duration` | seconds the vote stays open | `25` |
| `jb_mapvote_exclude` | leave the last N played maps out of the random picks | `3` |

The vote needs a time limit (`mp_timelimit`, 30 minutes in `jailbreak.cfg`).

## Extra plugins (manual)

AlliedModders hosts most jailbreak add-ons as forum attachments without stable download links,
so they are not downloaded automatically. Put the `.smx` files into
`/srv/srcds/jb/cstrike/addons/sourcemod/plugins/` and restart (`sudo systemctl restart srcds@jb`).
Most plugins compiled for SourceMod 1.7 or newer load on 1.12. After adding one, check
`sm plugins list` for errors, especially on the 64-bit build.
