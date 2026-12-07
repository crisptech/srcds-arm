/**
 * JB Map Vote: end-of-map vote with up to 10 choices and a live tally box.
 *
 *  - The vote starts a few minutes before the map's time limit runs out (jb_mapvote_start).
 *  - Everyone gets a menu with up to 10 choices on keys 1-0: nominated maps first, the rest
 *    random from the map cycle, optionally "Extend map" as the last choice.
 *  - While the vote runs, a box on the right of the screen shows the live tally.
 *  - Rock the vote: when more than half of the players type !rtv (or just rtv), the same vote
 *    opens right away (no "Extend" choice) and the winner loads at the end of the round.
 *  - Players: !nominate [map]  (pick any map from the cycle), !revote (change your vote), !rtv
 *  - Admins:  sm_jbvote (start the vote now), sm_jbvote_cancel
 *  - Server:  jb_mapvote_status (state for scripts / the admin panel), jb_rtv_test <userid> (testing)
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.1.0"
#define MAX_CHOICES 10
#define EXTEND_KEY "#extend"

public Plugin myinfo =
{
	name = "JB Map Vote",
	author = "Pure Tech",
	description = "End-of-map vote with up to 10 maps and a live tally",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

ConVar g_cvMaps;
ConVar g_cvExtend;
ConVar g_cvExtendMins;
ConVar g_cvStart;
ConVar g_cvDuration;
ConVar g_cvExclude;
ConVar g_cvBotsVote;
ConVar g_cvTimelimit;
ConVar g_cvRtv;
ConVar g_cvRtvRatio;
ConVar g_cvRtvDelay;
ConVar g_cvRtvWaitMax;

ArrayList g_MapList;       // raw map cycle as SourceMod read it
ArrayList g_Pool;          // all valid maps in the cycle
ArrayList g_Recent;        // recently played, excluded from the random fill
ArrayList g_Nominated;     // map names nominated this map
ArrayList g_NomOwner;      // userid that nominated each entry of g_Nominated
ArrayList g_Choices;       // names in the current vote (EXTEND_KEY for extend)

int g_Vote[MAXPLAYERS + 1];   // choice index per client, -1 = none
int g_VoteId;                 // increments per vote, so stale menus are ignored
int g_SecondsLeft;
int g_Extends;
bool g_Running;
bool g_Done;
Handle g_TickTimer;
int g_MapListSerial = -1;

bool g_Rtv[MAXPLAYERS + 1];   // this player wants a new map
bool g_RtvPassed;             // rock the vote passed on this map (once per map)
bool g_RtvVote;               // the current/last vote was started by rock the vote
bool g_ChangePending;         // change to g_ChangeTo when the round ends
bool g_RoundLive;
char g_ChangeTo[PLATFORM_MAX_PATH];
float g_MapStartTime;
int g_HintSerial;
Handle g_WaitTimer;

public void OnPluginStart()
{
	g_cvMaps = CreateConVar("jb_mapvote_maps", "9", "How many maps to put in the vote (1-10, including nominations).", _, true, 1.0, true, 10.0);
	g_cvExtend = CreateConVar("jb_mapvote_extend", "1", "Add an \"Extend map\" choice (1 extension per map). Uses one of the 10 slots.", _, true, 0.0, true, 1.0);
	g_cvExtendMins = CreateConVar("jb_mapvote_extend_minutes", "15", "Minutes added when \"Extend map\" wins.", _, true, 5.0, true, 60.0);
	g_cvStart = CreateConVar("jb_mapvote_start", "3", "Start the vote when this many minutes of the time limit are left.", _, true, 1.0, true, 15.0);
	g_cvDuration = CreateConVar("jb_mapvote_duration", "25", "How long the vote stays open, in seconds.", _, true, 10.0, true, 60.0);
	g_cvExclude = CreateConVar("jb_mapvote_exclude", "3", "Leave the last N played maps out of the random choices.", _, true, 0.0, true, 20.0);
	g_cvBotsVote = CreateConVar("jb_mapvote_bots_vote", "0", "Testing only: bots vote for a random choice and count as players for rock the vote.", _, true, 0.0, true, 1.0);
	g_cvRtv = CreateConVar("jb_rtv_enable", "1", "Allow rock the vote (!rtv).", _, true, 0.0, true, 1.0);
	g_cvRtvRatio = CreateConVar("jb_rtv_ratio", "0.5", "Rock the vote passes when MORE than this share of the players typed !rtv (0.5 = a majority).", _, true, 0.0, true, 0.99);
	g_cvRtvDelay = CreateConVar("jb_rtv_delay", "120", "Seconds after a map starts before !rtv can be used.", _, true, 0.0, true, 1800.0);
	g_cvRtvWaitMax = CreateConVar("jb_rtv_wait_max", "300", "After rock the vote picks a map, change at the end of the round, but no later than this many seconds.", _, true, 10.0, true, 1800.0);
	AutoExecConfig(true, "jb_mapvote");
	CreateConVar("jb_mapvote_version", PLUGIN_VERSION, "JB Map Vote version", FCVAR_NOTIFY | FCVAR_DONTRECORD);

	g_cvTimelimit = FindConVar("mp_timelimit");

	g_MapList = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	g_Pool = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	g_Recent = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	g_Nominated = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	g_NomOwner = new ArrayList();
	g_Choices = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));

	RegConsoleCmd("sm_nominate", Cmd_Nominate, "Nominate a map for the next map vote");
	RegConsoleCmd("sm_revote", Cmd_Revote, "Change your vote while the map vote is open");
	RegAdminCmd("sm_jbvote", Cmd_StartVote, ADMFLAG_CHANGEMAP, "Start the next-map vote now");
	RegAdminCmd("sm_jbvote_cancel", Cmd_CancelVote, ADMFLAG_CHANGEMAP, "Cancel the running map vote");
	RegServerCmd("jb_mapvote_status", Cmd_Status, "Print the map vote state");
	RegConsoleCmd("sm_rtv", Cmd_Rtv, "Rock the vote: ask for a vote to change the map now");
	RegConsoleCmd("sm_rockthevote", Cmd_Rtv, "Rock the vote: ask for a vote to change the map now");
	RegServerCmd("jb_rtv_test", Cmd_RtvTest, "Testing: jb_rtv_test <userid> makes that player (or bot) type !rtv");

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("round_end", Event_RoundEnd, EventHookMode_PostNoCopy);
}

public void OnMapStart()
{
	g_Running = false;
	g_Done = false;
	g_Extends = 0;
	g_TickTimer = null;
	g_Nominated.Clear();
	g_NomOwner.Clear();
	g_Choices.Clear();
	for (int i = 1; i <= MaxClients; i++)
	{
		g_Vote[i] = -1;
		g_Rtv[i] = false;
	}
	g_RtvPassed = false;
	g_RtvVote = false;
	g_ChangePending = false;
	g_RoundLive = false;
	g_WaitTimer = null;
	g_MapStartTime = GetEngineTime();

	char map[PLATFORM_MAX_PATH];
	GetCurrentMap(map, sizeof(map));
	int idx = g_Recent.FindString(map);
	if (idx != -1)
		g_Recent.Erase(idx);
	g_Recent.PushString(map);
	while (g_Recent.Length > 20)
		g_Recent.Erase(0);

	CreateTimer(10.0, Timer_CheckTime, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnConfigsExecuted()
{
	LoadPool();
}

void LoadPool()
{
	// ReadMapList leaves the array untouched (and returns null) when the file has not changed
	// since the last read, so the raw list must live between calls.
	if (ReadMapList(g_MapList, g_MapListSerial, "jbmapvote", MAPLIST_FLAG_CLEARARRAY) == null && g_MapListSerial == -1)
		LogError("Could not read the map cycle; the vote has no maps.");
	g_Pool.Clear();
	char map[PLATFORM_MAX_PATH];
	for (int i = 0; i < g_MapList.Length; i++)
	{
		g_MapList.GetString(i, map, sizeof(map));
		if (IsMapValid(map) && g_Pool.FindString(map) == -1)
			g_Pool.PushString(map);
	}
}

public void OnClientDisconnect(int client)
{
	if (g_Running && g_Vote[client] != -1)
	{
		g_Vote[client] = -1;
		ShowTally();
	}
	g_Vote[client] = -1;
	g_Rtv[client] = false;
	int userid = GetClientUserId(client);
	int n = g_NomOwner.FindValue(userid);
	if (n != -1 && !g_Running)
	{
		g_NomOwner.Erase(n);
		g_Nominated.Erase(n);
	}
}

public void OnClientDisconnect_Post(int client)
{
	// One player fewer can be enough for the players who already asked for a new map.
	CheckRtv();
}

// ----------------------------------------------------------------------------
// Starting the vote
// ----------------------------------------------------------------------------
public Action Timer_CheckTime(Handle timer)
{
	if (g_Running || g_Done)
		return Plugin_Continue;
	int timeleft;
	if (GetMapTimeLeft(timeleft) && timeleft > 0 && timeleft <= g_cvStart.IntValue * 60)
		StartVote();
	return Plugin_Continue;
}

void StartVote()
{
	if (g_Running)
		return;
	LoadPool();
	BuildChoices();
	if (g_Choices.Length < 2)
	{
		PrintToChatAll("[JB] Not enough maps in the map cycle for a vote.");
		LogMessage("Map vote skipped: only %d choice(s)", g_Choices.Length);
		g_Done = true;
		return;
	}
	g_Running = true;
	g_VoteId++;
	g_SecondsLeft = g_cvDuration.IntValue;
	for (int i = 1; i <= MaxClients; i++)
		g_Vote[i] = -1;

	if (g_RtvVote)
		PrintToChatAll("[JB] Pick the new map! Press 1-%d. It loads at the end of this round.", g_Choices.Length);
	else
		PrintToChatAll("[JB] Vote for the next map! Press 1-%d. Type !revote to change your vote.", g_Choices.Length);
	LogMessage("Map vote started with %d choices%s", g_Choices.Length, g_RtvVote ? " (rock the vote)" : "");
	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsClientInGame(client))
			continue;
		if (IsFakeClient(client))
		{
			if (g_cvBotsVote.BoolValue)
				g_Vote[client] = GetRandomInt(0, g_Choices.Length - 1);
			continue;
		}
		ShowVoteMenu(client);
	}
	ShowTally();
	g_TickTimer = CreateTimer(1.0, Timer_Tick, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

void BuildChoices()
{
	g_Choices.Clear();
	int want = g_cvMaps.IntValue;
	// No "Extend" after rock the vote: the players already said they want a new map.
	bool extend = !g_RtvVote && g_cvExtend.BoolValue && g_Extends < 1 && g_cvTimelimit != null && g_cvTimelimit.FloatValue > 0.0;
	if (extend && want >= MAX_CHOICES)
		want = MAX_CHOICES - 1;

	char current[PLATFORM_MAX_PATH], map[PLATFORM_MAX_PATH];
	GetCurrentMap(current, sizeof(current));

	// 1. Nominations, in the order they were made.
	for (int i = 0; i < g_Nominated.Length && g_Choices.Length < want; i++)
	{
		g_Nominated.GetString(i, map, sizeof(map));
		if (!StrEqual(map, current, false) && g_Choices.FindString(map) == -1)
			g_Choices.PushString(map);
	}

	// 2. Random fill: skip the current and recently played maps when there are enough others.
	ArrayList candidates = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	ArrayList fallback = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	int exclude = g_cvExclude.IntValue;
	for (int i = 0; i < g_Pool.Length; i++)
	{
		g_Pool.GetString(i, map, sizeof(map));
		if (StrEqual(map, current, false) || g_Choices.FindString(map) != -1)
			continue;
		if (IsRecent(map, exclude))
			fallback.PushString(map);
		else
			candidates.PushString(map);
	}
	FillRandom(candidates, want);
	FillRandom(fallback, want);
	delete candidates;
	delete fallback;

	if (extend)
		g_Choices.PushString(EXTEND_KEY);
}

bool IsRecent(const char[] map, int count)
{
	// The current map is the last entry of g_Recent; look at the `count` before it.
	int last = g_Recent.Length - 2;
	char recent[PLATFORM_MAX_PATH];
	for (int i = last; i >= 0 && i > last - count; i--)
	{
		g_Recent.GetString(i, recent, sizeof(recent));
		if (StrEqual(recent, map, false))
			return true;
	}
	return false;
}

void FillRandom(ArrayList from, int want)
{
	char map[PLATFORM_MAX_PATH];
	while (g_Choices.Length < want && from.Length > 0)
	{
		int i = GetRandomInt(0, from.Length - 1);
		from.GetString(i, map, sizeof(map));
		from.Erase(i);
		g_Choices.PushString(map);
	}
}

void ChoiceLabel(int index, char[] buffer, int maxlen)
{
	g_Choices.GetString(index, buffer, maxlen);
	if (StrEqual(buffer, EXTEND_KEY))
		Format(buffer, maxlen, "Extend this map (+%d min)", g_cvExtendMins.IntValue);
}

void ShowVoteMenu(int client)
{
	Menu menu = new Menu(VoteMenuHandler);
	menu.SetTitle("Vote for the next map:\n ");
	char info[16], label[PLATFORM_MAX_PATH + 32];
	for (int i = 0; i < g_Choices.Length; i++)
	{
		Format(info, sizeof(info), "%d:%d", g_VoteId, i);
		ChoiceLabel(i, label, sizeof(label));
		menu.AddItem(info, label);
	}
	menu.Pagination = MENU_NO_PAGINATION;   // up to 10 choices on keys 1-0
	menu.ExitButton = false;
	menu.Display(client, g_SecondsLeft > 0 ? g_SecondsLeft : 1);
}

public int VoteMenuHandler(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
	{
		delete menu;
	}
	else if (action == MenuAction_Select && g_Running)
	{
		char info[16], parts[2][8];
		menu.GetItem(item, info, sizeof(info));
		ExplodeString(info, ":", parts, 2, 8);
		if (StringToInt(parts[0]) != g_VoteId)
			return 0;
		int choice = StringToInt(parts[1]);
		if (choice < 0 || choice >= g_Choices.Length)
			return 0;
		g_Vote[client] = choice;
		char label[PLATFORM_MAX_PATH + 32];
		ChoiceLabel(choice, label, sizeof(label));
		PrintToChat(client, "[JB] You voted for %s. Type !revote to change it.", label);
		ShowTally();
		if (EveryoneVoted())
			g_SecondsLeft = 0;
	}
	return 0;
}

bool EveryoneVoted()
{
	int humans = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i))
		{
			humans++;
			if (g_Vote[i] == -1)
				return false;
		}
	}
	return humans > 0;
}

// ----------------------------------------------------------------------------
// Live tally (KeyHintText: the box on the right side of the screen in CS:S)
// ----------------------------------------------------------------------------
public Action Timer_Tick(Handle timer)
{
	if (!g_Running)
	{
		g_TickTimer = null;
		return Plugin_Stop;
	}
	g_SecondsLeft--;
	if (g_SecondsLeft <= 0)
	{
		g_TickTimer = null;
		FinishVote();
		return Plugin_Stop;
	}
	ShowTally();
	return Plugin_Continue;
}

void CountVotes(int[] counts, int &total)
{
	total = 0;
	for (int i = 0; i < g_Choices.Length; i++)
		counts[i] = 0;
	for (int client = 1; client <= MaxClients; client++)
	{
		if (g_Vote[client] >= 0 && g_Vote[client] < g_Choices.Length && IsClientInGame(client))
		{
			counts[g_Vote[client]]++;
			total++;
		}
	}
}

void ShowTally(const char[] header = "")
{
	int counts[MAX_CHOICES], total;
	CountVotes(counts, total);

	// Order: most votes first, then menu order.
	int order[MAX_CHOICES];
	int n = g_Choices.Length;
	for (int i = 0; i < n; i++)
		order[i] = i;
	for (int i = 1; i < n; i++)
	{
		int v = order[i], j = i - 1;
		while (j >= 0 && counts[order[j]] < counts[v])
		{
			order[j + 1] = order[j];
			j--;
		}
		order[j + 1] = v;
	}

	char text[254], line[64], label[PLATFORM_MAX_PATH + 32];
	if (header[0])
		strcopy(text, sizeof(text), header);
	else
		Format(text, sizeof(text), "%s  (%ds)\n%d vote%s\n", g_RtvVote ? "ROCK THE VOTE" : "NEXT MAP VOTE",
			g_SecondsLeft, total, total == 1 ? "" : "s");
	for (int k = 0; k < n; k++)
	{
		int i = order[k];
		ChoiceLabel(i, label, sizeof(label));
		if (strlen(label) > 22)
		{
			label[21] = '.';
			label[22] = '\0';
		}
		Format(line, sizeof(line), "%d. %s  %d\n", i + 1 == 10 ? 0 : i + 1, label, counts[i]);
		if (strlen(text) + strlen(line) >= sizeof(text) - 1)
			break;
		StrCat(text, sizeof(text), line);
	}
	SendKeyHint(text);
}

void SendKeyHint(const char[] text)
{
	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsClientInGame(client) || IsFakeClient(client))
			continue;
		Handle msg = StartMessageOne("KeyHintText", client);
		if (msg == null)
			continue;
		BfWriteByte(msg, 1);
		BfWriteString(msg, text);
		EndMessage();
	}
}

// ----------------------------------------------------------------------------
// Result
// ----------------------------------------------------------------------------
void FinishVote()
{
	g_Running = false;
	g_Done = true;
	int counts[MAX_CHOICES], total;
	CountVotes(counts, total);

	int best = -1, bestCount = -1;
	int tied[MAX_CHOICES], nTied = 0;
	for (int i = 0; i < g_Choices.Length; i++)
	{
		if (counts[i] > bestCount)
		{
			bestCount = counts[i];
			nTied = 0;
		}
		if (counts[i] == bestCount)
			tied[nTied++] = i;
	}
	if (total == 0)
	{
		// Nobody voted: pick a random map (never "extend").
		nTied = 0;
		for (int i = 0; i < g_Choices.Length; i++)
		{
			char name[PLATFORM_MAX_PATH];
			g_Choices.GetString(i, name, sizeof(name));
			if (!StrEqual(name, EXTEND_KEY))
				tied[nTied++] = i;
		}
	}
	best = tied[GetRandomInt(0, nTied - 1)];

	char winner[PLATFORM_MAX_PATH], label[PLATFORM_MAX_PATH + 32], header[64];
	g_Choices.GetString(best, winner, sizeof(winner));
	ChoiceLabel(best, label, sizeof(label));
	Format(header, sizeof(header), "VOTE OVER: %s\n%d vote%s\n", label, total, total == 1 ? "" : "s");
	ShowTally(header);

	if (StrEqual(winner, EXTEND_KEY))
	{
		g_Extends++;
		g_Done = false;   // vote again near the new end
		g_cvTimelimit.IntValue = g_cvTimelimit.IntValue + g_cvExtendMins.IntValue;
		PrintToChatAll("[JB] The map was extended by %d minutes (%d of %d votes).", g_cvExtendMins.IntValue, counts[best], total);
		LogMessage("Map vote result: extend (%d/%d votes)", counts[best], total);
	}
	else
	{
		SetNextMap(winner);
		if (total == 0)
			PrintToChatAll("[JB] Nobody voted, so the next map is %s (random pick).", winner);
		else
			PrintToChatAll("[JB] Next map: %s (%d of %d votes%s).", winner, counts[best], total, nTied > 1 ? ", won a tie" : "");
		LogMessage("Map vote result: %s (%d/%d votes, tied %d)", winner, counts[best], total, nTied);
		if (g_RtvVote)
			ScheduleChange(winner);
	}
	g_Nominated.Clear();
	g_NomOwner.Clear();
	CreateTimer(8.0, Timer_ClearHint, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ClearHint(Handle timer)
{
	if (!g_Running)
		SendKeyHint("");
	return Plugin_Stop;
}

void CancelMapVote()
{
	if (!g_Running)
		return;
	g_Running = false;
	delete g_TickTimer;   // so a vote restarted right away does not tick twice
	g_VoteId++;   // stale menus are ignored from now on
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i))
			CancelClientMenu(i);
	}
	SendKeyHint("");
	PrintToChatAll("[JB] The map vote was cancelled.");
	if (g_RtvVote)
	{
		// Let the players rock the vote again later on this map.
		g_RtvVote = false;
		g_RtvPassed = false;
	}
}

// ----------------------------------------------------------------------------
// Rock the vote
// ----------------------------------------------------------------------------
bool CountsForRtv(int client)
{
	return IsClientInGame(client) && (!IsFakeClient(client) || g_cvBotsVote.BoolValue);
}

// have = players who typed !rtv, need = how many it takes (more than jb_rtv_ratio of them).
int RtvCounts(int &need)
{
	int players = 0, have = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!CountsForRtv(i))
			continue;
		players++;
		if (g_Rtv[i])
			have++;
	}
	need = RoundToFloor(players * g_cvRtvRatio.FloatValue) + 1;
	if (need > players)
		need = players;
	if (need < 1)
		need = 1;
	return have;
}

public Action Cmd_Rtv(int client, int args)
{
	if (client == 0)
	{
		ReplyToCommand(client, "[JB] Rock the vote is for players in the game.");
		return Plugin_Handled;
	}
	TryRtv(client);
	return Plugin_Handled;
}

public void OnClientSayCommand_Post(int client, const char[] command, const char[] sArgs)
{
	// Plain "rtv" in chat works too (!rtv and /rtv come in through sm_rtv).
	if (client > 0 && (StrEqual(sArgs, "rtv", false) || StrEqual(sArgs, "rockthevote", false)))
		TryRtv(client);
}

void TryRtv(int client)
{
	if (!g_cvRtv.BoolValue)
	{
		PrintToChat(client, "[JB] Rock the vote is turned off on this server.");
		return;
	}
	if (g_ChangePending)
	{
		PrintToChat(client, "[JB] The map changes to %s at the end of this round.", g_ChangeTo);
		return;
	}
	if (g_Running)
	{
		PrintToChat(client, "[JB] A map vote is open right now. Type !revote to see it again.");
		return;
	}
	if (g_RtvPassed)
	{
		PrintToChat(client, "[JB] Rock the vote already happened on this map.");
		return;
	}
	int wait = RoundToCeil(g_cvRtvDelay.FloatValue - (GetEngineTime() - g_MapStartTime));
	if (wait > 0)
	{
		PrintToChat(client, "[JB] Give the map a chance: rock the vote opens in %d:%02d.", wait / 60, wait % 60);
		return;
	}
	int need;
	if (g_Rtv[client])
	{
		int have = RtvCounts(need);
		PrintToChat(client, "[JB] You already asked for a new map (%d of %d needed).", have, need);
		return;
	}
	g_Rtv[client] = true;
	int have = RtvCounts(need);
	LogMessage("%L rocked the vote (%d/%d)", client, have, need);
	if (have < need)
	{
		PrintToChatAll("[JB] %N wants a new map. %d of %d needed, type !rtv to join.", client, have, need);
		ShowRtvHint(have, need);
	}
	CheckRtv();
}

void ShowRtvHint(int have, int need)
{
	char text[128];
	Format(text, sizeof(text), "ROCK THE VOTE\n%d of %d want a new map\nType !rtv to join", have, need);
	SendKeyHint(text);
	g_HintSerial++;
	CreateTimer(6.0, Timer_ClearRtvHint, g_HintSerial, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ClearRtvHint(Handle timer, int serial)
{
	if (serial == g_HintSerial && !g_Running)
		SendKeyHint("");
	return Plugin_Stop;
}

void CheckRtv()
{
	if (!g_cvRtv.BoolValue || g_RtvPassed || g_Running || g_ChangePending)
		return;
	int need;
	int have = RtvCounts(need);
	if (have == 0 || have < need)
		return;

	g_RtvPassed = true;
	g_HintSerial++;   // the progress hint must not clear the vote box
	for (int i = 1; i <= MaxClients; i++)
		g_Rtv[i] = false;
	LogMessage("Rock the vote passed (%d/%d)", have, need);

	if (g_Done)
	{
		// The end-of-map vote already picked the next map: just go there.
		char next[PLATFORM_MAX_PATH];
		if (GetNextMap(next, sizeof(next)) && IsMapValid(next))
		{
			PrintToChatAll("[JB] Rock the vote passed (%d of %d)! The vote already picked %s.", have, need, next);
			ScheduleChange(next);
			return;
		}
	}
	PrintToChatAll("[JB] Rock the vote passed (%d of %d)! Pick the new map.", have, need);
	g_RtvVote = true;
	g_Done = false;
	StartVote();
	if (!g_Running)
	{
		// Not enough maps for a vote: allow another try later.
		g_RtvVote = false;
		g_RtvPassed = false;
	}
}

void ScheduleChange(const char[] map)
{
	strcopy(g_ChangeTo, sizeof(g_ChangeTo), map);
	SetNextMap(map);
	g_ChangePending = true;
	if (!g_RoundLive)
	{
		PrintToChatAll("[JB] Changing to %s in 5 seconds.", map);
		CreateTimer(5.0, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);
		return;
	}
	PrintToChatAll("[JB] Changing to %s at the end of this round.", map);
	g_WaitTimer = CreateTimer(g_cvRtvWaitMax.FloatValue, Timer_WaitMax, _, TIMER_FLAG_NO_MAPCHANGE);
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	g_RoundLive = true;
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	g_RoundLive = false;
	if (g_ChangePending)
	{
		delete g_WaitTimer;
		PrintToChatAll("[JB] Loading %s...", g_ChangeTo);
		CreateTimer(3.0, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);   // let players see who won the round
	}
}

public Action Timer_WaitMax(Handle timer)
{
	g_WaitTimer = null;
	if (g_ChangePending)
	{
		PrintToChatAll("[JB] The round is taking too long. Loading %s...", g_ChangeTo);
		CreateTimer(3.0, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);
	}
	return Plugin_Stop;
}

public Action Timer_ChangeMap(Handle timer)
{
	if (g_ChangePending)
	{
		g_ChangePending = false;   // round end and the time cap can both fire: change once
		LogMessage("Rock the vote: changing to %s", g_ChangeTo);
		ForceChangeLevel(g_ChangeTo, "Rock the vote");
	}
	return Plugin_Stop;
}

public Action Cmd_RtvTest(int args)
{
	char arg[16];
	GetCmdArg(1, arg, sizeof(arg));
	int client = GetClientOfUserId(StringToInt(arg));
	if (client == 0)
	{
		PrintToServer("jb_rtv_test: no player with userid %s", arg);
		return Plugin_Handled;
	}
	if (IsFakeClient(client) && !g_cvBotsVote.BoolValue)
	{
		PrintToServer("jb_rtv_test: set jb_mapvote_bots_vote 1 so bots count for rock the vote");
		return Plugin_Handled;
	}
	TryRtv(client);
	return Plugin_Handled;
}

// ----------------------------------------------------------------------------
// Commands
// ----------------------------------------------------------------------------
public Action Cmd_Nominate(int client, int args)
{
	if (client == 0)
	{
		ReplyToCommand(client, "[JB] Nominate from in-game.");
		return Plugin_Handled;
	}
	if (g_Running || g_Done)
	{
		ReplyToCommand(client, "[JB] The next map vote already happened.");
		return Plugin_Handled;
	}
	if (args >= 1)
	{
		char query[PLATFORM_MAX_PATH], map[PLATFORM_MAX_PATH], found[PLATFORM_MAX_PATH];
		GetCmdArg(1, query, sizeof(query));
		int matches = 0;
		for (int i = 0; i < g_Pool.Length; i++)
		{
			g_Pool.GetString(i, map, sizeof(map));
			if (StrEqual(map, query, false))
			{
				strcopy(found, sizeof(found), map);
				matches = 1;
				break;
			}
			if (StrContains(map, query, false) != -1)
			{
				strcopy(found, sizeof(found), map);
				matches++;
			}
		}
		if (matches == 1)
		{
			Nominate(client, found);
			return Plugin_Handled;
		}
		if (matches > 1)
			ReplyToCommand(client, "[JB] %d maps match \"%s\". Pick one from the menu.", matches, query);
		else
			ReplyToCommand(client, "[JB] No map matches \"%s\".", query);
	}
	ShowNominateMenu(client);
	return Plugin_Handled;
}

void ShowNominateMenu(int client)
{
	Menu menu = new Menu(NominateMenuHandler);
	menu.SetTitle("Nominate a map (%d maps):", g_Pool.Length);
	char map[PLATFORM_MAX_PATH], current[PLATFORM_MAX_PATH];
	GetCurrentMap(current, sizeof(current));
	for (int i = 0; i < g_Pool.Length; i++)
	{
		g_Pool.GetString(i, map, sizeof(map));
		if (StrEqual(map, current, false))
			continue;
		bool taken = g_Nominated.FindString(map) != -1;
		menu.AddItem(map, map, taken ? ITEMDRAW_DISABLED : ITEMDRAW_DEFAULT);
	}
	menu.Display(client, 30);
}

public int NominateMenuHandler(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Select)
	{
		char map[PLATFORM_MAX_PATH];
		menu.GetItem(item, map, sizeof(map));
		Nominate(client, map);
	}
	return 0;
}

void Nominate(int client, const char[] map)
{
	char current[PLATFORM_MAX_PATH];
	GetCurrentMap(current, sizeof(current));
	if (StrEqual(map, current, false))
	{
		PrintToChat(client, "[JB] That is the current map.");
		return;
	}
	if (g_Nominated.FindString(map) != -1)
	{
		PrintToChat(client, "[JB] %s is already nominated.", map);
		return;
	}
	int userid = GetClientUserId(client);
	int mine = g_NomOwner.FindValue(userid);
	if (mine != -1)
	{
		g_Nominated.Erase(mine);   // one nomination per player: replace the old one
		g_NomOwner.Erase(mine);
	}
	if (g_Nominated.Length >= g_cvMaps.IntValue)
	{
		PrintToChat(client, "[JB] All %d nomination slots are taken.", g_cvMaps.IntValue);
		return;
	}
	g_Nominated.PushString(map);
	g_NomOwner.Push(userid);
	PrintToChatAll("[JB] %N nominated %s.", client, map);
}

public Action Cmd_Revote(int client, int args)
{
	if (client == 0)
		return Plugin_Handled;
	if (!g_Running)
	{
		ReplyToCommand(client, "[JB] There is no map vote right now.");
		return Plugin_Handled;
	}
	ShowVoteMenu(client);
	return Plugin_Handled;
}

public Action Cmd_StartVote(int client, int args)
{
	if (g_Running)
	{
		ReplyToCommand(client, "[JB] A map vote is already running.");
		return Plugin_Handled;
	}
	g_Done = false;
	StartVote();
	if (g_Running)
		ReplyToCommand(client, "[JB] Map vote started with %d choices.", g_Choices.Length);
	return Plugin_Handled;
}

public Action Cmd_CancelVote(int client, int args)
{
	if (!g_Running)
		ReplyToCommand(client, "[JB] No map vote is running.");
	else
		CancelMapVote();
	return Plugin_Handled;
}

public Action Cmd_Status(int args)
{
	int counts[MAX_CHOICES], total;
	CountVotes(counts, total);
	char next[PLATFORM_MAX_PATH], label[PLATFORM_MAX_PATH + 32];
	GetNextMap(next, sizeof(next));
	int need;
	int have = RtvCounts(need);
	PrintToServer("jb_mapvote running=%d done=%d seconds_left=%d votes=%d pool=%d nominated=%d nextmap=%s",
		g_Running, g_Done, g_Running ? g_SecondsLeft : 0, total, g_Pool.Length, g_Nominated.Length, next);
	PrintToServer("jb_rtv have=%d need=%d passed=%d rtv_vote=%d change_pending=%d change_to=%s round_live=%d",
		have, need, g_RtvPassed, g_RtvVote, g_ChangePending, g_ChangePending ? g_ChangeTo : "-", g_RoundLive);
	for (int i = 0; i < g_Choices.Length; i++)
	{
		ChoiceLabel(i, label, sizeof(label));
		PrintToServer("choice %d %s %d", i + 1, label, counts[i]);
	}
	return Plugin_Handled;
}
