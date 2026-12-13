/**
 * srcds-arm tickrate: a Metamod:Source plugin that runs the server at the tick rate given with
 * -tickrate on the command line.
 *
 * Counter-Strike: Source ignores -tickrate: the engine asks the game for its tick interval when a
 * map starts (SV_ActivateServer, "setting tickrate to 66.7" in the console) and the game always
 * answers 1/66.7. This plugin hooks that question (IServerGameDLL::GetTickInterval) and answers
 * 1 / tickrate instead. Same idea as the Tickrate Enabler server plugins (original by Didrole),
 * written for Metamod:Source so it uses Metamod's own SourceHook and needs no other library.
 *
 * Loaded from addons/metamod/tickrate.vdf. Without a -tickrate between 10 and 128 it does nothing.
 * A change applies when the next map starts.
 *
 * MIT License, Copyright (c) 2026 Pure Tech.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <ISmmPlugin.h>
#include <eiface.h>

#define TICKRATE_VERSION "1.0.0"
#define MIN_TICKRATE 10.0f
#define MAX_TICKRATE 128.0f

class TickratePlugin : public ISmmPlugin
{
public:
	bool Load(PluginId id, ISmmAPI *ismm, char *error, size_t maxlen, bool late);
	bool Unload(char *error, size_t maxlen);
	bool Pause(char *error, size_t maxlen) { return true; }
	bool Unpause(char *error, size_t maxlen) { return true; }
	void AllPluginsLoaded() {}
	const char *GetAuthor() { return "Pure Tech"; }
	const char *GetName() { return "srcds-arm tickrate"; }
	const char *GetDescription() { return "Runs the server at the -tickrate given on the command line"; }
	const char *GetURL() { return "https://github.com/crisptech/srcds-arm"; }
	const char *GetLicense() { return "MIT"; }
	const char *GetVersion() { return TICKRATE_VERSION; }
	const char *GetDate() { return __DATE__; }
	const char *GetLogTag() { return "TICKRATE"; }
};

PLUGIN_GLOBALVARS();

SH_DECL_HOOK0(IServerGameDLL, GetTickInterval, const, 0, float);

// Metamod finds the plugin through CreateInterface. With the hl2sdk included, PLUGIN_EXPOSE registers
// it in the SDK's interface list, which normally comes from Valve's prebuilt tier1 library; these few
// lines are that list, so the plugin links against nothing but the C library.
InterfaceReg *InterfaceReg::s_pInterfaceRegs = NULL;

InterfaceReg::InterfaceReg(InstantiateInterfaceFn fn, const char *pName) : m_pName(pName)
{
	m_CreateFn = fn;
	m_pNext = s_pInterfaceRegs;
	s_pInterfaceRegs = this;
}

DLL_EXPORT void *CreateInterface(const char *pName, int *pReturnCode)
{
	for (InterfaceReg *reg = InterfaceReg::s_pInterfaceRegs; reg; reg = reg->m_pNext)
	{
		if (strcmp(reg->m_pName, pName) == 0)
		{
			if (pReturnCode)
				*pReturnCode = IFACE_OK;
			return reg->m_CreateFn();
		}
	}
	if (pReturnCode)
		*pReturnCode = IFACE_FAILED;
	return NULL;
}

TickratePlugin g_Tickrate;
PLUGIN_EXPOSE(TickratePlugin, g_Tickrate);

static IServerGameDLL *g_Server = NULL;
static float g_Rate = 0.0f;
static float g_Interval = 0.0f;

// The number after -tickrate on the process command line, 0 if there is none. Read from /proc so
// the plugin does not need the engine's tier0 library.
static float CommandLineTickrate()
{
	FILE *f = fopen("/proc/self/cmdline", "rb");
	if (!f)
		return 0.0f;
	static char buf[16384];
	size_t n = fread(buf, 1, sizeof(buf) - 1, f);
	fclose(f);
	buf[n] = '\0';
	float rate = 0.0f;
	for (size_t i = 0; i < n; i += strlen(buf + i) + 1)
	{
		if (strcmp(buf + i, "-tickrate") != 0)
			continue;
		size_t next = i + strlen(buf + i) + 1;
		if (next < n)
			rate = (float)atof(buf + next);
	}
	return rate;
}

static float Hook_GetTickInterval()
{
	RETURN_META_VALUE(MRES_SUPERCEDE, g_Interval);
}

bool TickratePlugin::Load(PluginId id, ISmmAPI *ismm, char *error, size_t maxlen, bool late)
{
	PLUGIN_SAVEVARS();
	g_Rate = CommandLineTickrate();
	if (g_Rate < MIN_TICKRATE || g_Rate > MAX_TICKRATE)
	{
		ismm->Format(error, maxlen, "no -tickrate between %.0f and %.0f on the command line (found %.1f)",
			MIN_TICKRATE, MAX_TICKRATE, g_Rate);
		return false;
	}
	GET_V_IFACE_ANY(GetServerFactory, g_Server, IServerGameDLL, INTERFACEVERSION_SERVERGAMEDLL);
	g_Interval = 1.0f / g_Rate;
	SH_ADD_HOOK(IServerGameDLL, GetTickInterval, g_Server, SH_STATIC(Hook_GetTickInterval), false);
	ismm->ConPrintf("[TICKRATE] tick rate %.1f (interval %.5f s)%s\n", g_Rate, g_Interval,
		late ? ", from the next map" : "");
	return true;
}

bool TickratePlugin::Unload(char *error, size_t maxlen)
{
	if (g_Server)
		SH_REMOVE_HOOK(IServerGameDLL, GetTickInterval, g_Server, SH_STATIC(Hook_GetTickInterval), false);
	return true;
}
