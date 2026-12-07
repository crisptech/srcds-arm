/**
 * JB Last Guard: when only one guard (CT) is left alive, the round turns into a fight to the finish.
 *
 *  - Every living prisoner becomes a rebel (through SM_Hosties, so killing them is never a freekill).
 *  - The last guard gets a small boost: a little extra health and speed, nothing overpowered.
 *  - Adrenaline rush: for the first seconds the guard is faster still (easing back to the normal
 *    boost at the end), hears their own heartbeat that slows down as the rush wears off, sees
 *    the screen pulse red on every beat, and catches their breath when it is over.
 *  - Everyone sees it: a short red flash, an alarm, a "LAST GUARD" title and a chat line.
 *
 * It only starts when the round had at least jb_lastguard_min_cts guards alive at some point (a
 * one-guard round is not a "last guard" round) and at least jb_lastguard_min_ts prisoners are
 * alive (with one prisoner left, SM_Hosties' last request takes over). Once per round.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <cstrike>
#include <sdktools>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.0.0"
#define TAG "\x07FF6B3D[Last Guard]\x01"
#define HL "\x07FFD966"
#define SND_LASTGUARD "ambient/alarms/klaxon1.wav"
#define SND_HEARTBEAT "player/heartbeat1.wav"   // one beat, 0.72 s (HL2 content, no download)
#define SND_BREATH "player/breathe1.wav"        // 7.2 s of heavy breathing
#define HUD_CHANNEL 4
#define RUSH_TICK 0.1
#define RUSH_EASE 3.0                           // seconds at the end of the rush to ease the speed down
#define BEAT_FIRST 0.6                          // seconds between beats at the start (100 per minute)
#define BEAT_LAST 1.0                           // ... and at the end (60 per minute)

public Plugin myinfo =
{
	name = "JB Last Guard",
	author = "Pure Tech",
	description = "Last guard alive: every prisoner rebels, the guard gets a small boost",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

// SM_Hosties (optional: without it the prisoners are only told, not marked)
native int ChangeRebelStatus(int client, int status);
native bool IsClientRebel(int client);

ConVar g_CvEnable;
ConVar g_CvMinCTs;
ConVar g_CvMinTs;
ConVar g_CvHealth;
ConVar g_CvMaxHealth;
ConVar g_CvSpeed;
ConVar g_CvEffects;
ConVar g_CvRushTime;
ConVar g_CvRushSpeed;

Handle g_RushTimer;
float g_RushStart;
float g_NextBeat;
int g_Beats;                     // heartbeats this rush, for the status command

bool g_RoundLive;
bool g_Triggered;
int g_MaxCTsAlive;
int g_LastGuard;                 // userid of this round's last guard, 0 = none
bool g_Boosted[MAXPLAYERS + 1];
bool g_CheckQueued;
int g_HudSupported = -1;
int g_Triggers;                  // since map start, for the status command

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	MarkNativeAsOptional("ChangeRebelStatus");
	MarkNativeAsOptional("IsClientRebel");
	return APLRes_Success;
}

public void OnPluginStart()
{
	g_CvEnable = CreateConVar("jb_lastguard_enable", "1", "Turn on the last-guard rule", _, true, 0.0, true, 1.0);
	g_CvMinCTs = CreateConVar("jb_lastguard_min_cts", "2", "Guards that must have been alive this round before the rule can start", _, true, 2.0, true, 32.0);
	g_CvMinTs = CreateConVar("jb_lastguard_min_ts", "2", "Living prisoners needed for the rule to start (with 1 left, the last request takes over)", _, true, 1.0, true, 32.0);
	g_CvHealth = CreateConVar("jb_lastguard_health", "25", "Extra health for the last guard", _, true, 0.0, true, 100.0);
	g_CvMaxHealth = CreateConVar("jb_lastguard_max_health", "125", "The extra health never takes the last guard above this", _, true, 1.0, true, 500.0);
	g_CvSpeed = CreateConVar("jb_lastguard_speed", "1.08", "Speed multiplier for the last guard (1.0 = normal)", _, true, 1.0, true, 1.5);
	g_CvEffects = CreateConVar("jb_lastguard_effects", "1", "Red flash, alarm and title when the rule starts", _, true, 0.0, true, 1.0);
	g_CvRushTime = CreateConVar("jb_lastguard_rush_time", "12", "Seconds of adrenaline rush for the last guard (0 = no rush)", _, true, 0.0, true, 30.0);
	g_CvRushSpeed = CreateConVar("jb_lastguard_rush_speed", "1.20", "Speed multiplier during the rush; it eases back to jb_lastguard_speed in the last 3 seconds", _, true, 1.0, true, 1.5);
	AutoExecConfig(true, "jb_lastguard");

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("round_end", Event_RoundEnd, EventHookMode_PostNoCopy);
	HookEvent("player_death", Event_Changed, EventHookMode_PostNoCopy);
	HookEvent("player_team", Event_Changed, EventHookMode_PostNoCopy);
	HookEvent("player_spawn", Event_PlayerSpawn);

	RegServerCmd("jb_lastguard_status", Cmd_Status, "Last-guard state, counts and the boost");

	// Late load: treat the current round as live.
	g_RoundLive = true;
}

public void OnMapStart()
{
	PrecacheSound(SND_LASTGUARD);
	PrecacheSound(SND_HEARTBEAT);
	PrecacheSound(SND_BREATH);
	g_Triggers = 0;
	g_RushTimer = null;   // map change killed it (TIMER_FLAG_NO_MAPCHANGE)
	ResetRound();
}

public void OnClientDisconnect_Post(int client)
{
	g_Boosted[client] = false;
	QueueCheck();
}

void ResetRound()
{
	delete g_RushTimer;
	g_Triggered = false;
	g_MaxCTsAlive = 0;
	g_LastGuard = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (g_Boosted[i] && IsClientInGame(i))
			RemoveBoost(i);
		g_Boosted[i] = false;
	}
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	ResetRound();
	g_RoundLive = true;
	QueueCheck();
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	g_RoundLive = false;
	delete g_RushTimer;   // no heartbeat over the round-end screen
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client > 0 && g_Boosted[client])
		RemoveBoost(client);
	QueueCheck();
}

public void Event_Changed(Event event, const char[] name, bool dontBroadcast)
{
	QueueCheck();
}

// Deaths and team changes are counted one frame later, when the game has updated alive states.
void QueueCheck()
{
	if (g_CheckQueued)
		return;
	g_CheckQueued = true;
	RequestFrame(Frame_Check);
}

public void Frame_Check(any data)
{
	g_CheckQueued = false;
	Check();
}

void CountAlive(int &cts, int &ts, int &lastCT)
{
	cts = 0;
	ts = 0;
	lastCT = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || !IsPlayerAlive(i))
			continue;
		int team = GetClientTeam(i);
		if (team == CS_TEAM_CT)
		{
			cts++;
			lastCT = i;
		}
		else if (team == CS_TEAM_T)
			ts++;
	}
}

void Check()
{
	if (!g_RoundLive || !g_CvEnable.BoolValue)
		return;

	int cts, ts, lastCT;
	CountAlive(cts, ts, lastCT);
	if (cts > g_MaxCTsAlive)
		g_MaxCTsAlive = cts;

	if (g_Triggered || cts != 1 || g_MaxCTsAlive < g_CvMinCTs.IntValue || ts < g_CvMinTs.IntValue)
		return;

	Trigger(lastCT, ts);
}

void Trigger(int guard, int ts)
{
	g_Triggered = true;
	g_Triggers++;
	g_LastGuard = GetClientUserId(guard);

	// Every living prisoner becomes a rebel.
	int marked = 0;
	bool hosties = GetFeatureStatus(FeatureType_Native, "ChangeRebelStatus") == FeatureStatus_Available;
	if (hosties)
	{
		for (int i = 1; i <= MaxClients; i++)
		{
			if (IsClientInGame(i) && IsPlayerAlive(i) && GetClientTeam(i) == CS_TEAM_T)
			{
				ChangeRebelStatus(i, 1);
				marked++;
			}
		}
	}

	// The small boost.
	int bonus = g_CvHealth.IntValue;
	int health = GetClientHealth(guard);
	int capped = health + bonus;
	if (capped > g_CvMaxHealth.IntValue)
		capped = health > g_CvMaxHealth.IntValue ? health : g_CvMaxHealth.IntValue;
	if (capped != health)
		SetEntityHealth(guard, capped);
	float speed = g_CvSpeed.FloatValue;
	float rushTime = g_CvRushTime.FloatValue;
	float rushSpeed = g_CvRushSpeed.FloatValue;
	bool rush = rushTime > 0.0 && rushSpeed > 1.0;
	float startSpeed = rush ? rushSpeed : speed;
	if (startSpeed > 1.0)
	{
		SetEntPropFloat(guard, Prop_Data, "m_flLaggedMovementValue", startSpeed);
		g_Boosted[guard] = true;
	}
	if (rush)
	{
		g_RushStart = GetGameTime();
		g_NextBeat = g_RushStart;
		g_Beats = 0;
		delete g_RushTimer;
		g_RushTimer = CreateTimer(RUSH_TICK, Timer_Rush, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
	}

	if (g_CvEffects.BoolValue)
	{
		ScreenFlashAll(255, 50, 30, 70, 0.9);
		EmitSoundToAll(SND_LASTGUARD, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.45);
		SetHudTextParams(-1.0, 0.22, 4.0, 255, 90, 60, 255, 1, 0.3, 0.15, 0.8);
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!IsClientInGame(i) || IsFakeClient(i))
				continue;
			int shown;
			if (i == guard && rush)
				shown = ShowHudText(i, HUD_CHANNEL, "ADRENALINE\nYou are the last guard\nEvery prisoner is a rebel");
			else
				shown = ShowHudText(i, HUD_CHANNEL, "LAST GUARD\n%N\nEvery prisoner is a rebel", guard);
			g_HudSupported = shown == -1 ? 0 : 1;
		}
	}

	PrintToChatAll("%s %s%N\x01 is the last guard. Every prisoner is now a rebel: orders are over, fight to the finish.", TAG, HL, guard);
	int gained = capped - health;
	char boost[128];
	if (gained > 0)
		Format(boost, sizeof(boost), "%s+%d health\x01", HL, gained);
	if (rush)
		Format(boost, sizeof(boost), "%s%s%sadrenaline: %d%% faster for %d seconds\x01, then %d%%", boost, boost[0] ? ", " : "", HL,
			RoundToNearest((rushSpeed - 1.0) * 100.0), RoundToNearest(rushTime), RoundToNearest((speed - 1.0) * 100.0));
	else if (speed > 1.0)
		Format(boost, sizeof(boost), "%s%s%s%d%% faster\x01", boost, boost[0] ? " and " : "", HL, RoundToNearest((speed - 1.0) * 100.0));
	if (boost[0])
		PrintToChat(guard, "%s You are the last guard: %s. Every prisoner can attack you now.", TAG, boost);
	else
		PrintToChat(guard, "%s You are the last guard. Every prisoner can attack you now.", TAG);

	LogMessage("Last guard: %L, %d prisoners alive, %d marked rebel, health %d -> %d, speed %.2f, rush %.2f for %.0f s",
		guard, ts, marked, health, capped, speed, rush ? rushSpeed : 1.0, rush ? rushTime : 0.0);
}

// Adrenaline rush: speed eases from the rush speed back to the steady boost, and a heartbeat
// (with a red pulse) slows down from 100 to 60 beats a minute. Only the last guard hears and sees it.
public Action Timer_Rush(Handle timer)
{
	int guard = GetClientOfUserId(g_LastGuard);
	if (guard == 0 || !IsClientInGame(guard) || !IsPlayerAlive(guard) || !g_RoundLive)
	{
		g_RushTimer = null;
		return Plugin_Stop;
	}
	float now = GetGameTime();
	float t = now - g_RushStart;
	float length = g_CvRushTime.FloatValue;
	float steady = g_CvSpeed.FloatValue;

	if (t >= length)
	{
		if (steady > 1.0)
			SetEntPropFloat(guard, Prop_Data, "m_flLaggedMovementValue", steady);
		else
			RemoveBoost(guard);
		if (g_CvEffects.BoolValue && !IsFakeClient(guard))
		{
			EmitSoundToClient(guard, SND_BREATH, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.6);
			PrintHintText(guard, "The adrenaline wears off. Catch your breath.");
		}
		g_RushTimer = null;
		return Plugin_Stop;
	}

	// Speed: full rush speed, then a straight line down to the steady boost in the last seconds.
	float rush = g_CvRushSpeed.FloatValue;
	float ease = length < RUSH_EASE ? length : RUSH_EASE;
	float k = (t - (length - ease)) / ease;
	if (k < 0.0)
		k = 0.0;
	float speed = rush + (steady - rush) * k;
	if (speed < 1.0)
		speed = 1.0;
	SetEntPropFloat(guard, Prop_Data, "m_flLaggedMovementValue", speed);

	if (now >= g_NextBeat)
	{
		float p = t / length;   // 0 at the start, 1 at the end
		g_Beats++;
		g_NextBeat = now + BEAT_FIRST + (BEAT_LAST - BEAT_FIRST) * p;
		if (g_CvEffects.BoolValue && !IsFakeClient(guard))
		{
			EmitSoundToClient(guard, SND_HEARTBEAT, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 1.0 - 0.4 * p);
			ScreenPulse(guard, 255, 20, 20, RoundToNearest(70.0 - 45.0 * p), 0.35);
		}
	}
	return Plugin_Continue;
}

void ScreenPulse(int client, int r, int g, int b, int alpha, float seconds)
{
	Handle msg = StartMessageOne("Fade", client);
	if (msg == null)
		return;
	BfWriteShort(msg, RoundToNearest(seconds * 512.0));
	BfWriteShort(msg, 0);
	BfWriteShort(msg, 0x0001);     // FFADE_IN: starts colored, fades to clear
	BfWriteByte(msg, r);
	BfWriteByte(msg, g);
	BfWriteByte(msg, b);
	BfWriteByte(msg, alpha);
	EndMessage();
}

void RemoveBoost(int client)
{
	if (IsPlayerAlive(client) || GetEntPropFloat(client, Prop_Data, "m_flLaggedMovementValue") != 1.0)
		SetEntPropFloat(client, Prop_Data, "m_flLaggedMovementValue", 1.0);
	g_Boosted[client] = false;
}

void ScreenFlashAll(int r, int g, int b, int alpha, float seconds)
{
	int duration = RoundToNearest(seconds * 512.0);   // the Fade message counts in 1/512 s
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || IsFakeClient(i))
			continue;
		Handle msg = StartMessageOne("Fade", i);
		if (msg == null)
			continue;
		BfWriteShort(msg, duration);
		BfWriteShort(msg, 0);          // hold time
		BfWriteShort(msg, 0x0001);     // FFADE_IN: starts colored, fades to clear
		BfWriteByte(msg, r);
		BfWriteByte(msg, g);
		BfWriteByte(msg, b);
		BfWriteByte(msg, alpha);
		EndMessage();
	}
}

public Action Cmd_Status(int args)
{
	int cts, ts, lastCT;
	CountAlive(cts, ts, lastCT);
	bool hosties = GetFeatureStatus(FeatureType_Native, "IsClientRebel") == FeatureStatus_Available;
	PrintToServer("jb_lastguard enable=%d round_live=%d triggered=%d triggers_this_map=%d alive_ct=%d alive_t=%d max_ct=%d hosties=%s sound=%s hudmsg=%s",
		g_CvEnable.BoolValue, g_RoundLive, g_Triggered, g_Triggers, cts, ts, g_MaxCTsAlive,
		hosties ? "yes" : "no", FileExists("sound/" ... SND_LASTGUARD, true) ? "found" : "MISSING",
		g_HudSupported == -1 ? "unknown" : (g_HudSupported ? "yes" : "no"));
	PrintToServer("  rush running=%d t=%.1f beats=%d heartbeat=%s breath=%s", g_RushTimer != null,
		g_RushTimer != null ? GetGameTime() - g_RushStart : 0.0, g_Beats,
		FileExists("sound/" ... SND_HEARTBEAT, true) ? "found" : "MISSING", FileExists("sound/" ... SND_BREATH, true) ? "found" : "MISSING");

	int guard = GetClientOfUserId(g_LastGuard);
	if (guard > 0 && IsClientInGame(guard))
		PrintToServer("  last guard: %N alive=%d health=%d speed=%.2f", guard, IsPlayerAlive(guard),
			IsPlayerAlive(guard) ? GetClientHealth(guard) : 0, GetEntPropFloat(guard, Prop_Data, "m_flLaggedMovementValue"));

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || !IsPlayerAlive(i))
			continue;
		if (GetClientTeam(i) == CS_TEAM_T)
			PrintToServer("  prisoner: %N rebel=%s", i, hosties ? (IsClientRebel(i) ? "yes" : "no") : "?");
		else if (GetClientTeam(i) == CS_TEAM_CT)
			PrintToServer("  guard: %N health=%d speed=%.2f", i, GetClientHealth(i), GetEntPropFloat(i, Prop_Data, "m_flLaggedMovementValue"));
	}
	return Plugin_Handled;
}
