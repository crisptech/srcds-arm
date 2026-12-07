/**
 * JB Warden: one guard becomes the warden and gets the warden laser.
 *
 *  - !w        claim warden (alive guard, nobody else is warden)
 *  - !uw       give up warden
 *  - !laser    laser menu (warden; the deputy gets the pointer only)
 *  - sm_rw     admin: remove the warden
 *  - sm_sw     admin: make a guard the warden (sm_sw <name>)
 *
 * The laser lives in jb_warden/laser.sp; the warden's look and entrance in jb_warden/presence.sp.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <cstrike>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.1.0"
#define TAG "\x07FFB000[Warden]\x01"

public Plugin myinfo =
{
	name = "JB Warden",
	author = "Pure Tech",
	description = "Warden for jailbreak, with a warden laser, painting, circles and a proper entrance",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

int g_Warden;   // client index, 0 = nobody
GlobalForward g_FwdWardenSet;

#include "jb_warden/laser.sp"
#include "jb_warden/presence.sp"

// For other plugins (stats): int JB_GetWarden() and forward void JB_OnWardenSet(int client).
public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	CreateNative("JB_GetWarden", Native_GetWarden);
	g_FwdWardenSet = new GlobalForward("JB_OnWardenSet", ET_Ignore, Param_Cell);
	RegPluginLibrary("jb_warden");
	return APLRes_Success;
}

public any Native_GetWarden(Handle plugin, int numParams)
{
	return g_Warden;
}

public void OnPluginStart()
{
	CreateConVar("jb_warden_version", PLUGIN_VERSION, "JB Warden version", FCVAR_NOTIFY | FCVAR_DONTRECORD);

	RegConsoleCmd("sm_w", Cmd_Warden, "Become the warden");
	RegConsoleCmd("sm_warden", Cmd_Warden, "Become the warden");
	RegConsoleCmd("sm_uw", Cmd_Unwarden, "Stop being the warden");
	RegConsoleCmd("sm_unwarden", Cmd_Unwarden, "Stop being the warden");
	RegAdminCmd("sm_rw", Cmd_RemoveWarden, ADMFLAG_GENERIC, "Remove the current warden");
	RegAdminCmd("sm_sw", Cmd_SetWarden, ADMFLAG_GENERIC, "Make a living guard the warden: sm_sw <name>");
	RegServerCmd("jb_warden_status", Cmd_Status, "Print warden and laser state");

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_team", Event_PlayerTeam);

	Laser_OnPluginStart();
	Presence_OnPluginStart();
	AutoExecConfig(true, "jb_warden");
}

public void OnPluginEnd()
{
	Laser_OnPluginEnd();   // do not leave pointer entities behind on unload
	Presence_OnPluginEnd();
}

public void OnMapStart()
{
	g_Warden = 0;
	Laser_OnMapStart();
	Presence_OnMapStart();
}

public void OnClientDisconnect(int client)
{
	if (client == g_Warden)
		LoseWarden("left the server");
	Laser_OnClientDisconnect(client);
}

// ----------------------------------------------------------------------------
// Warden
// ----------------------------------------------------------------------------
bool CanBeWarden(int client)
{
	return client > 0 && IsClientInGame(client) && IsPlayerAlive(client) && GetClientTeam(client) == CS_TEAM_CT;
}

void SetWarden(int client)
{
	g_Warden = client;
	Laser_OnWardenChanged();
	Presence_OnWardenSet(client);
	PrintToChatAll("%s \x07FFD966%N\x01 is the warden. Follow their orders.", TAG, client);
	PrintHintText(client, "You are the warden\nHold E to point the laser\nType !laser for paint, colors and circles");
	PrintToChat(client, "%s Hold \x07FFD966E\x01 to point the laser. Type \x07FFD966!laser\x01 for paint mode, colors and circles.", TAG);

	Call_StartForward(g_FwdWardenSet);
	Call_PushCell(client);
	Call_Finish();
}

void LoseWarden(const char[] why)
{
	if (g_Warden == 0)
		return;
	int old = g_Warden;
	g_Warden = 0;
	Laser_OnWardenChanged();
	Presence_OnWardenLost(true);
	if (IsClientInGame(old))
		PrintToChatAll("%s \x07FFD966%N\x01 %s. Orders stay for 15 seconds. A guard can type \x07FFD966!w\x01 to take over.", TAG, old, why);
	else
		PrintToChatAll("%s The warden %s. A guard can type \x07FFD966!w\x01 to take over.", TAG, why);
}

public Action Cmd_Warden(int client, int args)
{
	if (client == 0)
		return Plugin_Handled;
	if (g_Warden == client)
	{
		PrintToChat(client, "%s You are already the warden. Type \x07FFD966!laser\x01 for the laser menu.", TAG);
		return Plugin_Handled;
	}
	if (g_Warden != 0)
	{
		PrintToChat(client, "%s \x07FFD966%N\x01 is already the warden.", TAG, g_Warden);
		return Plugin_Handled;
	}
	if (!CanBeWarden(client))
	{
		PrintToChat(client, "%s Only a living guard can be the warden.", TAG);
		return Plugin_Handled;
	}
	SetWarden(client);
	return Plugin_Handled;
}

public Action Cmd_Unwarden(int client, int args)
{
	if (client != 0 && client == g_Warden)
		LoseWarden("stepped down");
	return Plugin_Handled;
}

public Action Cmd_RemoveWarden(int client, int args)
{
	if (g_Warden == 0)
		ReplyToCommand(client, "[Warden] Nobody is the warden.");
	else
		LoseWarden("was removed by an admin");
	return Plugin_Handled;
}

public Action Cmd_SetWarden(int client, int args)
{
	if (args < 1)
	{
		ReplyToCommand(client, "[Warden] Usage: sm_sw <name>");
		return Plugin_Handled;
	}
	char arg[MAX_NAME_LENGTH];
	GetCmdArg(1, arg, sizeof(arg));
	int target = FindTarget(client, arg, false, false);
	if (target == -1)
		return Plugin_Handled;
	if (!CanBeWarden(target))
	{
		ReplyToCommand(client, "[Warden] %N is not a living guard.", target);
		return Plugin_Handled;
	}
	if (g_Warden != 0)
		LoseWarden("was replaced by an admin");
	SetWarden(target);
	ReplyToCommand(client, "[Warden] %N is now the warden.", target);
	return Plugin_Handled;
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	g_Warden = 0;
	Presence_Clear();
	Laser_OnRoundStart();
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client != 0 && client == g_Warden)
		LoseWarden("died");
	Laser_OnPlayerGone(client);
}

public void Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client != 0 && client == g_Warden && event.GetInt("team") != CS_TEAM_CT)
		LoseWarden("left the guards");
	Laser_OnPlayerGone(client);
}

public Action Cmd_Status(int args)
{
	char warden[MAX_NAME_LENGTH] = "none";
	if (g_Warden != 0)
		GetClientName(g_Warden, warden, sizeof(warden));
	PrintToServer("jb_warden warden=%s", warden);
	Laser_PrintStatus();
	Presence_PrintStatus();
	return Plugin_Handled;
}
