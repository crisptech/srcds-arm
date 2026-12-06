/**
 * JB Downloads: players download a custom map's extra files (materials, models, sounds that are not
 * packed into the .bsp) only for the map they are joining.
 *
 * The game sends the .bsp itself. Anything else the map uses must be in the download table, or
 * players see missing textures (purple checkerboard) and ERROR models. This plugin reads
 *   addons/sourcemod/configs/jb_downloads/<map>.txt
 * at map start (one file path per line, relative to cstrike/, // comments allowed) and adds only
 * that map's files. The lists are written by the map import step (windows/import-maps.ps1).
 *
 * Server: jb_downloads_status prints how many files the current map added.
 *
 * Part of srcds-arm. MIT License, Pure Tech.
 */
#include <sourcemod>
#include <sdktools>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "1.0.0"

public Plugin myinfo =
{
	name = "JB Downloads",
	author = "Pure Tech",
	description = "Per-map download lists: players only download what the current map needs",
	version = PLUGIN_VERSION,
	url = "https://github.com/crisptech/srcds-arm"
};

int g_Added, g_Missing;
char g_ListPath[PLATFORM_MAX_PATH];

public void OnPluginStart()
{
	CreateConVar("jb_downloads_version", PLUGIN_VERSION, "JB Downloads version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	RegServerCmd("jb_downloads_status", Cmd_Status, "Print how many extra files the current map sends");
}

public void OnMapStart()
{
	g_Added = 0;
	g_Missing = 0;
	char map[PLATFORM_MAX_PATH];
	GetCurrentMap(map, sizeof(map));
	BuildPath(Path_SM, g_ListPath, sizeof(g_ListPath), "configs/jb_downloads/%s.txt", map);
	File f = OpenFile(g_ListPath, "r");
	if (f == null)
		return;   // a stock map, or a custom map with everything packed into the .bsp

	char line[PLATFORM_MAX_PATH];
	while (f.ReadLine(line, sizeof(line)))
	{
		int comment = StrContains(line, "//");
		if (comment != -1)
			line[comment] = '\0';
		TrimString(line);
		if (!line[0])
			continue;
		if (!FileExists(line, true))
		{
			g_Missing++;
			LogError("%s: listed file not found on the server: %s", map, line);
			continue;
		}
		AddFileToDownloadsTable(line);
		g_Added++;
	}
	delete f;
	if (g_Added)
		LogMessage("%s: %d extra file(s) added to the download table", map, g_Added);
}

public Action Cmd_Status(int args)
{
	char map[PLATFORM_MAX_PATH];
	GetCurrentMap(map, sizeof(map));
	PrintToServer("jb_downloads map=%s added=%d missing=%d list=%s", map, g_Added, g_Missing,
		FileExists(g_ListPath) ? g_ListPath : "none");
	return Plugin_Handled;
}
