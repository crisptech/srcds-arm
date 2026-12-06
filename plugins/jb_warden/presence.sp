/**
 * Warden presence (included by jb_warden.sp): makes it obvious and a bit dramatic who is in charge.
 *
 *  - Taking warden: a short gold screen flash for everyone, a thunder boom, and a big title in
 *    the middle of the screen.
 *  - While warden: a gold glow floating above their head (everyone but the warden sees it), a
 *    gold light on the floor around them, and a light gold tint on their model. Teams stay easy
 *    to tell apart: the tint is mild and only on the warden.
 *
 * The glow and the light are parented to the warden, so the game moves them smoothly with them.
 * Everything uses files that ship with CS:S.
 */

#define WARDEN_R 255
#define WARDEN_G 176
#define WARDEN_B 0
#define SND_WARDEN "ambient/levels/labs/teleport_postblast_thunder1.wav"
#define SND_WARDEN_LOST "ambient/energy/whiteflash.wav"

ConVar g_cvFlash;
ConVar g_cvMarker;
ConVar g_cvAura;
ConVar g_cvTint;

int g_Marker = INVALID_ENT_REFERENCE;   // env_sprite above the warden's head
int g_Aura = INVALID_ENT_REFERENCE;     // light_dynamic at the warden's feet
int g_TintedClient;
int g_HudSupported = -1;                // -1 unknown, 0 no, 1 yes (from ShowHudText's return)

void Presence_OnPluginStart()
{
	g_cvFlash = CreateConVar("jb_warden_flash", "1", "Gold screen flash, sound and title for everyone when someone takes warden.", _, true, 0.0, true, 1.0);
	g_cvMarker = CreateConVar("jb_warden_marker", "1", "Gold glow above the warden's head.", _, true, 0.0, true, 1.0);
	g_cvAura = CreateConVar("jb_warden_aura", "1", "Gold light on the floor around the warden.", _, true, 0.0, true, 1.0);
	g_cvTint = CreateConVar("jb_warden_tint", "1", "Light gold tint on the warden's model.", _, true, 0.0, true, 1.0);
}

void Presence_OnMapStart()
{
	PrecacheSound(SND_WARDEN);
	PrecacheSound(SND_WARDEN_LOST);
	g_Marker = INVALID_ENT_REFERENCE;
	g_Aura = INVALID_ENT_REFERENCE;
	g_TintedClient = 0;
}

void Presence_OnPluginEnd()
{
	Presence_Clear();
}

void Presence_OnWardenSet(int client)
{
	Presence_Clear();

	if (g_cvFlash.BoolValue)
	{
		ScreenFlashAll(WARDEN_R, WARDEN_G, WARDEN_B, 70, 0.6);
		EmitSoundToAll(SND_WARDEN, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.6);
		SetHudTextParams(-1.0, 0.22, 3.5, WARDEN_R, WARDEN_G, WARDEN_B, 255, 1, 0.3, 0.15, 0.6);
		for (int i = 1; i <= MaxClients; i++)
		{
			if (IsClientInGame(i) && !IsFakeClient(i))
				g_HudSupported = ShowHudText(i, 3, "NEW WARDEN\n%N", client) == -1 ? 0 : 1;
		}
	}

	if (g_cvMarker.BoolValue)
	{
		float pos[3];
		GetClientAbsOrigin(client, pos);
		pos[2] += 88.0;
		int sprite = CreateEntityByName("env_sprite");
		if (sprite != -1)
		{
			DispatchKeyValue(sprite, "model", "materials/sprites/glow01.vmt");
			DispatchKeyValue(sprite, "rendermode", "5");
			DispatchKeyValue(sprite, "renderamt", "230");
			DispatchKeyValue(sprite, "rendercolor", "255 176 0");
			DispatchKeyValueFloat(sprite, "scale", 0.45);
			DispatchKeyValue(sprite, "spawnflags", "1");
			TeleportEntity(sprite, pos, NULL_VECTOR, NULL_VECTOR);
			DispatchSpawn(sprite);
			SetVariantString("!activator");
			AcceptEntityInput(sprite, "SetParent", client);
			SetEntPropEnt(sprite, Prop_Send, "m_hOwnerEntity", client);
			SDKHook(sprite, SDKHook_SetTransmit, Hook_MarkerTransmit);
			g_Marker = EntIndexToEntRef(sprite);
		}
	}

	if (g_cvAura.BoolValue)
	{
		float pos[3];
		GetClientAbsOrigin(client, pos);
		pos[2] += 24.0;
		int light = CreateEntityByName("light_dynamic");
		if (light != -1)
		{
			DispatchKeyValue(light, "_light", "255 176 0 255");
			DispatchKeyValue(light, "brightness", "3");
			DispatchKeyValueFloat(light, "spotlight_radius", 0.0);
			DispatchKeyValueFloat(light, "distance", 140.0);
			DispatchKeyValue(light, "style", "0");
			TeleportEntity(light, pos, NULL_VECTOR, NULL_VECTOR);
			DispatchSpawn(light);
			AcceptEntityInput(light, "TurnOn");
			SetVariantString("!activator");
			AcceptEntityInput(light, "SetParent", client);
			g_Aura = EntIndexToEntRef(light);
		}
	}

	if (g_cvTint.BoolValue)
	{
		SetEntityRenderMode(client, RENDER_TRANSCOLOR);
		SetEntityRenderColor(client, 255, 225, 150, 255);
		g_TintedClient = client;
	}
}

void Presence_OnWardenLost(bool announce)
{
	Presence_Clear();
	if (announce && g_cvFlash.BoolValue)
		EmitSoundToAll(SND_WARDEN_LOST, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.5);
}

void Presence_Clear()
{
	int ent = RefToEnt(g_Marker);
	if (ent != -1)
		AcceptEntityInput(ent, "Kill");
	ent = RefToEnt(g_Aura);
	if (ent != -1)
		AcceptEntityInput(ent, "Kill");
	g_Marker = INVALID_ENT_REFERENCE;
	g_Aura = INVALID_ENT_REFERENCE;
	if (g_TintedClient != 0 && IsClientInGame(g_TintedClient))
		SetEntityRenderColor(g_TintedClient, 255, 255, 255, 255);
	g_TintedClient = 0;
}

// The warden does not see their own marker (it would float in their view when looking up).
public Action Hook_MarkerTransmit(int entity, int client)
{
	return client == g_Warden ? Plugin_Handled : Plugin_Continue;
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

void Presence_PrintStatus()
{
	PrintToServer("jb_presence marker=%d aura=%d tinted=%d hudmsg=%s",
		RefToEnt(g_Marker) != -1, RefToEnt(g_Aura) != -1, g_TintedClient != 0,
		g_HudSupported == -1 ? "unknown" : (g_HudSupported ? "yes" : "no"));
}
