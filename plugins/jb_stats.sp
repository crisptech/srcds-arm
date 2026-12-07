/**
 * JB Stats: records jailbreak stats per player and per map for the website leaderboard.
 *
 *  - !stats       your own numbers
 *  - !hidestats   leave (or rejoin) the public leaderboard; your stats are still counted
 *
 * Per player (by SteamID64): playtime on a team, rounds played, rounds as warden, rebels killed as
 * a guard, guards killed as a prisoner, last requests won. Per map: rounds, guard wins, prisoner
 * wins. Rounds, kills, warden rounds and last requests only count while at least
 * jb_stats_min_players humans are on the teams, so an empty server cannot be farmed. Bots are
 * never counted (jb_stats_bots 1 is for testing only).
 *
 * Stored in SQLite: addons/sourcemod/data/sqlite/jb_stats.sq3. tools/stats_export.py turns it
 * into the website's stats.json. Counters are kept in memory and written at the end of each
 * round, when a player leaves, and at map end.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <cstrike>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.0.0"
#define TAG "\x07E8C547[Stats]\x01"
#define HL "\x07FFD966"
#define PLAYTIME_TICK 10.0

public Plugin myinfo =
{
	name = "JB Stats",
	author = "Pure Tech",
	description = "Jailbreak stats per player and per map, for the website leaderboard",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

// SM_Hosties and JB Warden (both optional)
native bool IsClientRebel(int client);
native int JB_GetWarden();

ConVar g_CvMinPlayers;
ConVar g_CvBots;

Database g_DB;
char g_Map[PLATFORM_MAX_PATH];

char g_Key[MAXPLAYERS + 1][32];     // SteamID64, or BOT_<name> with jb_stats_bots 1; "" = not counted
int g_Play[MAXPLAYERS + 1];         // pending deltas, written on flush
int g_Rounds[MAXPLAYERS + 1];
int g_WardenRounds[MAXPLAYERS + 1];
int g_RebelKills[MAXPLAYERS + 1];
int g_GuardKills[MAXPLAYERS + 1];
int g_LRWon[MAXPLAYERS + 1];

bool g_WasWarden[MAXPLAYERS + 1];   // this round
bool g_SeenRebel[MAXPLAYERS + 1];   // rebel at some point since spawn (Hosties may clear it on death)
int g_LRPartner[MAXPLAYERS + 1];    // userid of the last-request partner, 0 = none

int g_Flushes;
int g_FlushErrors;
int g_MapRoundsCounted;

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	MarkNativeAsOptional("IsClientRebel");
	MarkNativeAsOptional("JB_GetWarden");
	return APLRes_Success;
}

public void OnPluginStart()
{
	g_CvMinPlayers = CreateConVar("jb_stats_min_players", "2", "Humans on the teams needed for rounds, kills, warden rounds and last requests to count", _, true, 1.0, true, 64.0);
	g_CvBots = CreateConVar("jb_stats_bots", "0", "Count bots too (testing only; they appear on the leaderboard)", _, true, 0.0, true, 1.0);
	AutoExecConfig(true, "jb_stats");

	char error[256];
	g_DB = SQLite_UseDatabase("jb_stats", error, sizeof(error));
	if (g_DB == null)
		SetFailState("Could not open the stats database: %s", error);
	CreateTables();

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("round_end", Event_RoundEnd);
	HookEvent("player_spawn", Event_PlayerSpawn);
	HookEvent("player_hurt", Event_PlayerHurt);
	HookEvent("player_death", Event_PlayerDeath);

	RegConsoleCmd("sm_stats", Cmd_Stats, "Show your jailbreak stats");
	RegConsoleCmd("sm_hidestats", Cmd_HideStats, "Leave or rejoin the public leaderboard");
	RegServerCmd("jb_stats_status", Cmd_Status, "Stats database state and pending counters");
	RegServerCmd("jb_stats_flush", Cmd_Flush, "Write pending counters to the database now");

	CreateTimer(PLAYTIME_TICK, Timer_Playtime, _, TIMER_REPEAT);

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i))
			SetKey(i);
	}
}

void CreateTables()
{
	SQL_FastQuery(g_DB, "CREATE TABLE IF NOT EXISTS players ("
		... "steamid TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', "
		... "first_seen INTEGER NOT NULL DEFAULT 0, last_seen INTEGER NOT NULL DEFAULT 0, "
		... "playtime INTEGER NOT NULL DEFAULT 0, rounds INTEGER NOT NULL DEFAULT 0, "
		... "warden_rounds INTEGER NOT NULL DEFAULT 0, rebels_killed INTEGER NOT NULL DEFAULT 0, "
		... "guards_killed INTEGER NOT NULL DEFAULT 0, lr_won INTEGER NOT NULL DEFAULT 0, "
		... "hidden INTEGER NOT NULL DEFAULT 0)");
	SQL_FastQuery(g_DB, "CREATE TABLE IF NOT EXISTS maps ("
		... "name TEXT PRIMARY KEY, rounds INTEGER NOT NULL DEFAULT 0, "
		... "guard_wins INTEGER NOT NULL DEFAULT 0, prisoner_wins INTEGER NOT NULL DEFAULT 0)");
}

public void OnPluginEnd()
{
	// Unloading: write synchronously, threaded queries would be dropped.
	char ins[512], upd[768];
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && BuildFlush(i, ins, sizeof(ins), upd, sizeof(upd)))
		{
			SQL_FastQuery(g_DB, ins);
			SQL_FastQuery(g_DB, upd);
		}
	}
}

public void OnMapStart()
{
	GetCurrentMap(g_Map, sizeof(g_Map));
	g_MapRoundsCounted = 0;
	ResetRound();
}

public void OnMapEnd()
{
	FlushAll();
}

// ----------------------------------------------------------------------------
// Players
// ----------------------------------------------------------------------------
public void OnClientPostAdminCheck(int client)
{
	SetKey(client);
}

void SetKey(int client)
{
	g_Key[client][0] = '\0';
	ClearDeltas(client);
	g_WasWarden[client] = false;
	g_SeenRebel[client] = false;
	g_LRPartner[client] = 0;
	if (IsFakeClient(client))
	{
		if (g_CvBots.BoolValue && !IsClientSourceTV(client))
		{
			char name[MAX_NAME_LENGTH];
			GetClientName(client, name, sizeof(name));
			FormatEx(g_Key[client], sizeof(g_Key[]), "BOT_%s", name);
		}
		return;
	}
	if (!GetClientAuthId(client, AuthId_SteamID64, g_Key[client], sizeof(g_Key[])))
		g_Key[client][0] = '\0';
}

public void OnClientDisconnect(int client)
{
	if (g_Key[client][0] != '\0')
		FlushClients(client);
	g_Key[client][0] = '\0';
}

void ClearDeltas(int client)
{
	g_Play[client] = 0;
	g_Rounds[client] = 0;
	g_WardenRounds[client] = 0;
	g_RebelKills[client] = 0;
	g_GuardKills[client] = 0;
	g_LRWon[client] = 0;
}

bool Counted(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && g_Key[client][0] != '\0';
}

bool OnTeam(int client)
{
	int team = GetClientTeam(client);
	return team == CS_TEAM_T || team == CS_TEAM_CT;
}

// Humans (and bots, when they are counted) on the two teams.
int PlayersOnTeams()
{
	int n = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (Counted(i) && OnTeam(i))
			n++;
	}
	return n;
}

bool StatsLive()
{
	return PlayersOnTeams() >= g_CvMinPlayers.IntValue;
}

public Action Timer_Playtime(Handle timer)
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (Counted(i) && OnTeam(i))
			g_Play[i] += RoundToNearest(PLAYTIME_TICK);
	}
	return Plugin_Continue;
}

// ----------------------------------------------------------------------------
// Rounds, warden, kills, last requests
// ----------------------------------------------------------------------------
void ResetRound()
{
	for (int i = 1; i <= MaxClients; i++)
	{
		g_WasWarden[i] = false;
		g_LRPartner[i] = 0;
	}
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	ResetRound();
}

public void JB_OnWardenSet(int client)
{
	if (client > 0 && client <= MaxClients)
		g_WasWarden[client] = true;
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	int winner = event.GetInt("winner");
	if ((winner == CS_TEAM_T || winner == CS_TEAM_CT) && StatsLive())
	{
		// The warden at round end counts even if the forward was missed (plugin reloaded mid-round).
		if (GetFeatureStatus(FeatureType_Native, "JB_GetWarden") == FeatureStatus_Available)
		{
			int w = JB_GetWarden();
			if (w > 0 && w <= MaxClients)
				g_WasWarden[w] = true;
		}
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!Counted(i) || !OnTeam(i))
				continue;
			g_Rounds[i]++;
			if (g_WasWarden[i] && GetClientTeam(i) == CS_TEAM_CT)
				g_WardenRounds[i]++;
		}
		g_MapRoundsCounted++;
		char q[512];
		g_DB.Format(q, sizeof(q), "INSERT OR IGNORE INTO maps (name) VALUES ('%s')", g_Map);
		Transaction txn = new Transaction();
		txn.AddQuery(q);
		g_DB.Format(q, sizeof(q), "UPDATE maps SET rounds = rounds + 1, guard_wins = guard_wins + %d, prisoner_wins = prisoner_wins + %d WHERE name = '%s'",
			winner == CS_TEAM_CT ? 1 : 0, winner == CS_TEAM_T ? 1 : 0, g_Map);
		txn.AddQuery(q);
		g_DB.Execute(txn, Txn_Ok, Txn_Fail);
	}
	FlushAll();
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client > 0)
		g_SeenRebel[client] = false;
}

bool HostiesRebel(int client)
{
	return GetFeatureStatus(FeatureType_Native, "IsClientRebel") == FeatureStatus_Available && IsClientRebel(client);
}

public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
	int victim = GetClientOfUserId(event.GetInt("userid"));
	if (victim > 0 && IsClientInGame(victim) && HostiesRebel(victim))
		g_SeenRebel[victim] = true;
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int victim = GetClientOfUserId(event.GetInt("userid"));
	int attacker = GetClientOfUserId(event.GetInt("attacker"));
	if (victim <= 0)
		return;

	bool live = StatsLive();
	bool rebel = g_SeenRebel[victim] || HostiesRebel(victim);

	if (live && attacker != victim && Counted(attacker) && Counted(victim))
	{
		int at = GetClientTeam(attacker);
		int vt = GetClientTeam(victim);
		if (at == CS_TEAM_CT && vt == CS_TEAM_T && rebel)
			g_RebelKills[attacker]++;
		else if (at == CS_TEAM_T && vt == CS_TEAM_CT)
			g_GuardKills[attacker]++;
	}

	// Last request: whoever is left standing wins it.
	int partner = GetClientOfUserId(g_LRPartner[victim]);
	if (partner > 0)
	{
		if (live && Counted(partner) && Counted(victim) && IsPlayerAlive(partner))
			g_LRWon[partner]++;
		g_LRPartner[partner] = 0;
	}
	g_LRPartner[victim] = 0;
	g_SeenRebel[victim] = false;
}

// SM_Hosties forward: a last request started.
public void OnStartLR(int prisoner, int guard, int type)
{
	if (prisoner > 0 && prisoner <= MaxClients && guard > 0 && guard <= MaxClients
		&& IsClientInGame(prisoner) && IsClientInGame(guard))
	{
		g_LRPartner[prisoner] = GetClientUserId(guard);
		g_LRPartner[guard] = GetClientUserId(prisoner);
	}
}

// ----------------------------------------------------------------------------
// Writing
// ----------------------------------------------------------------------------
bool HasDeltas(int client)
{
	return g_Play[client] || g_Rounds[client] || g_WardenRounds[client] || g_RebelKills[client]
		|| g_GuardKills[client] || g_LRWon[client];
}

// Builds the two statements for one player and clears their pending counters.
bool BuildFlush(int client, char[] ins, int insLen, char[] upd, int updLen)
{
	if (!Counted(client))
		return false;
	char name[MAX_NAME_LENGTH];
	GetClientName(client, name, sizeof(name));
	int now = GetTime();
	g_DB.Format(ins, insLen, "INSERT OR IGNORE INTO players (steamid, name, first_seen, last_seen) VALUES ('%s', '%s', %d, %d)",
		g_Key[client], name, now, now);
	g_DB.Format(upd, updLen, "UPDATE players SET name = '%s', last_seen = %d, playtime = playtime + %d, rounds = rounds + %d, "
		... "warden_rounds = warden_rounds + %d, rebels_killed = rebels_killed + %d, guards_killed = guards_killed + %d, "
		... "lr_won = lr_won + %d WHERE steamid = '%s'",
		name, now, g_Play[client], g_Rounds[client], g_WardenRounds[client], g_RebelKills[client],
		g_GuardKills[client], g_LRWon[client], g_Key[client]);
	ClearDeltas(client);
	return true;
}

// Flush one client (client > 0) or everyone (0).
void FlushClients(int only)
{
	Transaction txn = new Transaction();
	int queries = 0;
	char ins[512], upd[768];
	for (int i = 1; i <= MaxClients; i++)
	{
		if (only > 0 && i != only)
			continue;
		if (!Counted(i) || (only == 0 && !HasDeltas(i)))
			continue;
		if (BuildFlush(i, ins, sizeof(ins), upd, sizeof(upd)))
		{
			txn.AddQuery(ins);
			txn.AddQuery(upd);
			queries++;
		}
	}
	if (queries == 0)
	{
		delete txn;
		return;
	}
	g_DB.Execute(txn, Txn_Ok, Txn_Fail);
}

void FlushAll()
{
	FlushClients(0);
}

public void Txn_Ok(Database db, any data, int numQueries, DBResultSet[] results, any[] queryData)
{
	g_Flushes++;
}

public void Txn_Fail(Database db, any data, int numQueries, const char[] error, int failIndex, any[] queryData)
{
	g_FlushErrors++;
	LogError("Stats write failed (query %d of %d): %s", failIndex + 1, numQueries, error);
}

// ----------------------------------------------------------------------------
// Commands
// ----------------------------------------------------------------------------
public Action Cmd_Stats(int client, int args)
{
	if (client <= 0 || !Counted(client))
	{
		ReplyToCommand(client, "%s Stats are not recorded for you yet (still connecting, or a bot).", TAG);
		return Plugin_Handled;
	}
	FlushClients(client);   // queued before the read, so the numbers include this session
	char q[256];
	g_DB.Format(q, sizeof(q), "SELECT playtime, rounds, warden_rounds, rebels_killed, guards_killed, lr_won, hidden FROM players WHERE steamid = '%s'", g_Key[client]);
	g_DB.Query(Query_Stats, q, GetClientUserId(client));
	return Plugin_Handled;
}

public void Query_Stats(Database db, DBResultSet results, const char[] error, any userid)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0)
		return;
	if (results == null || !results.FetchRow())
	{
		PrintToChat(client, "%s No stats yet. Play a round first.", TAG);
		return;
	}
	float hours = results.FetchInt(0) / 3600.0;
	PrintToChat(client, "%s %s%.1f h\x01 played, %s%d\x01 rounds, %s%d\x01 as warden.", TAG, HL, hours, HL, results.FetchInt(1), HL, results.FetchInt(2));
	PrintToChat(client, "%s %s%d\x01 rebels killed as guard, %s%d\x01 guards killed as prisoner, %s%d\x01 last requests won.", TAG,
		HL, results.FetchInt(3), HL, results.FetchInt(4), HL, results.FetchInt(5));
	if (results.FetchInt(6))
		PrintToChat(client, "%s You are hidden from the website leaderboard. Type %s!hidestats\x01 to show up again.", TAG, HL);
}

public Action Cmd_HideStats(int client, int args)
{
	if (client <= 0 || !Counted(client))
	{
		ReplyToCommand(client, "%s Stats are not recorded for you yet.", TAG);
		return Plugin_Handled;
	}
	char q[256];
	Transaction txn = new Transaction();
	int now = GetTime();
	char name[MAX_NAME_LENGTH];
	GetClientName(client, name, sizeof(name));
	g_DB.Format(q, sizeof(q), "INSERT OR IGNORE INTO players (steamid, name, first_seen, last_seen) VALUES ('%s', '%s', %d, %d)", g_Key[client], name, now, now);
	txn.AddQuery(q);
	g_DB.Format(q, sizeof(q), "UPDATE players SET hidden = 1 - hidden WHERE steamid = '%s'", g_Key[client]);
	txn.AddQuery(q);
	g_DB.Format(q, sizeof(q), "SELECT hidden FROM players WHERE steamid = '%s'", g_Key[client]);
	txn.AddQuery(q);
	g_DB.Execute(txn, Txn_Hide, Txn_Fail, GetClientUserId(client));
	return Plugin_Handled;
}

public void Txn_Hide(Database db, any userid, int numQueries, DBResultSet[] results, any[] queryData)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0 || results[2] == null || !results[2].FetchRow())
		return;
	if (results[2].FetchInt(0))
		PrintToChat(client, "%s You are now %shidden\x01 from the website leaderboard. Your stats are still kept; %s!hidestats\x01 again to show up.", TAG, HL, HL);
	else
		PrintToChat(client, "%s You are %son the leaderboard\x01 again.", TAG, HL);
}

public Action Cmd_Flush(int args)
{
	FlushAll();
	PrintToServer("jb_stats: flush queued");
	return Plugin_Handled;
}

public Action Cmd_Status(int args)
{
	int counted = 0, pending = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!Counted(i))
			continue;
		counted++;
		if (HasDeltas(i))
			pending++;
	}
	PrintToServer("jb_stats map=%s live=%d on_teams=%d min=%d counted=%d pending=%d flushes=%d errors=%d map_rounds=%d hosties=%s warden=%s bots=%d",
		g_Map, StatsLive(), PlayersOnTeams(), g_CvMinPlayers.IntValue, counted, pending, g_Flushes, g_FlushErrors, g_MapRoundsCounted,
		GetFeatureStatus(FeatureType_Native, "IsClientRebel") == FeatureStatus_Available ? "yes" : "no",
		GetFeatureStatus(FeatureType_Native, "JB_GetWarden") == FeatureStatus_Available ? "yes" : "no",
		g_CvBots.BoolValue);
	for (int i = 1; i <= MaxClients; i++)
	{
		if (Counted(i) && HasDeltas(i))
			PrintToServer("  %N [%s] pending: play=%d rounds=%d warden=%d rebels=%d guards=%d lr=%d", i, g_Key[i],
				g_Play[i], g_Rounds[i], g_WardenRounds[i], g_RebelKills[i], g_GuardKills[i], g_LRWon[i]);
	}
	return Plugin_Handled;
}
