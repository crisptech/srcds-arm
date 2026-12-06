/**
 * Warden laser (included by jb_warden.sp).
 *
 *  Pointer  Hold E (or bind a key to +jblaser): a beam from the warden's hand to where they
 *           aim, with a glowing impact. Everyone sees it. The pointer is made of real entities
 *           (env_beams between env_sprites, plus a light) moved every server tick, so the game
 *           interpolates it and it glides at the player's frame rate. One-off effects (temp
 *           entities) are not interpolated, which is why TE lasers look jerky.
 *  Paint    Same key in paint mode leaves a bright line behind. Lines fade out after a few
 *           seconds, or stay until cleared when "Keep drawings" is on. Undo works per stroke.
 *  Circles  One circle per color at the crosshair ("everyone in the red circle"), with a ping
 *           animation. Small, medium or large. They fade out with the lines unless kept.
 *  Fade     One send per piece with the beam's fade-out flag: each player's game fades it smoothly
 *           itself (the white core in 0.3 s, the glow in 0.6 s), instead of us sending dimmer
 *           copies. The last full-brightness send before a fade is cut short so the fade starts
 *           on time.
 *  Deputy   The warden can lend the pointer to one other guard.
 *
 * Painted lines and circles are temp entities using sprites that ship with the game (nothing to
 * download). A temp entity cannot be taken back once sent, so it is sent with a short life (1 s)
 * and re-sent while it should stay; Undo and Clear therefore take effect within a second.
 * Re-sends are spread over every server tick with a small per-tick budget (jb_laser_budget),
 * because Source silently drops temp entities past roughly 32 per network update, which is why
 * other lasers flicker or lose lines.
 */

#define PAINT_LIFE 1.0       // a painted piece lives 1 s per send ...
#define PAINT_REFRESH 0.9    // ... and is re-sent 0.1 s before, so it never goes dark
#define FADE_TIME 0.6        // glow fades out over 0.6 s ...
#define CORE_FADE_TIME 0.3   // ... and the white core cools off first
#define RING_LIFE 1.0
#define RING_REFRESH 0.9
#define PAINT_MIN_STEP 6.0   // units the aim point must move before it counts as drawing
#define PAINT_MAX_JUMP 200.0 // longer jumps (aiming across a gap) start a new stroke
#define PAINT_BEND 0.985     // cos(10 deg): a sharper bend ends the current straight piece
#define PAINT_PIECE_TIME 0.1 // and so does drawing for 0.1 s, so the line keeps up with the dot
#define NUM_COLORS 10
#define COLOR_RAINBOW 9


enum struct Segment
{
	float a[3];
	float b[3];
	int color[4];
	int stroke;
	float lastSend;   // 0 = not sent yet
	float lastLife;   // life of the last send
	float nextDue;    // when to send again
	float born;       // when its fade-out countdown started
	int fadeStep;     // -1 = steady, 0 = fading out (removed when the fade is over)
}

enum struct Circle
{
	bool active;
	float pos[3];
	float radius;
	int color[4];
	float lastSend;
	float lastLife;
	float nextDue;
	float nextPing;
	float born;
	int fadeStep;
}

char g_ColorNames[NUM_COLORS][] = { "Red", "Orange", "Yellow", "Green", "Cyan", "Blue", "Purple", "Pink", "White", "Rainbow" };
char g_ColorHex[NUM_COLORS][] = { "FF3030", "FF8C00", "FFE600", "30FF60", "00E6FF", "4C7CFF", "BE46FF", "FF5AC8", "FFFFFF", "FF66CC" };
int g_Colors[NUM_COLORS][3] = {
	{255, 48, 48}, {255, 140, 0}, {255, 230, 0}, {48, 255, 96}, {0, 230, 255},
	{76, 124, 255}, {190, 70, 255}, {255, 90, 200}, {255, 255, 255}, {255, 255, 255}
};
char g_SizeNames[3][] = { "Small", "Medium", "Large" };
float g_SizeRadius[3] = { 120.0, 240.0, 400.0 };

ConVar g_cvBudget;
ConVar g_cvMaxSegments;
ConVar g_cvWidth;
ConVar g_cvUseKey;
ConVar g_cvLight;
ConVar g_cvSound;
ConVar g_cvSparks;
ConVar g_cvFadeAfter;
ConVar g_cvPaintWidth;

int g_BeamSprite, g_PaintSprite, g_HaloSprite;

ArrayList g_Segments;
Circle g_Circles[NUM_COLORS];
int g_SendCursor;          // round-robin position in g_Segments
int g_StrokeId;

int g_Deputy;              // client index, 0 = none
int g_LaserColor = 0;
bool g_PaintMode;
bool g_KeepDrawings;       // false: drawings fade out after jb_laser_paint_fade seconds
int g_CircleSize = 1;
bool g_UseKeyOn = true;    // the warden can turn "hold E" off and use +jblaser instead

bool g_PlusLaser[MAXPLAYERS + 1];
bool g_ForcePoint[MAXPLAYERS + 1];   // jb_laser_test_point: a bot "holds" the laser
bool g_WasHolding[MAXPLAYERS + 1];
int g_Stroke[MAXPLAYERS + 1];
bool g_Drawing[MAXPLAYERS + 1];          // a stroke is in progress
float g_Anchor[MAXPLAYERS + 1][3];       // start of the straight piece being drawn
float g_LastPaint[MAXPLAYERS + 1][3];    // last point the aim passed through
float g_AnchorTime[MAXPLAYERS + 1];
int g_AnchorColor[MAXPLAYERS + 1][4];

// Pointer parts (entity references). The beams join the hand glow to the impact glow.
#define PART_HAND 0     // env_sprite at the warden's hand
#define PART_HIT 1      // env_sprite, colored glow where the laser lands
#define PART_HITCORE 2  // env_sprite, small white-hot center of the impact
#define PART_CORE 3     // env_beam, thin white core
#define PART_GLOW 4     // env_beam, wide colored outer beam (style decides the texture)
#define PART_LIGHT 5    // light_dynamic, lights up the surface the laser hits
#define PART_COUNT 6
int g_Ptr[MAXPLAYERS + 1][PART_COUNT];
int g_PtrColor[MAXPLAYERS + 1];     // last color sent, packed 0xRRGGBB
int g_PtrUpdates, g_PtrUpdatesLastSecond, g_PtrParts;
float g_LastHit[MAXPLAYERS + 1][3];
float g_LastNormal[MAXPLAYERS + 1][3];
float g_NextSpark;

#define NUM_STYLES 3
char g_StyleNames[NUM_STYLES][] = { "Energy", "Lightning", "Plasma" };
char g_StyleTexture[NUM_STYLES][] = { "materials/sprites/physbeam.vmt", "materials/sprites/lgtning.vmt", "materials/sprites/plasmabeam.vmt" };
float g_StyleWidth[NUM_STYLES] = { 7.0, 5.0, 10.0 };
float g_StyleNoise[NUM_STYLES] = { 0.0, 2.5, 0.0 };
int g_StyleScroll[NUM_STYLES] = { 30, 45, 15 };
int g_LaserStyle;

#define SND_HUM "weapons/physcannon/hold_loop.wav"
#define SND_ON "weapons/physcannon/superphys_small_zap1.wav"
#define SND_CIRCLE "buttons/blip1.wav"
#define HUM_CHANNEL 142    // SNDCHAN_USER_BASE + 7: our own channel, so StopSound only stops the hum

// statistics (jb_warden_status)
int g_TickSent, g_PeakTick, g_SecondSent, g_LastSecond, g_PeakSecond, g_Deferred, g_Gaps, g_RingGaps;
float g_WorstAge;
float g_LastFrame, g_WorstFrameGap;   // longest time between two server ticks
float g_SecondStart;

void Laser_OnPluginStart()
{
	g_cvBudget = CreateConVar("jb_laser_budget", "8", "Most painted-line and circle effects sent per server tick. The engine drops effects past about 32 per update.", _, true, 2.0, true, 24.0);
	g_cvMaxSegments = CreateConVar("jb_laser_max_segments", "150", "Most painted line pieces at once (straight stretches are one piece). The oldest go first.", _, true, 20.0, true, 400.0);
	g_cvWidth = CreateConVar("jb_laser_width", "2.0", "Pointer beam width (the glow around it scales with it).", _, true, 0.5, true, 8.0);
	g_cvPaintWidth = CreateConVar("jb_laser_paint_width", "6.0", "Width of painted lines.", _, true, 1.0, true, 16.0);
	g_cvFadeAfter = CreateConVar("jb_laser_paint_fade", "4.0", "Seconds before painted lines and circles fade out (unless the warden turns on Keep drawings).", _, true, 1.0, true, 60.0);
	g_cvLight = CreateConVar("jb_laser_light", "1", "The laser lights up the surface it hits (a colored dynamic light).", _, true, 0.0, true, 1.0);
	g_cvSound = CreateConVar("jb_laser_sound", "1", "Energy hum while the laser is held, and a zap when it turns on.", _, true, 0.0, true, 1.0);
	g_cvSparks = CreateConVar("jb_laser_sparks", "1", "Small sparks where the laser lands.", _, true, 0.0, true, 1.0);
	g_cvUseKey = CreateConVar("jb_laser_use_key", "1", "Holding E (+use) points the laser. Players can always bind +jblaser instead.", _, true, 0.0, true, 1.0);

	g_Segments = new ArrayList(sizeof(Segment));
	ForgetPointers();

	RegConsoleCmd("sm_laser", Cmd_LaserMenu, "Warden laser menu");
	RegConsoleCmd("+jblaser", Cmd_PlusLaser, "Hold to use the warden laser");
	RegConsoleCmd("-jblaser", Cmd_MinusLaser, "Release the warden laser");
	RegServerCmd("jb_laser_test_point", Cmd_TestPoint, "Testing: jb_laser_test_point <userid> makes that player hold the laser (toggle)");
	RegServerCmd("jb_laser_test_paint", Cmd_TestPaint, "Testing: jb_laser_test_paint <pieces> [ms between pieces] paints a rainbow spiral around the first player");
	RegServerCmd("jb_laser_test_circles", Cmd_TestCircles, "Testing: drops one circle of every color around the first player");
	RegServerCmd("jb_laser_test_keep", Cmd_TestKeep, "Testing: toggles Keep drawings");
	RegServerCmd("jb_laser_test_clear", Cmd_TestClear, "Testing: clears lines and circles");
	RegServerCmd("jb_laser_test_paintmode", Cmd_TestPaintMode, "Testing: toggles paint mode for the warden");
}

void Laser_OnMapStart()
{
	g_BeamSprite = PrecacheModel("materials/sprites/laserbeam.vmt");
	g_PaintSprite = PrecacheModel("materials/sprites/physbeam.vmt");
	g_HaloSprite = PrecacheModel("materials/sprites/halo01.vmt");
	PrecacheModel("materials/sprites/glow01.vmt");   // pointer glows (env_sprite)
	for (int i = 0; i < NUM_STYLES; i++)
		PrecacheModel(g_StyleTexture[i]);
	PrecacheSound(SND_HUM);
	PrecacheSound(SND_ON);
	PrecacheSound(SND_CIRCLE);
	ForgetPointers();   // entities from the last map are gone
	ClearDrawings();
	ClearCircles();
	g_Deputy = 0;
}

void Laser_OnRoundStart()
{
	ClearDrawings();
	ClearCircles();
	g_Deputy = 0;
	g_PaintMode = false;
}

void Laser_OnWardenChanged()
{
	g_Deputy = 0;
	g_PaintMode = false;
	g_KeepDrawings = false;
	g_UseKeyOn = true;
	g_LaserStyle = 0;
}

void Laser_OnClientDisconnect(int client)
{
	Laser_OnPlayerGone(client);
	g_PlusLaser[client] = false;
	g_ForcePoint[client] = false;
}

void Laser_OnPluginEnd()
{
	for (int client = 1; client <= MaxClients; client++)
		RemovePointer(client);
}

void Laser_OnPlayerGone(int client)
{
	if (client != 0 && client == g_Deputy)
		g_Deputy = 0;
	if (client > 0)
	{
		RemovePointer(client);
		g_WasHolding[client] = false;
		g_Drawing[client] = false;
	}
}

void ClearDrawings()
{
	g_Segments.Clear();
	g_SendCursor = 0;
	for (int i = 0; i <= MAXPLAYERS; i++)
		g_Drawing[i] = false;
}

void ClearCircles()
{
	for (int i = 0; i < NUM_COLORS; i++)
		g_Circles[i].active = false;
}

bool CanUseLaser(int client)
{
	if (client <= 0 || !IsClientInGame(client) || !IsPlayerAlive(client))
		return false;
	return client == g_Warden || client == g_Deputy || g_ForcePoint[client];
}

void SetKeepDrawings(bool keep)
{
	g_KeepDrawings = keep;
	float now = GetGameTime();
	Segment seg;
	int n = g_Segments.Length;
	for (int i = 0; i < n; i++)
	{
		g_Segments.GetArray(i, seg);
		if (keep)
		{
			// Turned on: anything already fading comes back at full strength.
			if (seg.fadeStep >= 0)
			{
				seg.fadeStep = -1;
				seg.nextDue = now;
			}
		}
		else
		{
			// Turned off: the normal countdown starts now, staggered by 0.6 s in drawing order,
			// so the drawing wipes away the way it was drawn instead of all at once.
			seg.born = now + (n > 1 ? 0.6 * float(i) / float(n - 1) : 0.0);
			seg.nextDue = now;   // re-plan the next send against the new countdown
		}
		g_Segments.SetArray(i, seg);
	}
	for (int i = 0; i < NUM_COLORS; i++)
	{
		if (!g_Circles[i].active)
			continue;
		if (keep)
			g_Circles[i].fadeStep = -1;
		else
			g_Circles[i].born = now;
		g_Circles[i].nextDue = now;
	}
}

// How long the next full-brightness send should live: normally PAINT_LIFE, but cut short when
// the fade is due sooner, so the fade starts on time instead of after a full-brightness second.
float SteadyLife(float born, float now, float &nextDue)
{
	float life = PAINT_LIFE;
	nextDue = now + PAINT_REFRESH;
	if (!g_KeepDrawings)
	{
		float left = born + g_cvFadeAfter.FloatValue - now;
		if (left < PAINT_LIFE)
		{
			life = float(RoundToCeil(left * 10.0)) / 10.0;   // lives are sent in 0.1 s units
			if (life < 0.1)
				life = 0.1;
			nextDue = now + life;
		}
	}
	return life;
}

bool FadeDue(float born, float now)
{
	return !g_KeepDrawings && now >= born + g_cvFadeAfter.FloatValue - 0.01;
}

// ----------------------------------------------------------------------------
// Every server tick: pointer, then the temp-entity effects
// ----------------------------------------------------------------------------
bool Budget(int need = 1)
{
	return g_TickSent + need <= g_cvBudget.IntValue;
}

void Send()
{
	TE_SendToAll();
	g_TickSent++;
	g_SecondSent++;
}

public void OnGameFrame()
{
	float now = GetGameTime();
	if (g_LastFrame > 0.0 && now - g_LastFrame > g_WorstFrameGap)
		g_WorstFrameGap = now - g_LastFrame;
	g_LastFrame = now;
	if (now - g_SecondStart >= 1.0)
	{
		g_LastSecond = g_SecondSent;
		if (g_SecondSent > g_PeakSecond)
			g_PeakSecond = g_SecondSent;
		g_SecondSent = 0;
		g_SecondStart = now;
		g_PtrUpdatesLastSecond = g_PtrUpdates;
		g_PtrUpdates = 0;
	}
	for (int client = 1; client <= MaxClients; client++)
	{
		bool holding = false;
		if (CanUseLaser(client))
		{
			holding = g_PlusLaser[client] || g_ForcePoint[client]
				|| (g_UseKeyOn && g_cvUseKey.BoolValue && (GetClientButtons(client) & IN_USE));
		}
		if (holding)
			UpdatePointer(client, !g_WasHolding[client]);
		else if (g_WasHolding[client])
		{
			EndStroke(client);
			RemovePointer(client);
		}
		g_WasHolding[client] = holding;
	}
	TestPaintTick(now);
	SendEffects();
}

void SendEffects()
{
	float now = GetGameTime();
	g_TickSent = 0;

	// 1. Sparks where pointers land, 3 a second.
	if (g_cvSparks.BoolValue && now >= g_NextSpark)
	{
		g_NextSpark = now + 0.33;
		for (int client = 1; client <= MaxClients && Budget(); client++)
		{
			if (RefToEnt(g_Ptr[client][PART_HIT]) == -1)
				continue;
			TE_SetupSparks(g_LastHit[client], g_LastNormal[client], 1, 2);
			Send();
		}
	}

	// 2. Circles: re-sent just before they expire, plus a ping now and then. They fade like lines.
	for (int i = 0; i < NUM_COLORS; i++)
	{
		if (!g_Circles[i].active)
			continue;
		if (now >= g_Circles[i].nextDue && Budget())
		{
			if (g_Circles[i].fadeStep >= 0)
			{
				g_Circles[i].active = false;   // fade is over
				continue;
			}
			if (FadeDue(g_Circles[i].born, now))
				g_Circles[i].fadeStep = 0;
			SendRing(i, now);
		}
		if (g_Circles[i].fadeStep == -1 && now >= g_Circles[i].nextPing && Budget())
		{
			int faded[4];
			faded = g_Circles[i].color;
			faded[3] = 120;
			TE_SetupBeamRingPoint(g_Circles[i].pos, 10.0, g_Circles[i].radius, g_BeamSprite, g_HaloSprite,
				0, 15, 0.9, 3.0, 0.0, faded, 10, 0);
			Send();
			g_Circles[i].nextPing = now + 1.5;
		}
	}

	// 3. Painted lines. Pieces already on screen come first, new pieces get what is left, so a
	//    burst of new lines can never make old ones blink. Among pieces on screen, "tight" ones go
	//    first: those starting their fade now, or whose last send was cut short to end exactly
	//    when the fade starts. They have no slack; routine re-sends have 0.1 s of it.
	int n = g_Segments.Length;
	if (n == 0)
	{
		if (g_TickSent > g_PeakTick)
			g_PeakTick = g_TickSent;
		return;
	}
	Segment seg;
	int start = g_SendCursor % n;
	for (int pass = 0; pass < 2; pass++)
	{
		for (int k = 0; k < n; k++)
		{
			int i = (start + k) % n;
			g_Segments.GetArray(i, seg);
			if (seg.lastSend == 0.0 || now < seg.nextDue)
				continue;
			if (seg.fadeStep >= 0)
			{
				seg.fadeStep = 1;   // fade is over: drop it (below); costs nothing
				g_Segments.SetArray(i, seg);
				continue;
			}
			bool fadeNow = FadeDue(seg.born, now);
			bool tight = fadeNow || seg.nextDue >= seg.lastSend + seg.lastLife - 0.001;
			if (tight != (pass == 0))
				continue;
			if (!Budget(2))
			{
				g_Deferred++;
				g_SendCursor = i;   // first in line next tick
				break;
			}
			if (fadeNow)
				seg.fadeStep = 0;
			SendSegment(seg, now);
			g_Segments.SetArray(i, seg);
		}
	}
	for (int i = 0; i < g_Segments.Length && Budget(2); i++)
	{
		g_Segments.GetArray(i, seg);
		if (seg.lastSend == 0.0)
		{
			SendSegment(seg, now);
			g_Segments.SetArray(i, seg);
		}
	}
	for (int i = g_Segments.Length - 1; i >= 0; i--)
	{
		g_Segments.GetArray(i, seg);
		if (seg.fadeStep >= 1)
			g_Segments.Erase(i);
	}

	if (g_TickSent > g_PeakTick)
		g_PeakTick = g_TickSent;
}

void SendSegment(Segment seg, float now)
{
	if (seg.lastSend > 0.0)
	{
		float age = now - seg.lastSend;
		if (age - seg.lastLife > g_WorstAge)
			g_WorstAge = age - seg.lastLife;   // how late the worst re-send was (negative = early)
		if (age > seg.lastLife + 0.02)
			g_Gaps++;   // this piece was dark for a moment
	}
	int core[4] = { 255, 255, 255, 170 };
	float w = g_cvPaintWidth.FloatValue;
	float life, coreLife;
	int flags = 0;
	if (seg.fadeStep >= 0)
	{
		life = FADE_TIME;
		coreLife = CORE_FADE_TIME;
		flags = FBEAM_FADEOUT;
		seg.nextDue = now + FADE_TIME;
	}
	else
	{
		life = SteadyLife(seg.born, now, seg.nextDue);
		coreLife = life;
	}

	// Wide colored glow with a thin white-hot core, like the pointer.
	TE_SetupBeamPoints(seg.a, seg.b, g_PaintSprite, g_HaloSprite, 0, 0, life, w, w, 0, 0.0, seg.color, 0);
	if (flags)
		TE_WriteNum("m_nFlags", flags);
	Send();
	TE_SetupBeamPoints(seg.a, seg.b, g_BeamSprite, g_HaloSprite, 0, 0, coreLife, w * 0.25, w * 0.25, 0, 0.0, core, 0);
	if (flags)
		TE_WriteNum("m_nFlags", flags);
	Send();
	seg.lastSend = now;
	seg.lastLife = life;
}

void SendRing(int i, float now)
{
	if (g_Circles[i].lastSend > 0.0 && now - g_Circles[i].lastSend > g_Circles[i].lastLife + 0.02)
		g_RingGaps++;
	float radius = g_Circles[i].radius, life, endRadius;
	int flags = 0;
	if (g_Circles[i].fadeStep >= 0)
	{
		life = FADE_TIME;
		endRadius = radius * 1.15;   // grows a little while it fades
		flags = FBEAM_FADEOUT;
		g_Circles[i].nextDue = now + FADE_TIME;
	}
	else
	{
		life = SteadyLife(g_Circles[i].born, now, g_Circles[i].nextDue);
		endRadius = radius + 0.1;
	}
	TE_SetupBeamRingPoint(g_Circles[i].pos, radius, endRadius, g_BeamSprite, g_HaloSprite,
		0, 15, life, 6.0, 0.0, g_Circles[i].color, 10, flags);
	Send();
	g_Circles[i].lastSend = now;
	g_Circles[i].lastLife = life;
}

void CurrentColor(int color[4])
{
	if (g_LaserColor == COLOR_RAINBOW)
	{
		HueToRgb(GetGameTime() * 120.0, color);
	}
	else
	{
		color[0] = g_Colors[g_LaserColor][0];
		color[1] = g_Colors[g_LaserColor][1];
		color[2] = g_Colors[g_LaserColor][2];
	}
	color[3] = 255;
}

// ----------------------------------------------------------------------------
// Pointer: entities moved every server tick
// ----------------------------------------------------------------------------
void UpdatePointer(int client, bool pressedNow)
{
	float eye[3], ang[3], fwd[3], right[3], up[3], hit[3], normal[3];
	GetClientEyePosition(client, eye);
	GetClientEyeAngles(client, ang);
	if (!TraceAim(client, eye, ang, hit, normal))
		return;
	GetAngleVectors(ang, fwd, right, up);

	// Start at the hand, not the middle of the screen, so the warden sees the beam too.
	float start[3], lightPos[3];
	for (int i = 0; i < 3; i++)
	{
		start[i] = eye[i] + fwd[i] * 14.0 + right[i] * 7.0 - up[i] * 7.0;
		lightPos[i] = hit[i] + normal[i] * 12.0;   // just off the surface, so it lights it
	}
	g_LastHit[client] = hit;
	g_LastNormal[client] = normal;

	int color[4];
	PointerColor(client, color);

	if (!PointerAlive(client))
	{
		RemovePointer(client);
		if (!CreatePointer(client, start, hit, lightPos, color))
			return;
		if (g_cvSound.BoolValue)
		{
			EmitSoundToAll(SND_ON, client, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.5);
			EmitSoundToAll(SND_HUM, client, HUM_CHANNEL, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.3);
		}
	}
	else
	{
		TeleportEntity(RefToEnt(g_Ptr[client][PART_HAND]), start, NULL_VECTOR, NULL_VECTOR);
		TeleportEntity(RefToEnt(g_Ptr[client][PART_HIT]), hit, NULL_VECTOR, NULL_VECTOR);
		TeleportEntity(RefToEnt(g_Ptr[client][PART_HITCORE]), hit, NULL_VECTOR, NULL_VECTOR);
		int light = RefToEnt(g_Ptr[client][PART_LIGHT]);
		if (light != -1)
			TeleportEntity(light, lightPos, NULL_VECTOR, NULL_VECTOR);
		int packed = (color[0] << 16) | (color[1] << 8) | color[2];
		if (packed != g_PtrColor[client])
		{
			int colored[4] = { PART_HAND, PART_HIT, PART_GLOW, PART_LIGHT };
			for (int i = 0; i < sizeof(colored); i++)
			{
				int ent = RefToEnt(g_Ptr[client][colored[i]]);
				if (ent != -1)
					SetEntityRenderColor(ent, color[0], color[1], color[2], 255);
			}
			g_PtrColor[client] = packed;
		}
	}
	g_PtrUpdates++;

	if (client == g_Warden && g_PaintMode)
		Paint(client, hit, color, pressedNow);

}

void PointerColor(int client, int color[4])
{
	CurrentColor(color);
	if (client == g_Deputy && client != g_Warden)
	{
		color[0] = 255;
		color[1] = 255;
		color[2] = 255;
	}
}

bool PointerAlive(int client)
{
	for (int i = 0; i < PART_LIGHT; i++)   // the light is optional
		if (RefToEnt(g_Ptr[client][i]) == -1)
			return false;
	return true;
}

bool CreatePointer(int client, const float start[3], const float hit[3], const float lightPos[3], const int color[4])
{
	char handName[32], hitName[32], rgb[16];
	Format(handName, sizeof(handName), "jblaser_hand_%d", client);
	Format(hitName, sizeof(hitName), "jblaser_hit_%d", client);
	Format(rgb, sizeof(rgb), "%d %d %d", color[0], color[1], color[2]);
	float w = g_cvWidth.FloatValue / 2.0;   // 1.0 at the default width
	int st = g_LaserStyle;

	int parts[PART_COUNT];
	parts[PART_HAND] = CreateSprite(handName, start, rgb, 0.12);
	parts[PART_HIT] = CreateSprite(hitName, hit, rgb, 0.55);
	parts[PART_HITCORE] = CreateSprite("", hit, "255 255 255", 0.18);
	parts[PART_CORE] = CreateBeam(handName, hitName, "materials/sprites/laserbeam.vmt", "255 255 255", 1.2 * w, 0.0, 70);
	parts[PART_GLOW] = CreateBeam(handName, hitName, g_StyleTexture[st], rgb, g_StyleWidth[st] * w, g_StyleNoise[st], g_StyleScroll[st]);
	parts[PART_LIGHT] = g_cvLight.BoolValue ? CreateLight(lightPos, color) : -1;

	for (int i = 0; i < PART_COUNT; i++)
	{
		g_Ptr[client][i] = parts[i] == -1 ? INVALID_ENT_REFERENCE : EntIndexToEntRef(parts[i]);
		if (parts[i] == -1 && i != PART_LIGHT)
		{
			RemovePointer(client);
			return false;
		}
	}
	g_PtrColor[client] = (color[0] << 16) | (color[1] << 8) | color[2];
	return true;
}

int CreateSprite(const char[] name, const float pos[3], const char[] rgb, float scale)
{
	int ent = CreateEntityByName("env_sprite");
	if (ent == -1)
		return -1;
	if (name[0])
		DispatchKeyValue(ent, "targetname", name);
	DispatchKeyValue(ent, "model", "materials/sprites/glow01.vmt");
	DispatchKeyValue(ent, "rendermode", "5");
	DispatchKeyValue(ent, "renderamt", "255");
	DispatchKeyValue(ent, "rendercolor", rgb);
	DispatchKeyValueFloat(ent, "scale", scale);
	DispatchKeyValue(ent, "framerate", "0");
	DispatchKeyValue(ent, "spawnflags", "1");
	TeleportEntity(ent, pos, NULL_VECTOR, NULL_VECTOR);
	DispatchSpawn(ent);
	g_PtrParts++;
	return ent;
}

int CreateBeam(const char[] from, const char[] to, const char[] texture, const char[] rgb, float width, float noise, int scroll)
{
	int beam = CreateEntityByName("env_beam");
	if (beam == -1)
		return -1;
	DispatchKeyValue(beam, "LightningStart", from);
	DispatchKeyValue(beam, "LightningEnd", to);
	DispatchKeyValue(beam, "texture", texture);
	DispatchKeyValueFloat(beam, "BoltWidth", width);
	DispatchKeyValueFloat(beam, "NoiseAmplitude", noise);
	DispatchKeyValue(beam, "life", "0");
	DispatchKeyValue(beam, "StrikeTime", "0");
	DispatchKeyValue(beam, "renderamt", "255");
	DispatchKeyValue(beam, "rendercolor", rgb);
	DispatchKeyValueFloat(beam, "TextureScroll", float(scroll));
	DispatchKeyValue(beam, "Radius", "4096");
	DispatchKeyValue(beam, "damage", "0");
	DispatchKeyValue(beam, "TouchType", "0");
	DispatchKeyValue(beam, "spawnflags", "0");
	DispatchSpawn(beam);
	ActivateEntity(beam);
	AcceptEntityInput(beam, "TurnOn");
	g_PtrParts++;
	return beam;
}

int CreateLight(const float pos[3], const int color[4])
{
	int light = CreateEntityByName("light_dynamic");
	if (light == -1)
		return -1;
	char rgb[24];
	Format(rgb, sizeof(rgb), "%d %d %d 255", color[0], color[1], color[2]);
	DispatchKeyValue(light, "_light", rgb);
	DispatchKeyValue(light, "brightness", "5");
	DispatchKeyValueFloat(light, "spotlight_radius", 0.0);
	DispatchKeyValueFloat(light, "distance", 110.0);
	DispatchKeyValue(light, "style", "0");
	TeleportEntity(light, pos, NULL_VECTOR, NULL_VECTOR);
	DispatchSpawn(light);
	AcceptEntityInput(light, "TurnOn");
	g_PtrParts++;
	return light;
}

void RemovePointer(int client)
{
	bool had = false;
	for (int i = 0; i < PART_COUNT; i++)
	{
		int ent = RefToEnt(g_Ptr[client][i]);
		if (ent != -1)
		{
			AcceptEntityInput(ent, "Kill");
			g_PtrParts--;
			had = true;
		}
		g_Ptr[client][i] = INVALID_ENT_REFERENCE;
	}
	if (had && IsClientInGame(client))
		StopSound(client, HUM_CHANNEL, SND_HUM);
}

void ForgetPointers()
{
	for (int c = 0; c <= MAXPLAYERS; c++)
		for (int i = 0; i < PART_COUNT; i++)
			g_Ptr[c][i] = INVALID_ENT_REFERENCE;
	g_PtrParts = 0;
}

// Entity index for a reference, or -1. Never returns the world or a player.
int RefToEnt(int ref)
{
	if (ref == INVALID_ENT_REFERENCE)
		return -1;
	int ent = EntRefToEntIndex(ref);
	return ent > MaxClients ? ent : -1;
}

// ----------------------------------------------------------------------------
// Painting: the aim point is checked every tick, and straight stretches become one piece
// (a new piece starts at a bend of more than 10 degrees, or every 0.1 s), so curves are smooth
// and long straight lines cost one effect instead of dozens.
// ----------------------------------------------------------------------------
void Paint(int client, const float hit[3], const int color[4], bool pressedNow)
{
	float now = GetGameTime();
	if (pressedNow || !g_Drawing[client])
	{
		g_Stroke[client] = ++g_StrokeId;
		StartPiece(client, hit, color, now);
		return;
	}
	float dist = GetVectorDistance(g_LastPaint[client], hit);
	if (dist < PAINT_MIN_STEP)
		return;
	if (dist > PAINT_MAX_JUMP)
	{
		// Aim jumped (across a gap or onto another wall): finish and start a new stroke here.
		FlushPiece(client);
		g_Stroke[client] = ++g_StrokeId;
		StartPiece(client, hit, color, now);
		return;
	}

	bool bend = false;
	if (GetVectorDistance(g_Anchor[client], g_LastPaint[client]) > 1.0)
	{
		float d1[3], d2[3];
		MakeVectorFromPoints(g_Anchor[client], g_LastPaint[client], d1);
		MakeVectorFromPoints(g_LastPaint[client], hit, d2);
		NormalizeVector(d1, d1);
		NormalizeVector(d2, d2);
		bend = GetVectorDotProduct(d1, d2) < PAINT_BEND;
	}
	if (bend || now - g_AnchorTime[client] >= PAINT_PIECE_TIME)
	{
		FlushPiece(client);
		StartPiece(client, g_LastPaint[client], color, now);
	}
	g_LastPaint[client] = hit;
}

void StartPiece(int client, const float at[3], const int color[4], float now)
{
	g_Anchor[client] = at;
	g_LastPaint[client] = at;
	g_AnchorTime[client] = now;
	g_AnchorColor[client] = color;
	g_Drawing[client] = true;
}

void FlushPiece(int client)
{
	if (g_Drawing[client] && GetVectorDistance(g_Anchor[client], g_LastPaint[client]) >= 2.0)
		AddSegment(g_Anchor[client], g_LastPaint[client], g_AnchorColor[client], g_Stroke[client]);
}

void EndStroke(int client)
{
	if (client == g_Warden && g_PaintMode)
		FlushPiece(client);
	g_Drawing[client] = false;
}

void AddSegment(const float a[3], const float b[3], const int color[4], int stroke)
{
	Segment seg;
	seg.a = a;
	seg.b = b;
	seg.color = color;
	seg.stroke = stroke;
	seg.lastSend = 0.0;   // sent on the next tick
	seg.lastLife = PAINT_LIFE;
	seg.nextDue = 0.0;
	seg.born = GetGameTime();
	seg.fadeStep = -1;
	while (g_Segments.Length >= g_cvMaxSegments.IntValue)
		g_Segments.Erase(0);
	g_Segments.PushArray(seg);
}

bool TraceAim(int client, const float eye[3], const float ang[3], float hit[3], float normal[3] = NULL_VECTOR)
{
	Handle tr = TR_TraceRayFilterEx(eye, ang, MASK_SHOT, RayType_Infinite, Filter_NoPlayers, client);
	bool ok = TR_DidHit(tr);
	if (ok)
	{
		TR_GetEndPosition(hit, tr);
		if (!IsNullVector(normal))
			TR_GetPlaneNormal(tr, normal);
	}
	delete tr;
	return ok;
}

public bool Filter_NoPlayers(int entity, int mask, any data)
{
	return entity > MaxClients;
}

void HueToRgb(float hue, int color[4])
{
	float h = hue - 360.0 * RoundToFloor(hue / 360.0);
	float x = 1.0 - FloatAbs(FloatFraction(h / 120.0) * 2.0 - 1.0);   // 0..1..0 over each 120 degrees
	float r, g, b;
	if (h < 60.0)       { r = 1.0; g = x;   b = 0.0; }
	else if (h < 120.0) { r = x;   g = 1.0; b = 0.0; }
	else if (h < 180.0) { r = 0.0; g = 1.0; b = x;   }
	else if (h < 240.0) { r = 0.0; g = x;   b = 1.0; }
	else if (h < 300.0) { r = x;   g = 0.0; b = 1.0; }
	else                { r = 1.0; g = 0.0; b = x;   }
	color[0] = RoundToNearest(r * 255.0);
	color[1] = RoundToNearest(g * 255.0);
	color[2] = RoundToNearest(b * 255.0);
}

// ----------------------------------------------------------------------------
// Circles
// ----------------------------------------------------------------------------
void DropCircle(int client)
{
	float eye[3], ang[3], hit[3];
	GetClientEyePosition(client, eye);
	GetClientEyeAngles(client, ang);
	if (!TraceAim(client, eye, ang, hit))
	{
		PrintToChat(client, "%s Aim at the floor to place a circle.", TAG);
		return;
	}
	// Drop it onto the floor below the aim point (aiming at a wall still works).
	float down[3] = { 90.0, 0.0, 0.0 };
	float above[3];
	above = hit;
	above[2] += 8.0;
	float floor[3];
	Handle tr = TR_TraceRayFilterEx(above, down, MASK_SOLID_BRUSHONLY, RayType_Infinite, Filter_NoPlayers, client);
	if (TR_DidHit(tr))
		TR_GetEndPosition(floor, tr);
	else
		floor = hit;
	delete tr;
	floor[2] += 6.0;

	int idx = g_LaserColor;
	int color[4];
	CurrentColor(color);
	g_Circles[idx].active = true;
	g_Circles[idx].pos = floor;
	g_Circles[idx].radius = g_SizeRadius[g_CircleSize];
	g_Circles[idx].color = color;
	g_Circles[idx].lastSend = 0.0;
	g_Circles[idx].nextDue = 0.0;
	g_Circles[idx].nextPing = 0.0;
	g_Circles[idx].born = GetGameTime();
	g_Circles[idx].fadeStep = -1;
	PrintToChatAll("%s The warden placed a \x07%s%s circle\x01.", TAG, g_ColorHex[idx], g_ColorNames[idx]);
	if (g_cvSound.BoolValue)
		EmitSoundToAll(SND_CIRCLE, SOUND_FROM_WORLD, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.7, SNDPITCH_NORMAL, -1, floor);
}

// ----------------------------------------------------------------------------
// Menu: short and flat. Color, style and size change by pressing the same key again.
// ----------------------------------------------------------------------------
public Action Cmd_LaserMenu(int client, int args)
{
	if (client == 0)
		return Plugin_Handled;
	if (client == g_Deputy && client != g_Warden)
	{
		PrintToChat(client, "%s You are the deputy: hold \x07FFD966E\x01 (or +jblaser) to point. Painting and circles are for the warden.", TAG);
		return Plugin_Handled;
	}
	if (client != g_Warden)
	{
		PrintToChat(client, "%s Only the warden has the laser. A guard can type \x07FFD966!w\x01.", TAG);
		return Plugin_Handled;
	}
	ShowLaserMenu(client);
	return Plugin_Handled;
}

void ShowLaserMenu(int client)
{
	Menu menu = new Menu(LaserMenuHandler);
	menu.SetTitle("Warden laser\n ");
	char item[48];
	Format(item, sizeof(item), "Paint: %s", g_PaintMode ? "ON" : "off");
	menu.AddItem("mode", item);
	Format(item, sizeof(item), "Color: %s", g_ColorNames[g_LaserColor]);
	menu.AddItem("color", item);
	Format(item, sizeof(item), "Style: %s", g_StyleNames[g_LaserStyle]);
	menu.AddItem("style", item);
	Format(item, sizeof(item), "Circle here (%s)", g_SizeNames[g_CircleSize]);
	menu.AddItem("circle", item);
	Format(item, sizeof(item), "Keep drawings: %s", g_KeepDrawings ? "ON" : "off");
	menu.AddItem("keep", item);
	menu.AddItem("undo", "Undo", g_Segments.Length ? ITEMDRAW_DEFAULT : ITEMDRAW_DISABLED);
	menu.AddItem("clear", "Clear all");
	menu.AddItem("more", "More...");
	menu.Pagination = MENU_NO_PAGINATION;
	menu.ExitButton = true;
	menu.Display(client, 30);
}

public int LaserMenuHandler(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
	{
		delete menu;
		return 0;
	}
	if (action != MenuAction_Select || client != g_Warden)
		return 0;

	char info[16];
	menu.GetItem(item, info, sizeof(info));
	if (StrEqual(info, "mode"))
	{
		EndStroke(client);
		g_PaintMode = !g_PaintMode;
	}
	else if (StrEqual(info, "color"))
		g_LaserColor = (g_LaserColor + 1) % NUM_COLORS;
	else if (StrEqual(info, "style"))
	{
		g_LaserStyle = (g_LaserStyle + 1) % NUM_STYLES;
		RemovePointer(client);   // rebuilt with the new look on the next tick, if still held
	}
	else if (StrEqual(info, "circle"))
		DropCircle(client);
	else if (StrEqual(info, "keep"))
		SetKeepDrawings(!g_KeepDrawings);
	else if (StrEqual(info, "undo"))
		UndoStroke();
	else if (StrEqual(info, "clear"))
	{
		ClearDrawings();
		ClearCircles();
	}
	else if (StrEqual(info, "more"))
	{
		ShowMoreMenu(client);
		return 0;
	}
	ShowLaserMenu(client);
	return 0;
}

void ShowMoreMenu(int client)
{
	Menu menu = new Menu(MoreMenuHandler);
	menu.SetTitle("Warden laser\n ");
	char item[48], deputy[MAX_NAME_LENGTH] = "nobody";
	if (g_Deputy != 0)
		GetClientName(g_Deputy, deputy, sizeof(deputy));
	Format(item, sizeof(item), "Circle size: %s", g_SizeNames[g_CircleSize]);
	menu.AddItem("size", item);
	Format(item, sizeof(item), "Laser on E: %s", g_UseKeyOn ? "ON" : "off (+jblaser)");
	menu.AddItem("key", item);
	Format(item, sizeof(item), "Deputy: %s", deputy);
	menu.AddItem("deputy", item);
	menu.ExitBackButton = true;
	menu.Display(client, 30);
}

public int MoreMenuHandler(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Cancel && item == MenuCancel_ExitBack && client == g_Warden)
		ShowLaserMenu(client);
	else if (action == MenuAction_Select && client == g_Warden)
	{
		char info[16];
		menu.GetItem(item, info, sizeof(info));
		if (StrEqual(info, "size"))
			g_CircleSize = (g_CircleSize + 1) % 3;
		else if (StrEqual(info, "key"))
			g_UseKeyOn = !g_UseKeyOn;
		else if (StrEqual(info, "deputy"))
		{
			ShowDeputyMenu(client);
			return 0;
		}
		ShowMoreMenu(client);
	}
	return 0;
}

void UndoStroke()
{
	int n = g_Segments.Length;
	if (n == 0)
		return;
	Segment seg;
	g_Segments.GetArray(n - 1, seg);
	int stroke = seg.stroke;
	for (int i = n - 1; i >= 0; i--)
	{
		g_Segments.GetArray(i, seg);
		if (seg.stroke == stroke)
			g_Segments.Erase(i);
	}
	g_SendCursor = 0;
	// Pieces already on screen disappear within PAINT_LIFE (1 s).
}

void ShowDeputyMenu(int client)
{
	Menu menu = new Menu(DeputyMenuHandler);
	menu.SetTitle("Deputy (white pointer)\n ");
	menu.AddItem("0", "Nobody", g_Deputy == 0 ? ITEMDRAW_DISABLED : ITEMDRAW_DEFAULT);
	char info[12], name[MAX_NAME_LENGTH];
	for (int i = 1; i <= MaxClients; i++)
	{
		if (i == g_Warden || !IsClientInGame(i) || !IsPlayerAlive(i) || GetClientTeam(i) != CS_TEAM_CT)
			continue;
		IntToString(GetClientUserId(i), info, sizeof(info));
		GetClientName(i, name, sizeof(name));
		menu.AddItem(info, name, i == g_Deputy ? ITEMDRAW_DISABLED : ITEMDRAW_DEFAULT);
	}
	menu.ExitBackButton = true;
	menu.Display(client, 20);
}

public int DeputyMenuHandler(Menu menu, MenuAction action, int client, int item)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_Cancel && item == MenuCancel_ExitBack && client == g_Warden)
		ShowMoreMenu(client);
	else if (action == MenuAction_Select && client == g_Warden)
	{
		char info[12];
		menu.GetItem(item, info, sizeof(info));
		int target = GetClientOfUserId(StringToInt(info));
		if (StringToInt(info) == 0)
		{
			g_Deputy = 0;
			PrintToChatAll("%s The warden has no deputy now.", TAG);
		}
		else if (CanBeWarden(target))
		{
			g_Deputy = target;
			PrintToChatAll("%s \x07FFD966%N\x01 is the deputy and can use the pointer.", TAG, target);
			PrintToChat(target, "%s Hold \x07FFD966E\x01 (or +jblaser) to point.", TAG);
		}
		ShowMoreMenu(client);
	}
	return 0;
}

// ----------------------------------------------------------------------------
// Commands
// ----------------------------------------------------------------------------
public Action Cmd_PlusLaser(int client, int args)
{
	if (client > 0)
		g_PlusLaser[client] = true;
	return Plugin_Handled;
}

public Action Cmd_MinusLaser(int client, int args)
{
	if (client > 0)
		g_PlusLaser[client] = false;
	return Plugin_Handled;
}

int FirstPlayer()
{
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && IsPlayerAlive(i) && IsFakeClient(i))
			return i;
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && IsPlayerAlive(i))
			return i;
	return 0;
}

public Action Cmd_TestPoint(int args)
{
	char arg[16];
	GetCmdArg(1, arg, sizeof(arg));
	int client = GetClientOfUserId(StringToInt(arg));
	if (client == 0)
	{
		PrintToServer("jb_laser_test_point: no player with userid %s", arg);
		return Plugin_Handled;
	}
	g_ForcePoint[client] = !g_ForcePoint[client];
	PrintToServer("jb_laser_test_point: %N %s", client, g_ForcePoint[client] ? "on" : "off");
	return Plugin_Handled;
}

// jb_laser_test_paint <pieces> [ms]: a rainbow spiral around the first player. With ms, pieces are
// added one at a time that far apart, the way real drawing produces them; without, all at once.
int g_TestLeft, g_TestIndex, g_TestStroke;
float g_TestCenter[3], g_TestInterval, g_TestNext;

public Action Cmd_TestPaint(int args)
{
	int pieces = GetCmdArgInt(1);
	int who = FirstPlayer();
	if (pieces <= 0 || who == 0)
	{
		PrintToServer("jb_laser_test_paint <pieces> [ms]: needs a living player");
		return Plugin_Handled;
	}
	GetClientAbsOrigin(who, g_TestCenter);
	g_TestStroke = ++g_StrokeId;
	g_TestIndex = 0;
	g_TestInterval = args >= 2 ? GetCmdArgFloat(2) / 1000.0 : 0.0;
	g_TestNext = GetGameTime();
	if (g_TestInterval <= 0.0)
	{
		for (int i = 0; i < pieces; i++)
			AddTestPiece();
		g_TestLeft = 0;
	}
	else
		g_TestLeft = pieces;
	PrintToServer("jb_laser_test_paint: %d pieces around %N%s", pieces, who, g_TestInterval > 0.0 ? " (over time)" : "");
	return Plugin_Handled;
}

void AddTestPiece()
{
	int i = g_TestIndex++;
	float a[3], b[3];
	float t0 = float(i) * 0.35, t1 = float(i + 1) * 0.35;
	float r0 = 40.0 + float(i) * 0.8, r1 = 40.0 + float(i + 1) * 0.8;
	a[0] = g_TestCenter[0] + Cosine(t0) * r0; a[1] = g_TestCenter[1] + Sine(t0) * r0; a[2] = g_TestCenter[2] + 4.0;
	b[0] = g_TestCenter[0] + Cosine(t1) * r1; b[1] = g_TestCenter[1] + Sine(t1) * r1; b[2] = g_TestCenter[2] + 4.0;
	int color[4];
	HueToRgb(float(i) * 6.0, color);
	color[3] = 255;
	AddSegment(a, b, color, g_TestStroke);
}

void TestPaintTick(float now)
{
	while (g_TestLeft > 0 && now >= g_TestNext)
	{
		AddTestPiece();
		g_TestLeft--;
		g_TestNext += g_TestInterval;
	}
}

public Action Cmd_TestCircles(int args)
{
	int who = FirstPlayer();
	if (who == 0)
	{
		PrintToServer("jb_laser_test_circles: needs a living player");
		return Plugin_Handled;
	}
	float center[3];
	GetClientAbsOrigin(who, center);
	for (int i = 0; i < NUM_COLORS; i++)
	{
		g_Circles[i].active = true;
		g_Circles[i].pos[0] = center[0] + Cosine(float(i) * 0.628) * 300.0;
		g_Circles[i].pos[1] = center[1] + Sine(float(i) * 0.628) * 300.0;
		g_Circles[i].pos[2] = center[2] + 6.0;
		g_Circles[i].radius = 80.0;
		g_Circles[i].color[0] = g_Colors[i][0];
		g_Circles[i].color[1] = g_Colors[i][1];
		g_Circles[i].color[2] = g_Colors[i][2];
		g_Circles[i].color[3] = 255;
		g_Circles[i].lastSend = 0.0;
		g_Circles[i].nextDue = 0.0;
		g_Circles[i].nextPing = 0.0;
		g_Circles[i].born = GetGameTime();
		g_Circles[i].fadeStep = -1;
	}
	PrintToServer("jb_laser_test_circles: %d circles around %N", NUM_COLORS, who);
	return Plugin_Handled;
}

public Action Cmd_TestKeep(int args)
{
	SetKeepDrawings(!g_KeepDrawings);
	PrintToServer("jb_laser_test_keep: keep drawings %s", g_KeepDrawings ? "on" : "off");
	return Plugin_Handled;
}

public Action Cmd_TestPaintMode(int args)
{
	g_PaintMode = !g_PaintMode;
	PrintToServer("jb_laser_test_paintmode: paint %s", g_PaintMode ? "on" : "off");
	return Plugin_Handled;
}

public Action Cmd_TestClear(int args)
{
	ClearDrawings();
	ClearCircles();
	PrintToServer("jb_laser_test_clear: cleared");
	return Plugin_Handled;
}

void Laser_PrintStatus()
{
	int circles = 0, fading = 0;
	int circlesFading = 0;
	for (int i = 0; i < NUM_COLORS; i++)
	{
		if (g_Circles[i].active)
			circles++;
		if (g_Circles[i].active && g_Circles[i].fadeStep >= 0)
			circlesFading++;
	}
	Segment seg;
	for (int i = 0; i < g_Segments.Length; i++)
	{
		g_Segments.GetArray(i, seg);
		if (seg.fadeStep >= 0)
			fading++;
	}
	char deputy[MAX_NAME_LENGTH] = "none";
	if (g_Deputy != 0)
		GetClientName(g_Deputy, deputy, sizeof(deputy));
	PrintToServer("jb_laser deputy=%s mode=%s keep=%d style=%s color=%s pointer_parts=%d pointer_updates_last_second=%d segments=%d fading=%d circles=%d circles_fading=%d budget_per_tick=%d sent_last_second=%d peak_second=%d peak_tick=%d deferred=%d line_gaps=%d ring_gaps=%d worst_late=%.3f worst_frame_gap=%.3f",
		deputy, g_PaintMode ? "paint" : "point", g_KeepDrawings, g_StyleNames[g_LaserStyle], g_ColorNames[g_LaserColor], g_PtrParts, g_PtrUpdatesLastSecond,
		g_Segments.Length, fading, circles, circlesFading, g_cvBudget.IntValue, g_LastSecond, g_PeakSecond, g_PeakTick, g_Deferred, g_Gaps, g_RingGaps, g_WorstAge, g_WorstFrameGap);
}
