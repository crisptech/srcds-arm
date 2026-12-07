/**
 * JB CT Ban: keeps players off the guards (CT) for a while or for good.
 *
 *  - sm_ctban <name> <minutes> [reason]   admin: CT ban a player (0 minutes = permanent)
 *  - sm_unctban <name|steamid64>          admin: lift a CT ban
 *  - sm_ctbans                            admin: list active CT bans in console
 *  - !ctbanned                            anyone: shows whether you are CT banned and for how long
 *
 * A CT banned player who tries to join the guards is put on the prisoners instead and told why
 * and for how long. Banning a guard moves them to the prisoners right away.
 * Bans are kept in addons/sourcemod/data/jb_ctbans.txt (by SteamID64) and survive restarts.
 * Other plugins (the report system) use the natives below.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <cstrike>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.0.0"
#define TAG "\x07FF5C5C[CT Ban]\x01"

public Plugin myinfo =
{
	name = "JB CT Ban",
	author = "Pure Tech",
	description = "Ban players from the guard team for a while or for good",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

KeyValues g_Bans;
char g_File[PLATFORM_MAX_PATH];

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	CreateNative("JB_CTBan", Native_CTBan);
	CreateNative("JB_IsCTBanned", Native_IsCTBanned);
	RegPluginLibrary("jb_ctban");
	return APLRes_Success;
}

public void OnPluginStart()
{
	CreateConVar("jb_ctban_version", PLUGIN_VERSION, "JB CT Ban version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	RegAdminCmd("sm_ctban", Cmd_CTBan, ADMFLAG_BAN, "CT ban a player: sm_ctban <name> <minutes, 0 = permanent> [reason]");
	RegAdminCmd("sm_unctban", Cmd_UnCTBan, ADMFLAG_UNBAN, "Lift a CT ban: sm_unctban <name|steamid64>");
	RegAdminCmd("sm_ctbans", Cmd_List, ADMFLAG_BAN, "List active CT bans");
	RegConsoleCmd("sm_ctbanned", Cmd_Mine, "Shows whether you are CT banned");
	RegServerCmd("jb_ctban_status", Cmd_Status, "Print the number of active CT bans");
	AddCommandListener(Listener_JoinTeam, "jointeam");
	HookEvent("player_team", Event_PlayerTeam);

	BuildPath(Path_SM, g_File, sizeof(g_File), "data/jb_ctbans.txt");
	g_Bans = new KeyValues("ctbans");
	g_Bans.ImportFromFile(g_File);
	PurgeExpired();
}

// ----------------------------------------------------------------------------
// Storage
// ----------------------------------------------------------------------------
// Key for a player: SteamID64, or "BOT_<name>" for bots so the server can be tested with bots.
bool PlayerKey(int client, char[] key, int len)
{
	if (IsFakeClient(client))
	{
		char name[MAX_NAME_LENGTH];
		GetClientName(client, name, sizeof(name));
		Format(key, len, "BOT_%s", name);
		return true;
	}
	return GetClientAuthId(client, AuthId_SteamID64, key, len, true);
}

void Save()
{
	g_Bans.Rewind();
	g_Bans.ExportToFile(g_File);
}

void PurgeExpired()
{
	int now = GetTime();
	bool changed = false;
	g_Bans.Rewind();
	if (g_Bans.GotoFirstSubKey())
	{
		for (;;)
		{
			int expires = g_Bans.GetNum("expires", 0);
			if (expires != 0 && expires <= now)
			{
				changed = true;
				if (g_Bans.DeleteThis() < 1)
					break;   // nothing after it
				continue;    // DeleteThis moved to the next key
			}
			if (!g_Bans.GotoNextKey())
				break;
		}
	}
	g_Bans.Rewind();
	if (changed)
		Save();
}

// Seconds left (or -1 = permanent, 0 = not banned).
int BanLeft(const char[] key, char[] reason = "", int reasonLen = 0)
{
	g_Bans.Rewind();
	if (!g_Bans.JumpToKey(key))
		return 0;
	int expires = g_Bans.GetNum("expires", 0);
	if (reasonLen > 0)
		g_Bans.GetString("reason", reason, reasonLen, "");
	g_Bans.Rewind();
	if (expires == 0)
		return -1;
	int left = expires - GetTime();
	return left > 0 ? left : 0;
}

void AddBan(const char[] key, const char[] name, int minutes, const char[] reason, const char[] admin)
{
	g_Bans.Rewind();
	g_Bans.JumpToKey(key, true);
	g_Bans.SetString("name", name);
	g_Bans.SetNum("expires", minutes > 0 ? GetTime() + minutes * 60 : 0);
	g_Bans.SetNum("created", GetTime());
	g_Bans.SetString("reason", reason);
	g_Bans.SetString("admin", admin);
	Save();
}

bool RemoveCTBan(const char[] key)
{
	g_Bans.Rewind();
	if (!g_Bans.JumpToKey(key))
		return false;
	g_Bans.DeleteThis();
	Save();
	return true;
}

void FormatLeft(int left, char[] out, int len)
{
	if (left < 0)
		strcopy(out, len, "permanently");
	else if (left >= 86400)
		Format(out, len, "for %d day(s) %d hour(s)", left / 86400, (left % 86400) / 3600);
	else if (left >= 3600)
		Format(out, len, "for %d hour(s) %d min", left / 3600, (left % 3600) / 60);
	else
		Format(out, len, "for %d min", left / 60 + 1);
}

int ClientBanLeft(int client, char[] reason = "", int reasonLen = 0)
{
	char key[64];
	if (!PlayerKey(client, key, sizeof(key)))
		return 0;
	int left = BanLeft(key, reason, reasonLen);
	if (left == 0)
		PurgeExpired();
	return left;
}

void TellBanned(int client, int left, const char[] reason)
{
	char when[64];
	FormatLeft(left, when, sizeof(when));
	if (reason[0])
		PrintToChat(client, "%s You are banned from the guards %s. Reason: %s", TAG, when, reason);
	else
		PrintToChat(client, "%s You are banned from the guards %s.", TAG, when);
}

// ----------------------------------------------------------------------------
// Enforcement
// ----------------------------------------------------------------------------
public Action Listener_JoinTeam(int client, const char[] command, int argc)
{
	if (client <= 0 || !IsClientInGame(client))
		return Plugin_Continue;
	char arg[8];
	GetCmdArg(1, arg, sizeof(arg));
	int team = StringToInt(arg);
	if (team != CS_TEAM_CT && team != 0)   // 0 = auto-assign, which may pick CT
		return Plugin_Continue;
	char reason[128];
	int left = ClientBanLeft(client, reason, sizeof(reason));
	if (left == 0)
		return Plugin_Continue;
	TellBanned(client, left, reason);
	if (GetClientTeam(client) != CS_TEAM_T)
		ChangeClientTeam(client, CS_TEAM_T);
	return Plugin_Handled;
}

// Catches every other way onto CT (forced moves, team balance, other plugins).
public void Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
	if (event.GetInt("team") != CS_TEAM_CT)
		return;
	int userid = event.GetInt("userid");
	int client = GetClientOfUserId(userid);
	if (client == 0 || ClientBanLeft(client) == 0)
		return;
	RequestFrame(Frame_MoveToT, userid);
}

public void Frame_MoveToT(int userid)
{
	int client = GetClientOfUserId(userid);
	if (client == 0 || !IsClientInGame(client) || GetClientTeam(client) != CS_TEAM_CT)
		return;
	char reason[128];
	int left = ClientBanLeft(client, reason, sizeof(reason));
	if (left == 0)
		return;
	ChangeClientTeam(client, CS_TEAM_T);
	TellBanned(client, left, reason);
}

public void OnClientPostAdminCheck(int client)
{
	char reason[128];
	int left = ClientBanLeft(client, reason, sizeof(reason));
	if (left != 0)
		CreateTimer(8.0, Timer_Remind, GetClientUserId(client));
}

public Action Timer_Remind(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client != 0)
	{
		char reason[128];
		int left = ClientBanLeft(client, reason, sizeof(reason));
		if (left != 0)
			TellBanned(client, left, reason);
	}
	return Plugin_Stop;
}

// ----------------------------------------------------------------------------
// Banning (shared by the commands and the natives)
// ----------------------------------------------------------------------------
void BanKey(const char[] key, const char[] name, int minutes, const char[] reason, const char[] admin)
{
	AddBan(key, name, minutes, reason, admin);
	char when[64];
	FormatLeft(minutes > 0 ? minutes * 60 : -1, when, sizeof(when));
	LogAction(-1, -1, "\"%s\" CT banned \"%s\" (%s) %s, reason \"%s\"", admin, name, key, when, reason);
	// Move them off the guards now if they are online.
	char k[64];
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && PlayerKey(i, k, sizeof(k)) && StrEqual(k, key))
		{
			if (GetClientTeam(i) == CS_TEAM_CT)
				ChangeClientTeam(i, CS_TEAM_T);
			TellBanned(i, minutes > 0 ? minutes * 60 : -1, reason);
		}
	}
	PrintToChatAll("%s \x07FFD966%s\x01 was banned from the guards %s.", TAG, name, when);
}

// native bool JB_CTBan(const char[] steamid64, const char[] name, int minutes, const char[] reason, const char[] admin)
public any Native_CTBan(Handle plugin, int numParams)
{
	char key[64], name[MAX_NAME_LENGTH], reason[128], admin[MAX_NAME_LENGTH];
	GetNativeString(1, key, sizeof(key));
	GetNativeString(2, name, sizeof(name));
	GetNativeString(4, reason, sizeof(reason));
	GetNativeString(5, admin, sizeof(admin));
	if (!key[0])
		return false;
	BanKey(key, name, GetNativeCell(3), reason, admin);
	return true;
}

// native int JB_IsCTBanned(int client)   seconds left, -1 permanent, 0 not banned
public any Native_IsCTBanned(Handle plugin, int numParams)
{
	int client = GetNativeCell(1);
	if (client < 1 || client > MaxClients || !IsClientInGame(client))
		return 0;
	return ClientBanLeft(client);
}

// ----------------------------------------------------------------------------
// Commands
// ----------------------------------------------------------------------------
public Action Cmd_CTBan(int client, int args)
{
	if (args < 2)
	{
		ReplyToCommand(client, "[CT Ban] Usage: sm_ctban <name> <minutes, 0 = permanent> [reason]");
		return Plugin_Handled;
	}
	char arg[MAX_NAME_LENGTH], mins[16], reason[128];
	GetCmdArg(1, arg, sizeof(arg));
	GetCmdArg(2, mins, sizeof(mins));
	int minutes = StringToInt(mins);
	if (minutes < 0 || (minutes == 0 && !StrEqual(mins, "0")))
	{
		ReplyToCommand(client, "[CT Ban] Minutes must be a number (0 = permanent).");
		return Plugin_Handled;
	}
	if (args >= 3)
	{
		char full[256];
		GetCmdArgString(full, sizeof(full));
		// reason = everything after the first two arguments
		int pos = BreakString(full, arg, sizeof(arg));
		if (pos != -1)
		{
			int pos2 = BreakString(full[pos], mins, sizeof(mins));
			if (pos2 != -1)
				strcopy(reason, sizeof(reason), full[pos + pos2]);
		}
	}
	int target = FindTarget(client, arg, false, false);
	if (target == -1)
		return Plugin_Handled;
	char key[64], name[MAX_NAME_LENGTH], admin[MAX_NAME_LENGTH] = "Console";
	if (!PlayerKey(target, key, sizeof(key)))
	{
		ReplyToCommand(client, "[CT Ban] %N has no Steam ID yet. Try again in a moment.", target);
		return Plugin_Handled;
	}
	GetClientName(target, name, sizeof(name));
	if (client > 0)
		GetClientName(client, admin, sizeof(admin));
	BanKey(key, name, minutes, reason, admin);
	return Plugin_Handled;
}

public Action Cmd_UnCTBan(int client, int args)
{
	if (args < 1)
	{
		ReplyToCommand(client, "[CT Ban] Usage: sm_unctban <name|steamid64>");
		return Plugin_Handled;
	}
	char arg[64], key[64];
	GetCmdArg(1, arg, sizeof(arg));
	strcopy(key, sizeof(key), arg);
	if (!RemoveCTBan(key))
	{
		int target = FindTarget(client, arg, false, false);
		if (target == -1 || !PlayerKey(target, key, sizeof(key)) || !RemoveCTBan(key))
		{
			ReplyToCommand(client, "[CT Ban] No CT ban found for %s.", arg);
			return Plugin_Handled;
		}
	}
	LogAction(client, -1, "\"%L\" lifted the CT ban on %s", client, key);
	ReplyToCommand(client, "[CT Ban] CT ban lifted (%s).", key);
	return Plugin_Handled;
}

public Action Cmd_List(int client, int args)
{
	PurgeExpired();
	int n = 0;
	char key[64], name[MAX_NAME_LENGTH], reason[128], when[64];
	g_Bans.Rewind();
	if (g_Bans.GotoFirstSubKey())
	{
		do
		{
			g_Bans.GetSectionName(key, sizeof(key));
			g_Bans.GetString("name", name, sizeof(name));
			g_Bans.GetString("reason", reason, sizeof(reason));
			int expires = g_Bans.GetNum("expires", 0);
			FormatLeft(expires == 0 ? -1 : expires - GetTime(), when, sizeof(when));
			ReplyToCommand(client, "%s  %s  %s  %s", key, name, when, reason);
			n++;
		} while (g_Bans.GotoNextKey());
	}
	g_Bans.Rewind();
	ReplyToCommand(client, "[CT Ban] %d active CT ban(s).", n);
	return Plugin_Handled;
}

public Action Cmd_Mine(int client, int args)
{
	if (client == 0)
		return Plugin_Handled;
	char reason[128];
	int left = ClientBanLeft(client, reason, sizeof(reason));
	if (left == 0)
		PrintToChat(client, "%s You are not banned from the guards.", TAG);
	else
		TellBanned(client, left, reason);
	return Plugin_Handled;
}

public Action Cmd_Status(int args)
{
	PurgeExpired();
	int n = 0;
	g_Bans.Rewind();
	if (g_Bans.GotoFirstSubKey())
	{
		do { n++; } while (g_Bans.GotoNextKey());
	}
	g_Bans.Rewind();
	PrintToServer("jb_ctban active=%d file=%s", n, g_File);
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && ClientBanLeft(i) != 0)
			PrintToServer("jb_ctban online_banned=%N team=%d alive=%d", i, GetClientTeam(i), IsPlayerAlive(i));
	}
	return Plugin_Handled;
}
