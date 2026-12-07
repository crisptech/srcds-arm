/**
 * JB Reports: !report a player to the admins, with evidence attached automatically.
 *
 * Players:
 *  - !report   points to Discord first (reports there can include clips), then: pick a player
 *              (players who just hurt or killed you first, plus players who left in the last
 *              10 minutes), pick a reason, done. "Other" asks you to type the reason in chat.
 *
 * Every report records the map, round, both players' teams, alive and rebel status, and the
 * last 30 seconds of damage and kills between the two (plus the reported player's other kills).
 *
 * Admins:
 *  - chat alert and a sound when a report comes in
 *  - !reports  open reports: details, then Slay, CT ban, Kick, Ban or Dismiss
 *
 * Reports are written as JSON lines to addons/sourcemod/data/jb_reports/reports.jsonl. The
 * Discord relay (tools/report_relay.py) posts them to a Discord channel, and the admin panel reads
 * them too. Discord's webhook link never touches the game server.
 *
 * Limits: one report per player every 2 minutes, and the same player cannot report the same
 * person twice in one round.
 *
 * Server console (tests): jb_report_status, jb_report_test <reporter userid> <target userid>
 * <reason 1-7> [text], jb_report_test_action <id> <slay|kick|ban|ctban|dismiss> [minutes],
 * jb_report_test_hit <attacker userid> <victim userid> <damage>.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <cstrike>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.0.0"
#define TAG "\x0799CCFF[Report]\x01"
#define HL "\x07FFD966"
#define SOUND_ALERT "buttons/blip1.wav"
#define MAX_REPORTS 60
#define MAX_EVIDENCE 8

// SM_Hosties and JB CT Ban natives; both optional.
native bool IsClientRebel(int client);
native bool JB_CTBan(const char[] steamid64, const char[] name, int minutes, const char[] reason, const char[] admin);

public Plugin myinfo =
{
	name = "JB Reports",
	author = "Pure Tech",
	description = "!report players with automatic evidence, admin tools and Discord",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

static const char g_Reasons[][] = {
	"Freekill", "Gunplant / baiting", "Mic spam", "Cheating", "Racism / harassment", "Warden broke rules", "Other"
};

enum struct Player
{
	char key[40];       // SteamID64, or BOT_<name>
	char sid2[40];      // STEAM_0:x:y for offline bans
	char name[MAX_NAME_LENGTH];
	int userid;
	int team;
	bool online;
	float leftAt;
}

enum struct Hit
{
	float t;
	int attacker;       // userid
	int victim;         // userid
	int dmg;
	bool kill;
	bool victimRebel;
	int attackerTeam;
	int victimTeam;
	char weapon[24];
	char attackerName[MAX_NAME_LENGTH];
	char victimName[MAX_NAME_LENGTH];
}

enum struct Report
{
	int id;
	int time;
	char reason[32];
	char details[128];
	char reporterKey[40];
	char reporterName[MAX_NAME_LENGTH];
	char targetKey[40];
	char targetSid2[40];
	char targetName[MAX_NAME_LENGTH];
	int round;
	bool handled;
	char action[64];
}

ConVar g_CvDiscord, g_CvCooldown, g_CvEvidence, g_CvLeftMinutes, g_CvAllowBots;
ArrayList g_Players, g_Hits, g_Reports;
StringMap g_Cooldown, g_Dup;
int g_Round, g_NextId = 1;
float g_RoundStart;
char g_Dir[PLATFORM_MAX_PATH], g_File[PLATFORM_MAX_PATH], g_IdFile[PLATFORM_MAX_PATH];

// per-reporter state while picking
char g_PickKey[MAXPLAYERS + 1][40];
float g_TypingUntil[MAXPLAYERS + 1];
int g_ViewId[MAXPLAYERS + 1];

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	MarkNativeAsOptional("IsClientRebel");
	MarkNativeAsOptional("JB_CTBan");
	return APLRes_Success;
}

public void OnPluginStart()
{
	CreateConVar("jb_reports_version", PLUGIN_VERSION, "JB Reports version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	g_CvDiscord = CreateConVar("jb_report_discord", "", "Discord invite link shown by !report (empty = skip the Discord notice)");
	g_CvCooldown = CreateConVar("jb_report_cooldown", "120", "Seconds between two reports by the same player", _, true, 0.0);
	g_CvEvidence = CreateConVar("jb_report_evidence_seconds", "30", "Seconds of damage and kills attached to a report", _, true, 5.0, true, 120.0);
	g_CvLeftMinutes = CreateConVar("jb_report_left_minutes", "10", "Players who left this many minutes ago can still be reported", _, true, 0.0);
	g_CvAllowBots = CreateConVar("jb_report_allow_bots", "0", "Let players report bots (for testing)", _, true, 0.0, true, 1.0);
	AutoExecConfig(true, "jb_reports");

	RegConsoleCmd("sm_report", Cmd_Report, "Report a player to the admins");
	RegConsoleCmd("sm_calladmin", Cmd_Report, "Report a player to the admins");
	RegAdminCmd("sm_reports", Cmd_Reports, ADMFLAG_GENERIC, "Open reports: view and act on them");
	RegServerCmd("jb_report_status", Cmd_Status, "Print report system state");
	RegServerCmd("jb_report_test", Cmd_Test, "Test: jb_report_test <reporter userid> <target userid> <reason 1-7> [text]");
	RegServerCmd("jb_report_test_action", Cmd_TestAction, "Test: jb_report_test_action <id> <slay|kick|ban|ctban|dismiss> [minutes]");
	RegServerCmd("jb_report_test_hit", Cmd_TestHit, "Test: jb_report_test_hit <attacker userid> <victim userid> <damage> deals real damage (fires the game's hurt/death events)");

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("player_hurt", Event_PlayerHurt);
	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_team", Event_PlayerTeam);
	HookEvent("player_changename", Event_ChangeName);

	g_Players = new ArrayList(sizeof(Player));
	g_Hits = new ArrayList(sizeof(Hit));
	g_Reports = new ArrayList(sizeof(Report));
	g_Cooldown = new StringMap();
	g_Dup = new StringMap();

	BuildPath(Path_SM, g_Dir, sizeof(g_Dir), "data/jb_reports");
	if (!DirExists(g_Dir))
		CreateDirectory(g_Dir, 511);
	BuildPath(Path_SM, g_File, sizeof(g_File), "data/jb_reports/reports.jsonl");
	BuildPath(Path_SM, g_IdFile, sizeof(g_IdFile), "data/jb_reports/next_id.txt");
	File f = OpenFile(g_IdFile, "r");
	if (f != null)
	{
		char line[16];
		if (f.ReadLine(line, sizeof(line)))
			g_NextId = StringToInt(line) > 0 ? StringToInt(line) : 1;
		delete f;
	}

	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i))
			TrackClient(i);
}

public void OnMapStart()
{
	PrecacheSound(SOUND_ALERT);
	g_Hits.Clear();
	g_RoundStart = GetEngineTime();
}

// ----------------------------------------------------------------------------
// Who is (and was) on the server
// ----------------------------------------------------------------------------
bool ClientKey(int client, char[] key, int len)
{
	if (IsFakeClient(client))
	{
		char name[MAX_NAME_LENGTH];
		GetClientName(client, name, sizeof(name));
		Format(key, len, "BOT_%s", name);   // same form as JB CT Ban
		return true;
	}
	return GetClientAuthId(client, AuthId_SteamID64, key, len, true);
}

int FindPlayer(const char[] key)
{
	Player p;
	for (int i = 0; i < g_Players.Length; i++)
	{
		g_Players.GetArray(i, p);
		if (StrEqual(p.key, key))
			return i;
	}
	return -1;
}

void TrackClient(int client)
{
	Player p;
	if (!ClientKey(client, p.key, sizeof(p.key)))
		return;
	int idx = FindPlayer(p.key);
	if (idx != -1)
		g_Players.GetArray(idx, p);
	GetClientName(client, p.name, sizeof(p.name));
	if (!IsFakeClient(client))
		GetClientAuthId(client, AuthId_Steam2, p.sid2, sizeof(p.sid2), true);
	p.userid = GetClientUserId(client);
	p.team = GetClientTeam(client);
	p.online = true;
	p.leftAt = 0.0;
	if (idx == -1)
		g_Players.PushArray(p);
	else
		g_Players.SetArray(idx, p);
}

public void OnClientPostAdminCheck(int client)
{
	TrackClient(client);
	g_PickKey[client][0] = '\0';
	g_TypingUntil[client] = 0.0;
}

public void OnClientDisconnect(int client)
{
	g_TypingUntil[client] = 0.0;
	char key[40];
	if (!IsClientInGame(client) || !ClientKey(client, key, sizeof(key)))
		return;
	int idx = FindPlayer(key);
	if (idx == -1)
		return;
	Player p;
	g_Players.GetArray(idx, p);
	p.team = GetClientTeam(client);
	p.online = false;
	p.leftAt = GetEngineTime();
	g_Players.SetArray(idx, p);
}

void PrunePlayers()
{
	float keep = g_CvLeftMinutes.FloatValue * 60.0, now = GetEngineTime();
	Player p;
	for (int i = g_Players.Length - 1; i >= 0; i--)
	{
		g_Players.GetArray(i, p);
		if (!p.online && now - p.leftAt > keep)
			g_Players.Erase(i);
	}
}

public void Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client == 0 || !IsClientInGame(client))
		return;
	char key[40];
	if (!ClientKey(client, key, sizeof(key)))
		return;
	int idx = FindPlayer(key);
	if (idx == -1)
		return;
	Player p;
	g_Players.GetArray(idx, p);
	p.team = event.GetInt("team");
	g_Players.SetArray(idx, p);
}

public void Event_ChangeName(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client == 0 || IsFakeClient(client))
		return;
	char key[40];
	if (!ClientKey(client, key, sizeof(key)))
		return;
	int idx = FindPlayer(key);
	if (idx == -1)
		return;
	Player p;
	g_Players.GetArray(idx, p);
	event.GetString("newname", p.name, sizeof(p.name));
	g_Players.SetArray(idx, p);
}

// ----------------------------------------------------------------------------
// Combat log (evidence)
// ----------------------------------------------------------------------------
public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	g_Round++;
	g_RoundStart = GetEngineTime();
}

bool HostiesRebel(int client)
{
	if (GetFeatureStatus(FeatureType_Native, "IsClientRebel") != FeatureStatus_Available)
		return false;
	return IsClientRebel(client);
}

void AddHit(int attacker, int victim, int dmg, bool kill, const char[] weapon)
{
	if (attacker <= 0 || attacker == victim || !IsClientInGame(attacker) || !IsClientInGame(victim))
		return;
	Hit h;
	h.t = GetEngineTime();
	h.attacker = GetClientUserId(attacker);
	h.victim = GetClientUserId(victim);
	h.dmg = dmg;
	h.kill = kill;
	h.victimRebel = HostiesRebel(victim);
	h.attackerTeam = GetClientTeam(attacker);
	h.victimTeam = GetClientTeam(victim);
	strcopy(h.weapon, sizeof(h.weapon), weapon);
	GetClientName(attacker, h.attackerName, sizeof(h.attackerName));
	GetClientName(victim, h.victimName, sizeof(h.victimName));
	g_Hits.PushArray(h);
	// keep two minutes: enough for any evidence window and the "hit you" labels
	Hit old;
	while (g_Hits.Length > 0)
	{
		g_Hits.GetArray(0, old);
		if (h.t - old.t <= 120.0 && g_Hits.Length <= 2000)
			break;
		g_Hits.Erase(0);
	}
}

public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
	char weapon[24];
	event.GetString("weapon", weapon, sizeof(weapon));
	AddHit(GetClientOfUserId(event.GetInt("attacker")), GetClientOfUserId(event.GetInt("userid")),
		event.GetInt("dmg_health"), false, weapon);
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	char weapon[24];
	event.GetString("weapon", weapon, sizeof(weapon));
	AddHit(GetClientOfUserId(event.GetInt("attacker")), GetClientOfUserId(event.GetInt("userid")),
		0, true, weapon);
}

static const char g_TeamNames[][] = { "Spec", "Spec", "T", "CT" };

int TeamIdx(int team)
{
	return team >= 0 && team <= 3 ? team : 0;
}

// What the target did to the reporter recently, for the player menu ("killed you 12 s ago").
bool RecentAgainst(int targetUserid, int reporterUserid, char[] out, int len)
{
	Hit h;
	float now = GetEngineTime();
	for (int i = g_Hits.Length - 1; i >= 0; i--)
	{
		g_Hits.GetArray(i, h);
		if (now - h.t > 120.0)
			break;
		if (h.attacker == targetUserid && h.victim == reporterUserid)
		{
			Format(out, len, "%s you %d s ago", h.kill ? "killed" : "hit", RoundToFloor(now - h.t));
			return true;
		}
	}
	return false;
}

// Builds evidence lines: everything between the two players in the window, plus the reported
// player's other kills. Hits are merged per attacker/victim pair.
int BuildEvidence(int reporterUserid, int targetUserid, char[][] lines, int maxLines, int lineLen)
{
	float now = GetEngineTime(), window = g_CvEvidence.FloatValue;
	ArrayList pairs = new ArrayList(2);   // [attacker, victim]
	Hit h;
	for (int i = 0; i < g_Hits.Length; i++)
	{
		g_Hits.GetArray(i, h);
		if (now - h.t > window)
			continue;
		bool between = (h.attacker == targetUserid && h.victim == reporterUserid) || (h.attacker == reporterUserid && h.victim == targetUserid);
		bool targetKill = h.attacker == targetUserid && h.kill;
		if (!between && !targetKill)
			continue;
		bool seen = false;
		for (int j = 0; j < pairs.Length; j++)
			if (pairs.Get(j, 0) == h.attacker && pairs.Get(j, 1) == h.victim)
				seen = true;
		if (!seen)
		{
			int idx = pairs.Push(h.attacker);
			pairs.Set(idx, h.victim, 1);
		}
	}

	int n = 0;
	for (int j = 0; j < pairs.Length && n < maxLines; j++)
	{
		int a = pairs.Get(j, 0), v = pairs.Get(j, 1);
		int hits = 0, dmg = 0;
		bool killed = false, rebel = false, first = true;
		float firstT = 0.0, killT = 0.0;
		char weapon[24], aName[MAX_NAME_LENGTH], vName[MAX_NAME_LENGTH];
		int aTeam, vTeam;
		for (int i = 0; i < g_Hits.Length; i++)
		{
			g_Hits.GetArray(i, h);
			if (now - h.t > window || h.attacker != a || h.victim != v)
				continue;
			if (first)
			{
				first = false;
				firstT = h.t;
				rebel = h.victimRebel;
				strcopy(aName, sizeof(aName), h.attackerName);
				strcopy(vName, sizeof(vName), h.victimName);
				aTeam = h.attackerTeam;
				vTeam = h.victimTeam;
			}
			if (h.kill)
			{
				killed = true;
				killT = h.t;
			}
			else
			{
				hits++;
				dmg += h.dmg;
			}
			if (h.weapon[0])
				strcopy(weapon, sizeof(weapon), h.weapon);
		}
		if (first)
			continue;
		// "bob (CT) hit alice (T) 3 times for 160 damage, then killed them, with m4a1, 18 s ago. alice was not a rebel."
		char times[16], what[96], rebelNote[80] = "";
		if (hits == 1)
			strcopy(times, sizeof(times), "once");
		else
			Format(times, sizeof(times), "%d times", hits);
		if (hits > 0 && killed)
			Format(what, sizeof(what), " %s for %d damage, then killed them,", times, dmg);
		else if (hits > 0)
			Format(what, sizeof(what), " %s for %d damage", times, dmg);
		float ago = now - (killed ? killT : firstT);
		if (vTeam == CS_TEAM_T)   // only prisoners can be rebels
			Format(rebelNote, sizeof(rebelNote), " %s was %s.", vName, rebel ? "a rebel" : "not a rebel");
		Format(lines[n], lineLen, "%s (%s) %s %s (%s)%s with %s, %d s ago.%s",
			aName, g_TeamNames[TeamIdx(aTeam)], hits > 0 ? "hit" : "killed", vName, g_TeamNames[TeamIdx(vTeam)],
			what, weapon[0] ? weapon : "?", RoundToFloor(ago), rebelNote);
		n++;
	}
	delete pairs;
	return n;
}

// ----------------------------------------------------------------------------
// !report flow
// ----------------------------------------------------------------------------
public Action Cmd_Report(int client, int args)
{
	if (client == 0)
		return Plugin_Handled;
	char invite[128];
	g_CvDiscord.GetString(invite, sizeof(invite));
	if (!invite[0])
	{
		ShowPlayerMenu(client);
		return Plugin_Handled;
	}
	Menu m = new Menu(Menu_Notice);
	m.SetTitle("Report a player\n \nDiscord reports are better: you can add\nclips and screenshots, and admins see them faster.\n%s\n ", invite);
	m.AddItem("game", "Report here in game");
	m.AddItem("link", "Put the Discord link in my chat");
	m.Display(client, 30);
	return Plugin_Handled;
}

public int Menu_Notice(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Select)
	{
		char info[8];
		menu.GetItem(item, info, sizeof(info));
		if (StrEqual(info, "link"))
		{
			char invite[128];
			g_CvDiscord.GetString(invite, sizeof(invite));
			PrintToChat(client, "%s Discord: %s%s", TAG, HL, invite);
			PrintToChat(client, "%s It is in your console too (~), where you can copy it.", TAG);
			PrintToConsole(client, "Discord: %s", invite);
		}
		else
			ShowPlayerMenu(client);
	}
	return 0;
}

void ShowPlayerMenu(int client)
{
	PrunePlayers();
	int me = GetClientUserId(client);
	char myKey[40];
	ClientKey(client, myKey, sizeof(myKey));
	Menu m = new Menu(Menu_Player);
	m.SetTitle("Report: who?\n ");
	Player p;
	char label[96], recent[48], info[48];
	bool allowBots = g_CvAllowBots.BoolValue;
	int added = 0;
	// 1. online players who just hurt or killed you, 2. other online players, 3. players who left
	for (int pass = 0; pass < 3; pass++)
	{
		for (int i = 0; i < g_Players.Length; i++)
		{
			g_Players.GetArray(i, p);
			if (StrEqual(p.key, myKey))
				continue;
			if (!allowBots && StrContains(p.key, "BOT_") == 0)
				continue;
			bool hasRecent = p.online && RecentAgainst(p.userid, me, recent, sizeof(recent));
			if ((pass == 0 && !hasRecent) || (pass == 1 && (!p.online || hasRecent)) || (pass == 2 && p.online))
				continue;
			if (pass == 0)
				Format(label, sizeof(label), "%s (%s): %s", p.name, g_TeamNames[TeamIdx(p.team)], recent);
			else if (pass == 1)
				Format(label, sizeof(label), "%s (%s)", p.name, g_TeamNames[TeamIdx(p.team)]);
			else
				Format(label, sizeof(label), "%s (left %d min ago)", p.name, RoundToFloor((GetEngineTime() - p.leftAt) / 60.0));
			Format(info, sizeof(info), "%s", p.key);
			m.AddItem(info, label);
			added++;
		}
	}
	if (added == 0)
	{
		delete m;
		PrintToChat(client, "%s There is nobody to report right now.", TAG);
		return;
	}
	m.Display(client, 40);
}

public int Menu_Player(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Select)
	{
		menu.GetItem(item, g_PickKey[client], sizeof(g_PickKey[]));
		ShowReasonMenu(client);
	}
	return 0;
}

void ShowReasonMenu(int client)
{
	int idx = FindPlayer(g_PickKey[client]);
	if (idx == -1)
		return;
	Player p;
	g_Players.GetArray(idx, p);
	Menu m = new Menu(Menu_Reason);
	m.SetTitle("Report %s: why?\n ", p.name);
	char info[4];
	for (int i = 0; i < sizeof(g_Reasons); i++)
	{
		IntToString(i, info, sizeof(info));
		m.AddItem(info, g_Reasons[i]);
	}
	m.ExitBackButton = true;
	m.Display(client, 40);
}

public int Menu_Reason(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Cancel && item == MenuCancel_ExitBack)
		ShowPlayerMenu(client);
	else if (action == MenuAction_Select)
	{
		char info[4];
		menu.GetItem(item, info, sizeof(info));
		int r = StringToInt(info);
		if (r == sizeof(g_Reasons) - 1)
		{
			g_TypingUntil[client] = GetEngineTime() + 60.0;
			PrintToChat(client, "%s Type the reason in chat now (only admins see it). Type %scancel%s to stop.", TAG, HL, "\x01");
			return 0;
		}
		SubmitReport(client, GetClientUserId(client), g_PickKey[client], g_Reasons[r], "", false);
	}
	return 0;
}

public Action OnClientSayCommand(int client, const char[] command, const char[] sArgs)
{
	if (client <= 0 || g_TypingUntil[client] == 0.0)
		return Plugin_Continue;
	if (GetEngineTime() > g_TypingUntil[client])
	{
		g_TypingUntil[client] = 0.0;
		return Plugin_Continue;
	}
	g_TypingUntil[client] = 0.0;
	char text[128];
	strcopy(text, sizeof(text), sArgs);
	StripQuotes(text);
	TrimString(text);
	if (!text[0] || StrEqual(text, "cancel", false) || StrEqual(text, "!cancel", false))
	{
		PrintToChat(client, "%s Report cancelled.", TAG);
		return Plugin_Stop;
	}
	SubmitReport(client, GetClientUserId(client), g_PickKey[client], "Other", text, false);
	return Plugin_Stop;   // keep the reason out of public chat
}

// ----------------------------------------------------------------------------
// Submitting
// ----------------------------------------------------------------------------
// reporter may be 0 for test reports from the console (reporterUserid still names the player).
bool SubmitReport(int reporter, int reporterUserid, const char[] targetKey, const char[] reason, const char[] details, bool test)
{
	int rc = GetClientOfUserId(reporterUserid);
	if (rc == 0)
	{
		if (test) PrintToServer("jb_report_test: reporter userid %d not found", reporterUserid);
		return false;
	}
	int tIdx = FindPlayer(targetKey);
	if (tIdx == -1)
	{
		Reply(reporter, "That player is not on the list any more.");
		return false;
	}
	Player target, rep;
	g_Players.GetArray(tIdx, target);
	char repKey[40];
	if (!ClientKey(rc, repKey, sizeof(repKey)))
	{
		Reply(reporter, "Your Steam ID is not ready yet. Try again in a moment.");
		return false;
	}
	if (StrEqual(repKey, targetKey))
	{
		Reply(reporter, "You cannot report yourself.");
		return false;
	}
	int rIdx = FindPlayer(repKey);
	if (rIdx != -1)
		g_Players.GetArray(rIdx, rep);

	// limits
	float now = GetEngineTime(), last;
	if (g_Cooldown.GetValue(repKey, last) && now - last < g_CvCooldown.FloatValue)
	{
		char msg[96];
		Format(msg, sizeof(msg), "You can send another report in %d s.", RoundToCeil(g_CvCooldown.FloatValue - (now - last)));
		Reply(reporter, msg);
		if (test) PrintToServer("jb_report_test: refused (cooldown)");
		return false;
	}
	char dupKey[100];
	Format(dupKey, sizeof(dupKey), "%s|%s|%d", repKey, targetKey, g_Round);
	int dummy;
	if (g_Dup.GetValue(dupKey, dummy))
	{
		Reply(reporter, "You already reported this player this round.");
		if (test) PrintToServer("jb_report_test: refused (duplicate this round)");
		return false;
	}
	g_Cooldown.SetValue(repKey, now);
	g_Dup.SetValue(dupKey, 1);

	// the report
	Report r;
	r.id = g_NextId++;
	r.time = GetTime();
	strcopy(r.reason, sizeof(r.reason), reason);
	strcopy(r.details, sizeof(r.details), details);
	strcopy(r.reporterKey, sizeof(r.reporterKey), repKey);
	GetClientName(rc, r.reporterName, sizeof(r.reporterName));
	strcopy(r.targetKey, sizeof(r.targetKey), target.key);
	strcopy(r.targetSid2, sizeof(r.targetSid2), target.sid2);
	strcopy(r.targetName, sizeof(r.targetName), target.name);
	r.round = g_Round;
	g_Reports.PushArray(r);
	if (g_Reports.Length > MAX_REPORTS)
		g_Reports.Erase(0);
	SaveNextId();

	char evidence[MAX_EVIDENCE][256];
	int ne = BuildEvidence(reporterUserid, target.online ? target.userid : target.userid, evidence, MAX_EVIDENCE, 256);
	int tc = target.online ? GetClientOfUserId(target.userid) : 0;
	int admins = WriteReport(r, rc, tc, target, evidence, ne);

	// tell people
	if (reporter > 0)
	{
		if (admins > 0)
			PrintToChat(reporter, "%s Report %s#%d%s sent. %d admin(s) online were told.", TAG, HL, r.id, "\x01", admins);
		else
			PrintToChat(reporter, "%s Report %s#%d%s sent. No admin is online right now; it went to Discord.", TAG, HL, r.id, "\x01");
	}
	AlertAdmins(r);
	LogAction(rc, tc, "\"%L\" reported \"%s\" (%s): %s %s", rc, r.targetName, r.targetKey, r.reason, r.details);
	if (test)
		PrintToServer("jb_report_test: report #%d written, evidence_lines=%d admins_online=%d", r.id, ne, admins);
	return true;
}

void Reply(int client, const char[] msg)
{
	if (client > 0 && IsClientInGame(client))
		PrintToChat(client, "%s %s", TAG, msg);
	else
		PrintToServer("[Report] %s", msg);
}

void SaveNextId()
{
	File f = OpenFile(g_IdFile, "w");
	if (f != null)
	{
		f.WriteLine("%d", g_NextId);
		delete f;
	}
}

int CountAdmins()
{
	int n = 0;
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && !IsFakeClient(i) && CheckCommandAccess(i, "sm_reports", ADMFLAG_GENERIC))
			n++;
	return n;
}

void AlertAdmins(Report r)
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || IsFakeClient(i) || !CheckCommandAccess(i, "sm_reports", ADMFLAG_GENERIC))
			continue;
		PrintToChat(i, "%s %s#%d%s %s reported %s%s%s: %s%s%s. Type %s!reports%s to handle it.", TAG, HL, r.id, "\x01",
			r.reporterName, HL, r.targetName, "\x01", HL, r.reason, "\x01", HL, "\x01");
		EmitSoundToClient(i, SOUND_ALERT);
	}
}

// ----------------------------------------------------------------------------
// JSON lines file (read by the Discord relay and the admin panel)
// ----------------------------------------------------------------------------
void JsonEscape(const char[] input, char[] output, int len)
{
	int o = 0;
	for (int i = 0; input[i] != '\0' && o < len - 7; i++)
	{
		int c = input[i] & 0xFF;
		if (c == '"' || c == '\\')
		{
			output[o++] = '\\';
			output[o++] = c;
		}
		else if (c < 0x20)
		{
			Format(output[o], len - o, "\\u%04x", c);
			o += 6;
		}
		else
			output[o++] = c;
	}
	output[o] = '\0';
}

void JsonPlayer(char[] out, int len, const char[] name, const char[] key, int team, bool online, bool alive, bool rebel)
{
	char n[MAX_NAME_LENGTH * 6], k[80];
	JsonEscape(name, n, sizeof(n));
	JsonEscape(key, k, sizeof(k));
	Format(out, len, "{\"name\":\"%s\",\"steamid\":\"%s\",\"team\":\"%s\",\"online\":%s,\"alive\":%s,\"rebel\":%s}",
		n, k, g_TeamNames[TeamIdx(team)], online ? "true" : "false", alive ? "true" : "false", rebel ? "true" : "false");
}

void AppendLine(const char[] line)
{
	File f = OpenFile(g_File, "a");
	if (f == null)
	{
		LogError("Could not write %s", g_File);
		return;
	}
	f.WriteString(line, false);
	f.WriteString("\n", false);
	delete f;
}

int WriteReport(Report r, int rc, int tc, Player target, char[][] evidence, int ne)
{
	char map[64], host[128], mapE[128], hostE[256], reasonE[64], detailsE[512];
	GetCurrentMap(map, sizeof(map));
	FindConVar("hostname").GetString(host, sizeof(host));
	JsonEscape(map, mapE, sizeof(mapE));
	JsonEscape(host, hostE, sizeof(hostE));
	JsonEscape(r.reason, reasonE, sizeof(reasonE));
	JsonEscape(r.details, detailsE, sizeof(detailsE));

	char repJ[512], tarJ[512];
	JsonPlayer(repJ, sizeof(repJ), r.reporterName, r.reporterKey, GetClientTeam(rc), true, IsPlayerAlive(rc), HostiesRebel(rc));
	bool tOnline = tc > 0 && IsClientInGame(tc);
	JsonPlayer(tarJ, sizeof(tarJ), r.targetName, r.targetKey, tOnline ? GetClientTeam(tc) : target.team,
		tOnline, tOnline && IsPlayerAlive(tc), tOnline && HostiesRebel(tc));

	char ev[MAX_EVIDENCE * 600] = "[", esc[600];
	for (int i = 0; i < ne; i++)
	{
		JsonEscape(evidence[i], esc, sizeof(esc));
		Format(ev, sizeof(ev), "%s%s\"%s\"", ev, i ? "," : "", esc);
	}
	StrCat(ev, sizeof(ev), "]");

	int admins = CountAdmins();
	int secs = RoundToFloor(GetEngineTime() - g_RoundStart);
	char line[8192];
	Format(line, sizeof(line),
		"{\"type\":\"report\",\"id\":%d,\"time\":%d,\"server\":\"%s\",\"map\":\"%s\",\"round\":%d,\"round_time\":%d,\"reason\":\"%s\",\"details\":\"%s\",\"reporter\":%s,\"target\":%s,\"evidence\":%s,\"admins_online\":%d}",
		r.id, r.time, hostE, mapE, r.round, secs, reasonE, detailsE, repJ, tarJ, ev, admins);
	AppendLine(line);
	return admins;
}

void WriteAction(int id, const char[] admin, const char[] adminKey, const char[] action)
{
	char a[MAX_NAME_LENGTH * 6], k[80], act[160], line[512];
	JsonEscape(admin, a, sizeof(a));
	JsonEscape(adminKey, k, sizeof(k));
	JsonEscape(action, act, sizeof(act));
	Format(line, sizeof(line), "{\"type\":\"action\",\"id\":%d,\"time\":%d,\"admin\":\"%s\",\"admin_steamid\":\"%s\",\"action\":\"%s\"}",
		id, GetTime(), a, k, act);
	AppendLine(line);
}

// ----------------------------------------------------------------------------
// Admin side: !reports
// ----------------------------------------------------------------------------
int FindReport(int id, Report r)
{
	for (int i = 0; i < g_Reports.Length; i++)
	{
		g_Reports.GetArray(i, r);
		if (r.id == id)
			return i;
	}
	return -1;
}

void AgoText(int t, char[] out, int len)
{
	int s = GetTime() - t;
	if (s < 60)
		Format(out, len, "%d s ago", s);
	else if (s < 3600)
		Format(out, len, "%d min ago", s / 60);
	else
		Format(out, len, "%d h ago", s / 3600);
}

public Action Cmd_Reports(int client, int args)
{
	if (client == 0)
	{
		Cmd_Status(0);
		return Plugin_Handled;
	}
	ShowReportList(client);
	return Plugin_Handled;
}

void ShowReportList(int client)
{
	Menu m = new Menu(Menu_List);
	Report r;
	char label[128], info[12], ago[24];
	int open = 0;
	for (int i = g_Reports.Length - 1; i >= 0; i--)
	{
		g_Reports.GetArray(i, r);
		if (r.handled)
			continue;
		AgoText(r.time, ago, sizeof(ago));
		Format(label, sizeof(label), "#%d %s: %s (%s)", r.id, r.reason, r.targetName, ago);
		IntToString(r.id, info, sizeof(info));
		m.AddItem(info, label);
		open++;
	}
	m.SetTitle("Open reports: %d\n ", open);
	if (open == 0)
		m.AddItem("", "No open reports", ITEMDRAW_DISABLED);
	m.Display(client, 60);
}

public int Menu_List(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Select)
	{
		char info[12];
		menu.GetItem(item, info, sizeof(info));
		ShowReportDetails(client, StringToInt(info));
	}
	return 0;
}

int OnlineByKey(const char[] key)
{
	char k[40];
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && ClientKey(i, k, sizeof(k)) && StrEqual(k, key))
			return i;
	return 0;
}

void ShowReportDetails(int client, int id)
{
	Report r;
	if (FindReport(id, r) == -1)
		return;
	g_ViewId[client] = id;
	int t = OnlineByKey(r.targetKey);
	char ago[24], state[48];
	AgoText(r.time, ago, sizeof(ago));
	if (t == 0)
		strcopy(state, sizeof(state), "left the server");
	else
		Format(state, sizeof(state), "%s, %s", g_TeamNames[TeamIdx(GetClientTeam(t))], IsPlayerAlive(t) ? "alive" : "dead");
	Menu m = new Menu(Menu_Details);
	m.SetTitle("Report #%d: %s (%s)\nBy: %s\nAgainst: %s (%s)\nRound %d%s%s\n ",
		r.id, r.reason, ago, r.reporterName, r.targetName, state, r.round,
		r.details[0] ? "\nSays: " : "", r.details);
	bool online = t != 0, alive = online && IsPlayerAlive(t);
	m.AddItem("slay", "Slay", alive ? ITEMDRAW_DEFAULT : ITEMDRAW_DISABLED);
	m.AddItem("ctban", "CT ban...", LibraryExists("jb_ctban") ? ITEMDRAW_DEFAULT : ITEMDRAW_DISABLED);
	m.AddItem("kick", "Kick", online ? ITEMDRAW_DEFAULT : ITEMDRAW_DISABLED);
	m.AddItem("ban", "Ban...");
	m.AddItem("dismiss", "Dismiss (no action)");
	m.ExitBackButton = true;
	m.Display(client, 60);
}

public int Menu_Details(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Cancel && item == MenuCancel_ExitBack)
		ShowReportList(client);
	else if (action == MenuAction_Select)
	{
		char info[12];
		menu.GetItem(item, info, sizeof(info));
		if (StrEqual(info, "ctban") || StrEqual(info, "ban"))
			ShowDuration(client, info);
		else
			ApplyAction(client, g_ViewId[client], info, 0);
	}
	return 0;
}

void ShowDuration(int client, const char[] kind)
{
	Menu m = new Menu(Menu_Duration);
	m.SetTitle("%s for how long?\n ", StrEqual(kind, "ban") ? "Ban" : "CT ban");
	char info[24];
	static const int mins[] = { 60, 1440, 10080, 0 };
	static const char labels[][] = { "1 hour", "1 day", "1 week", "Permanent" };
	for (int i = 0; i < sizeof(mins); i++)
	{
		Format(info, sizeof(info), "%s:%d", kind, mins[i]);
		m.AddItem(info, labels[i]);
	}
	m.ExitBackButton = true;
	m.Display(client, 60);
}

public int Menu_Duration(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Cancel && item == MenuCancel_ExitBack)
		ShowReportDetails(client, g_ViewId[client]);
	else if (action == MenuAction_Select)
	{
		char info[24], parts[2][12];
		menu.GetItem(item, info, sizeof(info));
		ExplodeString(info, ":", parts, 2, sizeof(parts[]));
		ApplyAction(client, g_ViewId[client], parts[0], StringToInt(parts[1]));
	}
	return 0;
}

void DurationText(int minutes, char[] out, int len)
{
	if (minutes == 0)
		strcopy(out, len, "permanently");
	else if (minutes % 10080 == 0)
		Format(out, len, "for %d week(s)", minutes / 10080);
	else if (minutes % 1440 == 0)
		Format(out, len, "for %d day(s)", minutes / 1440);
	else if (minutes % 60 == 0)
		Format(out, len, "for %d hour(s)", minutes / 60);
	else
		Format(out, len, "for %d min", minutes);
}

// admin 0 = server console
bool ApplyAction(int admin, int id, const char[] kind, int minutes)
{
	Report r;
	int idx = FindReport(id, r);
	if (idx == -1)
	{
		Reply(admin, "That report is no longer in memory.");
		return false;
	}
	if (r.handled)
	{
		char msg[96];
		Format(msg, sizeof(msg), "Report #%d was already handled (%s).", id, r.action);
		Reply(admin, msg);
		return false;
	}
	char adminName[MAX_NAME_LENGTH] = "Console", adminKey[40] = "", why[160], dur[32];
	if (admin > 0)
	{
		GetClientName(admin, adminName, sizeof(adminName));
		ClientKey(admin, adminKey, sizeof(adminKey));
	}
	Format(why, sizeof(why), "Report #%d: %s", r.id, r.reason);
	DurationText(minutes, dur, sizeof(dur));
	int t = OnlineByKey(r.targetKey);
	char done[64];

	if (StrEqual(kind, "slay"))
	{
		if (t == 0 || !IsPlayerAlive(t)) { Reply(admin, "They are not alive."); return false; }
		ForcePlayerSuicide(t);
		strcopy(done, sizeof(done), "Slain");
	}
	else if (StrEqual(kind, "kick"))
	{
		if (t == 0) { Reply(admin, "They are not on the server."); return false; }
		KickClient(t, "Kicked by an admin (%s)", why);
		strcopy(done, sizeof(done), "Kicked");
	}
	else if (StrEqual(kind, "ctban"))
	{
		if (GetFeatureStatus(FeatureType_Native, "JB_CTBan") != FeatureStatus_Available)
		{
			Reply(admin, "The CT ban plugin is not loaded.");
			return false;
		}
		JB_CTBan(r.targetKey, r.targetName, minutes, why, adminName);
		Format(done, sizeof(done), "CT banned %s", dur);
	}
	else if (StrEqual(kind, "ban"))
	{
		if (t != 0 && IsFakeClient(t))
			KickClient(t, "Banned (test bot)");
		else if (t != 0)
			BanClient(t, minutes, BANFLAG_AUTO, why, "Banned by an admin after a report", "sm_ban", admin);
		else if (r.targetSid2[0])
			BanIdentity(r.targetSid2, minutes, BANFLAG_AUTHID, why, "sm_addban", admin);
		else
		{
			Reply(admin, "No Steam ID for this player, so they cannot be banned while offline.");
			return false;
		}
		Format(done, sizeof(done), "Banned %s", dur);
	}
	else if (StrEqual(kind, "dismiss"))
		strcopy(done, sizeof(done), "Dismissed");
	else
	{
		Reply(admin, "Unknown action.");
		return false;
	}

	r.handled = true;
	strcopy(r.action, sizeof(r.action), done);
	g_Reports.SetArray(idx, r);
	WriteAction(r.id, adminName, adminKey, done);
	LogAction(admin, t, "\"%s\" handled report #%d against \"%s\": %s", adminName, r.id, r.targetName, done);

	char msg[160];
	Format(msg, sizeof(msg), "Report #%d against %s: %s.", r.id, r.targetName, done);
	Reply(admin, msg);
	int rep = OnlineByKey(r.reporterKey);
	if (rep != 0 && rep != admin && !IsFakeClient(rep))
		PrintToChat(rep, "%s An admin handled your report %s#%d%s against %s: %s%s%s.", TAG, HL, r.id, "\x01", r.targetName, HL, done, "\x01");
	return true;
}

// ----------------------------------------------------------------------------
// Console: status and tests
// ----------------------------------------------------------------------------
public Action Cmd_Status(int args)
{
	int open = 0, online = 0, left = 0;
	Report r;
	for (int i = 0; i < g_Reports.Length; i++)
	{
		g_Reports.GetArray(i, r);
		if (!r.handled)
			open++;
	}
	Player p;
	for (int i = 0; i < g_Players.Length; i++)
	{
		g_Players.GetArray(i, p);
		if (p.online) online++; else left++;
	}
	PrintToServer("jb_reports reports=%d open=%d next_id=%d round=%d players_online=%d players_left=%d hits=%d hosties=%s ctban=%s file=%s",
		g_Reports.Length, open, g_NextId, g_Round, online, left, g_Hits.Length,
		GetFeatureStatus(FeatureType_Native, "IsClientRebel") == FeatureStatus_Available ? "yes" : "no",
		LibraryExists("jb_ctban") ? "yes" : "no", g_File);
	return Plugin_Handled;
}

public Action Cmd_Test(int args)
{
	if (args < 3)
	{
		PrintToServer("Usage: jb_report_test <reporter userid> <target userid> <reason 1-7> [text]");
		return Plugin_Handled;
	}
	int ru = GetCmdArgInt(1), tu = GetCmdArgInt(2), reason = GetCmdArgInt(3) - 1;
	char text[128];
	if (args >= 4)
		GetCmdArg(4, text, sizeof(text));
	int tc = GetClientOfUserId(tu), rc = GetClientOfUserId(ru);
	if (tc == 0 || rc == 0 || reason < 0 || reason >= sizeof(g_Reasons))
	{
		PrintToServer("jb_report_test: bad userid or reason");
		return Plugin_Handled;
	}
	TrackClient(rc);
	TrackClient(tc);
	char key[40];
	ClientKey(tc, key, sizeof(key));
	SubmitReport(0, ru, key, g_Reasons[reason], text, true);
	return Plugin_Handled;
}

public Action Cmd_TestHit(int args)
{
	int a = GetClientOfUserId(GetCmdArgInt(1)), v = GetClientOfUserId(GetCmdArgInt(2));
	float dmg = GetCmdArgFloat(3);
	if (a == 0 || v == 0 || !IsPlayerAlive(v) || dmg <= 0.0)
	{
		PrintToServer("jb_report_test_hit: need an attacker, a living victim and damage > 0");
		return Plugin_Handled;
	}
	int weapon = GetEntPropEnt(a, Prop_Send, "m_hActiveWeapon");
	int before = GetClientHealth(v);
	SDKHooks_TakeDamage(v, a, a, dmg, DMG_BULLET, weapon);
	PrintToServer("jb_report_test_hit: %N hit %N for %.0f (health %d -> %d)", a, v, dmg, before,
		IsPlayerAlive(v) ? GetClientHealth(v) : 0);
	return Plugin_Handled;
}

public Action Cmd_TestAction(int args)
{
	if (args < 2)
	{
		PrintToServer("Usage: jb_report_test_action <id> <slay|kick|ban|ctban|dismiss> [minutes]");
		return Plugin_Handled;
	}
	char kind[16];
	GetCmdArg(2, kind, sizeof(kind));
	int ok = ApplyAction(0, GetCmdArgInt(1), kind, args >= 3 ? GetCmdArgInt(3) : 0);
	PrintToServer("jb_report_test_action: %s", ok ? "done" : "refused");
	return Plugin_Handled;
}
