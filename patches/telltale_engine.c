// Universal Telltale Tool (32-bit Mac) Engine Patch:
// Automatically detects Telltale Tool games (The Walking Dead S1/S2/400 Days/Michonne,
// The Wolf Among Us, Tales from the Borderlands, Game of Thrones, Back to the Future, etc.)
// via Mach-O symbol discovery & dynamic call-site scanning (zero hardcoded offsets/hashes!).
//
// Features enabled universally:
//   - Shadow map upgrade (512 -> 1024) + GLSL PCF fix + micro-draw foliage batcher
//   - 3D-world vs UI split capture (MetalFX / AA / FG on 3D only, crisp UI)
//   - True 3D-only Render Scale (35%..100%)
//   - Metal FXAA replacing legacy GL FXAA + Full Mac Screen (no letterbox)
//   - In-game Graphics Settings menu injection (when pane_Graphics is present)
//   - Automatic legal/logo intro & start-pane skip (disable with MAC32_SKIP_INTRO=0)
#include <CoreFoundation/CoreFoundation.h>
#include "../src/patches.h"
#include "../src/metal_present.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LUA_GLOBALSINDEX (-10002)

static g32 fn_get_state;
static g32 fn_lua_gettop;
static g32 fn_lua_settop;
static g32 fn_lua_pushcclosure;
static g32 fn_lua_setfield;
static g32 fn_lua_getfield;
static g32 fn_lua_setglobal;
static g32 fn_lua_getglobal;
static g32 fn_lua_pushinteger;
static g32 fn_lua_pushboolean;
static g32 fn_lua_tointeger;
static g32 fn_lua_toboolean;
static g32 fn_lua_tolstring;
static g32 fn_luaL_loadstring;
static g32 fn_lua_pcall;
static g32 fn_lua_pcallk;
static int g_lua_ready = 0;
static g32 fn_clear_letterboxes;
static g32 fn_ae_end_frame;
static g32 fn_get_backbuf_res;
static g32 fn_get_viewport;
static g32 fn_ae_release_all;
static g32 fn_ae_prepare_sizes;
static g32 fn_toggle_windowed;
static g32 sym_fxaa_flag;
static g32 sym_force_aspect;
static uint8_t g_game_aa_pref = 1;
static int g_have_game_aa_pref = 0;

static g32 g_hooked_L = 0;
static int g_hook_tick = 0;
static int g_intro_done = 0;
static int g_scale_vp = 0;
static int g_need_ae_reinit = 0;

static void scale_3d_dims(uint32_t *w, uint32_t *h)
{
	int pct = m32_metal_get_render_scale();
	if (pct >= 100 || !w || !h || *w == 0 || *h == 0) {
		if (w && h && *w > 0 && *h > 0) m32_metal_set_3d_size((int)*w, (int)*h);
		return;
	}
	uint32_t origW = *w, origH = *h;
	uint32_t sw = ((origW * (uint32_t)pct) / 100u) & ~3u;
	if (sw < 320) sw = 320;
	if (sw > origW) sw = origW;
	uint32_t sh = (uint32_t)((((uint64_t)sw * (uint64_t)origH) + (origW / 2u)) / origW) & ~1u;
	if (sh < 200) sh = 200;
	if (sh > origH) sh = origH;
	*w = sw;
	*h = sh;
	m32_metal_set_3d_size((int)sw, (int)sh);
}

static void l_get_3d_backbuf_res(uint32_t *args, struct hres *r)
{
	(void)r;
	if (fn_get_backbuf_res) gcall(fn_get_backbuf_res, 2, A(0), A(1));
	if (A(0) && A(1)) scale_3d_dims((uint32_t *)G2H(A(0)), (uint32_t *)G2H(A(1)));
}
static struct hfn h_get_3d_backbuf_res = R("TWD_Get3DBackBufRes", l_get_3d_backbuf_res);

static void l_get_3d_viewport(uint32_t *args, struct hres *r)
{
	(void)r;
	g_scale_vp = 1;
	if (fn_get_viewport) gcall(fn_get_viewport, 2, A(0), A(1));
	g_scale_vp = 0;
}
static struct hfn h_get_3d_viewport = R("TWD_Get3DViewport", l_get_3d_viewport);

static void l_get_vp_backbuf_res(uint32_t *args, struct hres *r)
{
	(void)r;
	if (fn_get_backbuf_res) gcall(fn_get_backbuf_res, 2, A(0), A(1));
	if (g_scale_vp && A(0) && A(1)) scale_3d_dims((uint32_t *)G2H(A(0)), (uint32_t *)G2H(A(1)));
}
static struct hfn h_get_vp_backbuf_res = R("TWD_GetVPBackBufRes", l_get_vp_backbuf_res);

static void l_get_world_backbuf_res(uint32_t *args, struct hres *r)
{
	(void)r;
	if (fn_get_backbuf_res) gcall(fn_get_backbuf_res, 2, A(0), A(1));
	if (!m32_metal_in_ui_pass() && A(0) && A(1)) scale_3d_dims((uint32_t *)G2H(A(0)), (uint32_t *)G2H(A(1)));
}
static struct hfn h_get_world_backbuf_res = R("TWD_GetWorldBackBufRes", l_get_world_backbuf_res);

static void sync_engine_flags(void)
{
	if (sym_fxaa_flag) {
		uint8_t *p = (uint8_t *)G2H(sym_fxaa_flag);
		if (!g_have_game_aa_pref) {
			g_game_aa_pref = *p;
			g_have_game_aa_pref = 1;
		}
		*p = m32_metal_get_aa() ? 0 : g_game_aa_pref;
	}
	if (sym_force_aspect) {
		uint8_t *p = (uint8_t *)G2H(sym_force_aspect);
		*p = m32_metal_get_full_screen() ? 0 : 1;
	}
}

// Called right after RenderDevice::ClearLetterBoxes inside RenderFX_AfterEffects
// (exact boundary between finished 3D world and UI/HUD/subtitles/cursor scenes).
static void l_post_3d_world(uint32_t *args, struct hres *r)
{
	(void)r;
	if (fn_clear_letterboxes) gcall(fn_clear_letterboxes, 1, A(0));
	m32_metal_capture_3d_world();
}
static struct hfn h_post_3d_world = R("TWD_Post3DWorld", l_post_3d_world);

// Telltale Tool 2013+ (The Wolf Among Us, TWD S2, etc.): called right after
// T3AfterEffectManager::EndFrame() inside GameRender::RenderFrame() before GameWindow::RenderOverlay.
static void l_post_3d_world_ae(uint32_t *args, struct hres *r)
{
	(void)args; (void)r;
	if (fn_ae_end_frame) gcall(fn_ae_end_frame, 0);
	m32_metal_capture_3d_world();
}
static struct hfn h_post_3d_world_ae = R("TTG_Post3DWorldAE", l_post_3d_world_ae);

// Intercept RenderDevice::SetFXAntialiased(bool) so Metal AA cleanly replaces
// the game's legacy GL FXAA without double-blurring.
static void l_set_fx_aa(uint32_t *args, struct hres *r)
{
	(void)r;
	g_game_aa_pref = (uint8_t)((A(0) & 0xff) != 0);
	g_have_game_aa_pref = 1;
	sync_engine_flags();
}
static struct hfn h_set_fx_aa = R("TWD_SetFXAntialiased", l_set_fx_aa);

// ---- Lua C functions bridged to metal_present.m -----------------------------
static void l_get_upscale(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushinteger, 2, A(0), (uint32_t)m32_metal_get_upscale());
	RET(1);
}
static void l_set_upscale(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_tointeger, 2, A(0), 1);
	m32_metal_set_upscale(v);
	RET(0);
}
static void l_get_fg(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushinteger, 2, A(0), (uint32_t)m32_metal_get_fg());
	RET(1);
}
static void l_set_fg(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_tointeger, 2, A(0), 1);
	m32_metal_set_fg(v);
	RET(0);
}
static void l_get_aa(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushboolean, 2, A(0), m32_metal_get_aa());
	RET(1);
}
static void l_set_aa(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_toboolean, 2, A(0), 1);
	m32_metal_set_aa(v);
	sync_engine_flags();
	RET(0);
}
static void l_get_full_screen(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushinteger, 2, A(0), (uint32_t)m32_metal_get_full_screen());
	RET(1);
}
static void l_set_full_screen(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_tointeger, 2, A(0), 1);
	m32_metal_set_full_screen(v);
	sync_engine_flags();
	RET(0);
}
static void l_get_ui_split(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushboolean, 2, A(0), m32_metal_get_ui_split());
	RET(1);
}
static void l_set_ui_split(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_toboolean, 2, A(0), 1);
	m32_metal_set_ui_split(v);
	RET(0);
}
static void l_get_render_scale(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushinteger, 2, A(0), (uint32_t)m32_metal_get_render_scale());
	RET(1);
}
static void l_set_render_scale(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_tointeger, 2, A(0), 1);
	int prev = m32_metal_get_render_scale();
	m32_metal_set_render_scale(v);
	if (m32_metal_get_render_scale() != prev) g_need_ae_reinit = 1;
	RET(0);
}
static void l_get_fps(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushinteger, 2, A(0), (uint32_t)m32_metal_get_fps_limit());
	RET(1);
}
static void l_set_fps(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_tointeger, 2, A(0), 1);
	m32_metal_set_fps_limit(v);
	RET(0);
}
static void l_get_hud(uint32_t *args, struct hres *r)
{
	gcall(fn_lua_pushboolean, 2, A(0), m32_metal_get_hud());
	RET(1);
}
static void l_set_hud(uint32_t *args, struct hres *r)
{
	int v = (int)gcall(fn_lua_toboolean, 2, A(0), 1);
	m32_metal_set_hud(v);
	RET(0);
}
static void l_save_conf(uint32_t *args, struct hres *r)
{
	(void)args;
	m32_metal_save_conf();
	RET(0);
}
static void l_log(uint32_t *args, struct hres *r)
{
	g32 s = (g32)gcall(fn_lua_tolstring, 3, A(0), 1, 0);
	if (s) fprintf(stderr, "[mac32-menu] %s\n", (const char *)G2H(s));
	RET(0);
}

static struct hfn h_get_upscale = R("Mac32_GetUpscale", l_get_upscale);
static struct hfn h_set_upscale = R("Mac32_SetUpscale", l_set_upscale);
static struct hfn h_get_fg      = R("Mac32_GetFrameGen", l_get_fg);
static struct hfn h_set_fg      = R("Mac32_SetFrameGen", l_set_fg);
static struct hfn h_get_aa      = R("Mac32_GetMetalAA", l_get_aa);
static struct hfn h_set_aa      = R("Mac32_SetMetalAA", l_set_aa);
static struct hfn h_get_fs      = R("Mac32_GetFullScreen", l_get_full_screen);
static struct hfn h_set_fs      = R("Mac32_SetFullScreen", l_set_full_screen);
static struct hfn h_get_ui      = R("Mac32_GetUiSplit", l_get_ui_split);
static struct hfn h_set_ui      = R("Mac32_SetUiSplit", l_set_ui_split);
static struct hfn h_get_rs      = R("Mac32_GetRenderScale", l_get_render_scale);
static struct hfn h_set_rs      = R("Mac32_SetRenderScale", l_set_render_scale);
static struct hfn h_get_fps     = R("Mac32_GetFpsLimit", l_get_fps);
static struct hfn h_set_fps     = R("Mac32_SetFpsLimit", l_set_fps);
static struct hfn h_get_hud     = R("Mac32_GetHud", l_get_hud);
static struct hfn h_set_hud     = R("Mac32_SetHud", l_set_hud);
static struct hfn h_save_conf   = R("Mac32_SaveConfig", l_save_conf);
static struct hfn h_log         = R("Mac32_Log", l_log);

static void lua_get_global_var(g32 L, const char *name)
{
	g32 gname = gstrdup(name);
	if (fn_lua_getglobal) gcall(fn_lua_getglobal, 2, L, gname);
	else gcall(fn_lua_getfield, 3, L, (uint32_t)LUA_GLOBALSINDEX, gname);
	gfree(gname);
}

static void lua_set_global_var(g32 L, const char *name)
{
	g32 gname = gstrdup(name);
	if (fn_lua_setglobal) gcall(fn_lua_setglobal, 2, L, gname);
	else gcall(fn_lua_setfield, 3, L, (uint32_t)LUA_GLOBALSINDEX, gname);
	gfree(gname);
}

static void reg_lua_fn(g32 L, const char *name, struct hfn *h)
{
	g32 stub = hfn_stub(h);
	gcall(fn_lua_pushcclosure, 3, L, stub, 0);
	lua_set_global_var(L, name);
}

static int run_lua(g32 L, const char *code)
{
	int top = (int)gcall(fn_lua_gettop, 1, L);
	g32 gcode = gstrdup(code);
	int rc = (int)gcall(fn_luaL_loadstring, 2, L, gcode);
	gfree(gcode);
	if (rc == 0) {
		if (fn_lua_pcall) rc = (int)gcall(fn_lua_pcall, 4, L, 0, 0, 0);
		else if (fn_lua_pcallk) rc = (int)gcall(fn_lua_pcallk, 6, L, 0, 0, 0, 0, 0);
	}
	if (rc != 0) {
		g32 err = (g32)gcall(fn_lua_tolstring, 3, L, (uint32_t)-1, 0);
		fprintf(stderr, "[mac32] telltale-lua error (%d): %s\n", rc, err ? (const char *)G2H(err) : "?");
	}
	gcall(fn_lua_settop, 2, L, (uint32_t)top);
	return rc == 0;
}

// Embedded Lua patch that hooks pane_Graphics once it exists in _G.
// Clones the Resolution row's 3D UI agents for MetalFX Upscaler, Frame
// Generation, FPS Limit, and Performance HUD, compacts vertical spacing so
// all 12 rows + Apply/Cancel fit cleanly, and integrates mouse, keyboard,
// Apply (saves to .conf), and Cancel (reverts).
static const char *kInstallMenuLua =
"if type(pane_Graphics) ~= 'table' or type(pane_Graphics.Initialize) ~= 'function' then return end\n"
"if _G._mac32_gfx_hooked and _G._mac32_our_open == pane_Graphics.Open then return end\n"
"_G._mac32_gfx_hooked = true\n"
"\n"
"local FPS_VALS   = { 0, 30, 40, 60, 90, 120 }\n"
"local FPS_LABELS = { 'UNLIMITED', '30 FPS', '40 FPS', '60 FPS', '90 FPS', '120 FPS' }\n"
"local RS_VALS    = { 100, 75, 67, 50, 35 }\n"
"local RS_LABELS  = { '100% NATIVE', '75% QUALITY', '67% BALANCED', '50% PERF', '35% ULTRA PERF' }\n"
"\n"
"local function fps_to_idx(v)\n"
"  for i, f in ipairs(FPS_VALS) do if f == v then return i end end\n"
"  return 1\n"
"end\n"
"local function rs_to_idx(v)\n"
"  for i, r in ipairs(RS_VALS) do if r == v then return i end end\n"
"  return 1\n"
"end\n"
"\n"
"local CUSTOM_ORDER = { 'MetalFX', 'RenderScale', 'MetalAA', 'FrameGen', 'Metal3DOnly', 'FullMacScreen', 'FpsLimit', 'PerfHud' }\n"
"local CUSTOM_DEFS = {\n"
"  MetalFX = {\n"
"    label = 'METALFX UPSCALER',\n"
"    min = 0, max = 3,\n"
"    get = function()\n"
"      local m = Mac32_GetUpscale()\n"
"      if m == 2 then return 1 elseif m == 1 then return 2 elseif m == 3 then return 3 else return 0 end\n"
"    end,\n"
"    set = function(v)\n"
"      if v == 1 then Mac32_SetUpscale(2) elseif v == 2 then Mac32_SetUpscale(1) elseif v == 3 then Mac32_SetUpscale(3) else Mac32_SetUpscale(0) end\n"
"    end,\n"
"    fmt = function(v)\n"
"      if v == 1 then return '1.25X PERF' elseif v == 2 then return '1.5X BALANCED' elseif v == 3 then return '2X NATIVE' else return 'OFF' end\n"
"    end,\n"
"  },\n"
"  RenderScale = {\n"
"    label = '3D RENDER SCALE',\n"
"    min = 1, max = #RS_VALS,\n"
"    get = function() return rs_to_idx(Mac32_GetRenderScale()) end,\n"
"    set = function(v) Mac32_SetRenderScale(RS_VALS[v] or 100) end,\n"
"    fmt = function(v) return RS_LABELS[v] or '100% NATIVE' end,\n"
"  },\n"
"  MetalAA = {\n"
"    label = 'METAL ANTI-ALIASING',\n"
"    min = 0, max = 1,\n"
"    get = function() return Mac32_GetMetalAA() and 1 or 0 end,\n"
"    set = function(v) Mac32_SetMetalAA(v ~= 0) end,\n"
"    fmt = function(v) return v ~= 0 and 'ON' or 'OFF' end,\n"
"  },\n"
"  FrameGen = {\n"
"    label = 'FRAME GENERATION',\n"
"    min = 0, max = 2,\n"
"    get = function() return Mac32_GetFrameGen() end,\n"
"    set = function(v) Mac32_SetFrameGen(v) end,\n"
"    fmt = function(v)\n"
"      if v == 1 then return '2X FAST' elseif v == 2 then return '2X QUALITY' else return 'OFF' end\n"
"    end,\n"
"  },\n"
"  Metal3DOnly = {\n"
"    label = 'METAL 3D ONLY',\n"
"    min = 0, max = 1,\n"
"    get = function() return Mac32_GetUiSplit() and 1 or 0 end,\n"
"    set = function(v) Mac32_SetUiSplit(v ~= 0) end,\n"
"    fmt = function(v) return v ~= 0 and 'ON' or 'OFF' end,\n"
"  },\n"
"  FullMacScreen = {\n"
"    label = 'FULL MAC SCREEN',\n"
"    min = 0, max = 2,\n"
"    get = function()\n"
"      local m = Mac32_GetFullScreen()\n"
"      if m == 2 then return 1 elseif m == 1 then return 2 else return 0 end\n"
"    end,\n"
"    set = function(v)\n"
"      if v == 1 then Mac32_SetFullScreen(2) elseif v == 2 then Mac32_SetFullScreen(1) else Mac32_SetFullScreen(0) end\n"
"    end,\n"
"    fmt = function(v)\n"
"      if v == 1 then return 'NO NOTCH' elseif v == 2 then return 'FULL' else return 'OFF' end\n"
"    end,\n"
"  },\n"
"  FpsLimit = {\n"
"    label = 'FPS LIMIT',\n"
"    min = 1, max = #FPS_VALS,\n"
"    get = function() return fps_to_idx(Mac32_GetFpsLimit()) end,\n"
"    set = function(v) Mac32_SetFpsLimit(FPS_VALS[v] or 0) end,\n"
"    fmt = function(v) return FPS_LABELS[v] or 'UNLIMITED' end,\n"
"  },\n"
"  PerfHud = {\n"
"    label = 'PERF HUD',\n"
"    min = 0, max = 1,\n"
"    get = function() return Mac32_GetHud() and 1 or 0 end,\n"
"    set = function(v) Mac32_SetHud(v ~= 0) end,\n"
"    fmt = function(v) return v ~= 0 and 'ON' or 'OFF' end,\n"
"  },\n"
"}\n"
"\n"
"local state = { old = {}, cur = {}, applied = false }\n"
"\n"
"local function scale_text_agent(a, factor)\n"
"  if not a then return end\n"
"  local ok, cur = pcall(AgentGetProperty, a, 'Text Scale')\n"
"  if ok and type(cur) == 'number' and cur > 0 then\n"
"    pcall(AgentSetProperty, a, 'Text Scale', cur * factor)\n"
"  end\n"
"end\n"
"\n"
"local function set_plain_text(a, txt)\n"
"  if not a then return end\n"
"  pcall(AgentSetProperty, a, 'Text Dialog 2.0 Node Name', '')\n"
"  pcall(AgentSetProperty, a, 'Text Dialog 2.0 File', '')\n"
"  pcall(AgentSetProperty, a, 'Text String', txt)\n"
"  if TextSet then pcall(TextSet, a, txt) end\n"
"end\n"
"\n"
"local function update_custom_visual(self, g)\n"
"  local def = CUSTOM_DEFS[g]\n"
"  if not def or not self.mControlGroups or not self.mControlGroups[g] then return end\n"
"  local grp = self.mControlGroups[g]\n"
"  local val = state.cur[g]\n"
"  if val == nil then val = def.get(); state.cur[g] = val end\n"
"  local btn = grp['Button']\n"
"  if btn then set_plain_text(btn, def.fmt(val)) end\n"
"  local la = grp['Arrow Button Left']\n"
"  local ra = grp['Arrow Button Right']\n"
"  local canL = val > def.min\n"
"  local canR = val < def.max\n"
"  if la then\n"
"    if ChorePlay then pcall(ChorePlay, canL and 'ui_menu_settingArrowEnable' or 'ui_menu_settingArrowDisable', 100, 'default', AgentGetName(la)) end\n"
"    if AgentSetSelectable then pcall(AgentSetSelectable, la, canL) end\n"
"  end\n"
"  if ra then\n"
"    if ChorePlay then pcall(ChorePlay, canR and 'ui_menu_settingArrowEnable' or 'ui_menu_settingArrowDisable', 100, 'default', AgentGetName(ra)) end\n"
"    if AgentSetSelectable then pcall(AgentSetSelectable, ra, canR) end\n"
"  end\n"
"end\n"
"\n"
"local function step_custom(self, g, delta, wrap)\n"
"  local def = CUSTOM_DEFS[g]\n"
"  if not def then return end\n"
"  local cur = state.cur[g]\n"
"  if cur == nil then cur = def.get() end\n"
"  local nv = cur + delta\n"
"  if wrap then\n"
"    if nv > def.max then nv = def.min elseif nv < def.min then nv = def.max end\n"
"  else\n"
"    if nv < def.min then nv = def.min elseif nv > def.max then nv = def.max end\n"
"  end\n"
"  if nv ~= cur then\n"
"    state.cur[g] = nv\n"
"    def.set(nv)\n"
"    update_custom_visual(self, g)\n"
"  end\n"
"end\n"
"\n"
"local function clone_agent(tmpl, newName, pos, clearDlog)\n"
"  if not tmpl then return nil end\n"
"  local scene = AgentGetScene(tmpl)\n"
"  local parent = AgentGetParent(tmpl)\n"
"  local rot = AgentGetRot(tmpl)\n"
"  local tp = AgentGetProperties(tmpl)\n"
"  local baseProp = ''\n"
"  local globs = nil\n"
"  if tp and PropertyGetGlobals then\n"
"    local ok, g = pcall(PropertyGetGlobals, tp)\n"
"    if ok and type(g) == 'table' then\n"
"      globs = g\n"
"      if g[1] ~= nil then baseProp = g[1] end\n"
"    end\n"
"  end\n"
"  local ok, na = pcall(AgentCreate, newName, baseProp, pos, rot, scene)\n"
"  if not ok or not na then\n"
"    ok, na = pcall(AgentCreate, newName, '', pos, rot, scene)\n"
"  end\n"
"  if not ok or not na then return nil end\n"
"  if parent then pcall(AgentAttach, na, parent) end\n"
"  pcall(AgentSetPos, na, pos)\n"
"  pcall(AgentSetRot, na, rot)\n"
"  local np = AgentGetProperties(na)\n"
"  if tp and np then\n"
"    if globs and PropertyAddGlobal then\n"
"      for i = 1, #globs do pcall(PropertyAddGlobal, np, globs[i]) end\n"
"    end\n"
"    local okk, keys = pcall(PropertyGetKeys, tp)\n"
"    if okk and type(keys) == 'table' then\n"
"      for _, k in ipairs(keys) do\n"
"        if not (clearDlog and (k == 'Text Dialog 2.0 Node Name' or k == 'Text Dialog 2.0 File')) then\n"
"          local okv, val = pcall(PropertyGet, tp, k)\n"
"          if okv and val ~= nil then pcall(PropertySet, np, k, val) end\n"
"        end\n"
"      end\n"
"    end\n"
"    if clearDlog then\n"
"      pcall(PropertySet, np, 'Text Dialog 2.0 Node Name', '')\n"
"      pcall(PropertySet, np, 'Text Dialog 2.0 File', '')\n"
"    end\n"
"  end\n"
"  return na\n"
"end\n"
"\n"
"local function vec_shift_y(p, dy)\n"
"  if Vector then return Vector(p.x, p.y + dy, p.z) end\n"
"  return { x = p.x, y = p.y + dy, z = p.z }\n"
"end\n"
"\n"
"local orig_Initialize    = pane_Graphics.Initialize\n"
"local orig_Open          = pane_Graphics.Open\n"
"local orig_Close         = pane_Graphics.Close\n"
"local orig_Refresh       = pane_Graphics.Refresh\n"
"local orig_ApplySettings = pane_Graphics.ApplySettings\n"
"local orig_OnLeft        = pane_Graphics.OnLeft\n"
"local orig_OnRight       = pane_Graphics.OnRight\n"
"local orig_OnMouseLUp    = pane_Graphics.OnMouseLUp\n"
"\n"
"local function is_agent_alive(a)\n"
"  if not a then return false end\n"
"  local ok, nm = pcall(AgentGetName, a)\n"
"  if not ok or type(nm) ~= 'string' or nm == '' then return false end\n"
"  if AgentExists then\n"
"    local ok2, ex = pcall(AgentExists, nm)\n"
"    if ok2 then return ex == true end\n"
"  end\n"
"  local ok3, p = pcall(AgentGetPos, a)\n"
"  return ok3 and p ~= nil\n"
"end\n"
"\n"
"local function has_live_custom_rows(self)\n"
"  local grps = self and self.mControlGroups\n"
"  if type(grps) ~= 'table' then return false end\n"
"  for _, g in ipairs(CUSTOM_ORDER) do\n"
"    if not grps[g] or not is_agent_alive(grps[g]['Button']) then return false end\n"
"  end\n"
"  return true\n"
"end\n"
"\n"
"local function inject_rows(self)\n"
"  local ok, err = pcall(function()\n"
"    local grps = self.mControlGroups\n"
"    if type(grps) ~= 'table' or not grps['GraphicsQuality'] or not grps['Resolution'] then return end\n"
"    if has_live_custom_rows(self) then return end\n"
"    for _, g in ipairs(CUSTOM_ORDER) do grps[g] = nil end\n"
"\n"
"    local origRows = {\n"
"      'GraphicsQuality', 'ShadowQuality', 'Aftereffects', 'TextureQuality',\n"
"      'Antialiasing', 'Gamma', 'Fullscreen', 'Resolution'\n"
"    }\n"
"    local topBtn = grps['GraphicsQuality']['Button']\n"
"    local resBtn = grps['Resolution']['Button']\n"
"    if not is_agent_alive(topBtn) or not is_agent_alive(resBtn) then return end\n"
"\n"
"    -- Find each row's container node that holds its Y position\n"
"    local function find_row_anchor(btn)\n"
"      local p = AgentGetParent(btn)\n"
"      if p then\n"
"        local pp = AgentGetPos(p)\n"
"        if pp then return p end\n"
"      end\n"
"      return btn\n"
"    end\n"
"\n"
"    local topAnchor = find_row_anchor(topBtn)\n"
"    local resAnchor = find_row_anchor(resBtn)\n"
"    local yTop = AgentGetPos(topAnchor).y\n"
"    local yRes = AgentGetPos(resAnchor).y\n"
"    -- If immediate parent also has y=0, step one level up\n"
"    if math.abs(yRes - yTop) < 1e-5 then\n"
"      local tp2, rp2 = AgentGetParent(topAnchor), AgentGetParent(resAnchor)\n"
"      if tp2 and rp2 and tp2 ~= rp2 then\n"
"        topAnchor, resAnchor = tp2, rp2\n"
"        yTop, yRes = AgentGetPos(topAnchor).y, AgentGetPos(resAnchor).y\n"
"      end\n"
"    end\n"
"    local origDy = (yRes - yTop) / 7.0\n"
"    if math.abs(origDy) < 1e-5 then return end\n"
"\n"
"    -- Snapshot original row anchors and Y positions\n"
"    local rowAnchors = {}\n"
"    local rowOrigY = {}\n"
"    for i, gname in ipairs(origRows) do\n"
"      local r = grps[gname]\n"
"      if r and r['Button'] then\n"
"        local anc = find_row_anchor(r['Button'])\n"
"        if anc == r['Button'] or (AgentGetParent(anc) and AgentGetParent(anc) ~= AgentGetParent(resAnchor)) then\n"
"          local p2 = AgentGetParent(anc)\n"
"          if p2 and AgentGetParent(p2) == AgentGetParent(resAnchor) then anc = p2 end\n"
"        end\n"
"        rowAnchors[i] = anc\n"
"        rowOrigY[i] = AgentGetPos(anc).y\n"
"      end\n"
"    end\n"
"\n"
"    -- Check if resAnchor is itself one of the roles in Resolution\n"
"    local resAnchorRole = nil\n"
"    for role, a in pairs(grps['Resolution']) do\n"
"      if a == resAnchor then resAnchorRole = role end\n"
"    end\n"
"    local resAnchorOrigPos = AgentGetPos(resAnchor)\n"
"    local resRolesOrigPos = {}\n"
"    for role, a in pairs(grps['Resolution']) do\n"
"      resRolesOrigPos[role] = AgentGetPos(a)\n"
"    end\n"
"\n"
"    -- Compact 16 rows cleanly between the top and bottom divider lines\n"
"    local alreadyScaled = (self._mac32_scaled_top == topBtn)\n"
"    local newDy = alreadyScaled and origDy or (origDy * 0.495)\n"
"    local newYTop = alreadyScaled and yTop or (yTop - origDy * 0.56)\n"
"    local textScaleMul = 0.68\n"
"\n"
"    -- Shift and slightly scale existing 8 rows (once per freshly loaded menu scene)\n"
"    if not alreadyScaled then\n"
"      for i, gname in ipairs(origRows) do\n"
"        local r = grps[gname]\n"
"        local anc = rowAnchors[i]\n"
"        if r and anc and rowOrigY[i] then\n"
"          local targetY = newYTop + (i - 1) * newDy\n"
"          local shiftY = targetY - rowOrigY[i]\n"
"          local ap = AgentGetPos(anc)\n"
"          if ap then AgentSetPos(anc, vec_shift_y(ap, shiftY)) end\n"
"          for _, a in pairs(r) do\n"
"            scale_text_agent(a, textScaleMul)\n"
"          end\n"
"        end\n"
"      end\n"
"      self._mac32_scaled_top = topBtn\n"
"    end\n"
"\n"
"    -- Keep Apply & Back cleanly below the bottom divider line\n"
"    local lastRowY = newYTop + (7 + #CUSTOM_ORDER) * newDy\n"
"    local targetApplyY = lastRowY + newDy * 2.15\n"
"    local applyBtn = (grps['Apply'] and grps['Apply']['Button']) or (grps['Back'] and grps['Back']['Button'])\n"
"    if applyBtn and not alreadyScaled then\n"
"      local oldAY = AgentGetPos(applyBtn).y\n"
"      local aShift = targetApplyY - oldAY\n"
"      for _, bg in ipairs({'Apply', 'Back'}) do\n"
"        if grps[bg] and grps[bg]['Button'] then\n"
"          local bp = AgentGetPos(grps[bg]['Button'])\n"
"          if bp then AgentSetPos(grps[bg]['Button'], vec_shift_y(bp, aShift)) end\n"
"        end\n"
"      end\n"
"    end\n"
"\n"
"    -- Push Apply/Back pane indices down so keyboard/gamepad navigation visits new rows\n"
"    local resPaneIdx = tonumber(AgentGetProperty(resBtn, 'Menu Control - Pane Index')) or 8\n"
"    for _, bg in ipairs({'Apply', 'Back'}) do\n"
"      if grps[bg] then\n"
"        for _, a in pairs(grps[bg]) do\n"
"          local idx = tonumber(AgentGetProperty(a, 'Menu Control - Pane Index'))\n"
"          if idx and idx > resPaneIdx then\n"
"            AgentSetProperty(a, 'Menu Control - Pane Index', idx + #CUSTOM_ORDER)\n"
"          end\n"
"        end\n"
"      end\n"
"    end\n"
"\n"
"    -- Clone 4 new rows from Resolution's row container + child roles\n"
"    for idx, gname in ipairs(CUSTOM_ORDER) do\n"
"      local def = CUSTOM_DEFS[gname]\n"
"      local rowY = newYTop + (7 + idx) * newDy\n"
"      local relShiftY = rowY - yRes\n"
"      local newAnchorPos = vec_shift_y(resAnchorOrigPos, relShiftY)\n"
"      grps[gname] = {}\n"
"\n"
"      local newAnchor = clone_agent(resAnchor, 'ui_menu_mac32_' .. gname .. '_Row', newAnchorPos, false)\n"
"      if resAnchorRole and newAnchor then\n"
"        AgentSetProperty(newAnchor, 'Menu Control - Group', gname)\n"
"        AgentSetProperty(newAnchor, 'Menu Control - Role', resAnchorRole)\n"
"        grps[gname][resAnchorRole] = newAnchor\n"
"        table.insert(self.mControls, newAnchor)\n"
"      end\n"
"\n"
"      -- Clone Button first so Highlight (whose parent is Button) attaches to the new Button!\n"
"      local roleOrder = { 'Button', 'Label', 'Arrow Button Left', 'Arrow Button Right', 'Highlight' }\n"
"      local doneRole = {}\n"
"      local orderedRoles = {}\n"
"      for _, rn in ipairs(roleOrder) do\n"
"        if grps['Resolution'][rn] then table.insert(orderedRoles, rn); doneRole[rn] = true end\n"
"      end\n"
"      for rn, _ in pairs(grps['Resolution']) do\n"
"        if not doneRole[rn] then table.insert(orderedRoles, rn) end\n"
"      end\n"
"\n"
"      for _, role in ipairs(orderedRoles) do\n"
"        local tmpl = grps['Resolution'][role]\n"
"        if role ~= resAnchorRole and tmpl then\n"
"          local origP = resRolesOrigPos[role]\n"
"          local tmplPar = AgentGetParent(tmpl)\n"
"          local clearDlog = (role == 'Button' or role == 'Label')\n"
"          local cname = 'ui_menu_mac32_' .. gname .. '_' .. string.gsub(role, ' ', '')\n"
"          local na = clone_agent(tmpl, cname, origP, clearDlog)\n"
"          if na then\n"
"            if tmplPar == resBtn and grps[gname]['Button'] then\n"
"              pcall(AgentAttach, na, grps[gname]['Button'])\n"
"              pcall(AgentSetPos, na, origP)\n"
"            elseif newAnchor and tmplPar == resAnchor then\n"
"              pcall(AgentAttach, na, newAnchor)\n"
"              pcall(AgentSetPos, na, origP)\n"
"            else\n"
"              pcall(AgentSetPos, na, vec_shift_y(origP, relShiftY))\n"
"            end\n"
"            AgentSetProperty(na, 'Menu Control - Group', gname)\n"
"            AgentSetProperty(na, 'Menu Control - Role', role)\n"
"            if role == 'Button' then\n"
"              AgentSetProperty(na, 'Menu Control - Pane Index', resPaneIdx + idx)\n"
"              set_plain_text(na, def.fmt(def.get()))\n"
"            elseif role == 'Label' then\n"
"              set_plain_text(na, def.label)\n"
"            end\n"
"            grps[gname][role] = na\n"
"            table.insert(self.mControls, na)\n"
"          end\n"
"        end\n"
"      end\n"
"    end\n"
"\n"
"    self.mIndexedControls = Pane_GetIndexedControls(self.mControls)\n"
"    _G._mac32_injected = true\n"
"    Mac32_Log('injected ' .. #CUSTOM_ORDER .. ' Metal/FPS rows into Graphics Settings (' .. #self.mControls .. ' controls)')\n"
"  end)\n"
"  if not ok then Mac32_Log('Initialize hook error: ' .. tostring(err)) end\n"
"end\n"
"\n"
"pane_Graphics.Initialize = function(self, controls, episode)\n"
"  orig_Initialize(self, controls, episode)\n"
"  inject_rows(self)\n"
"end\n"
"\n"
"pane_Graphics.Open = function(self)\n"
"  if type(self.mControlGroups) == 'table' and not has_live_custom_rows(self) then\n"
"    inject_rows(self)\n"
"  end\n"
"  orig_Open(self)\n"
"  state.applied = false\n"
"  for _, g in ipairs(CUSTOM_ORDER) do\n"
"    local v = CUSTOM_DEFS[g].get()\n"
"    state.old[g] = v\n"
"    state.cur[g] = v\n"
"    update_custom_visual(self, g)\n"
"  end\n"
"end\n"
"\n"
"if type(orig_Refresh) == 'function' then\n"
"  pane_Graphics.Refresh = function(self, a, b, c)\n"
"    local res = orig_Refresh(self, a, b, c)\n"
"    if type(self.mControlGroups) == 'table' and not has_live_custom_rows(self) then\n"
"      inject_rows(self)\n"
"    end\n"
"    for _, g in ipairs(CUSTOM_ORDER) do\n"
"      update_custom_visual(self, g)\n"
"    end\n"
"    return res\n"
"  end\n"
"end\n"
"\n"
"if type(orig_ApplySettings) == 'function' then\n"
"  pane_Graphics.ApplySettings = function(self, a, b, c)\n"
"    state.applied = true\n"
"    for _, cg in ipairs(CUSTOM_ORDER) do\n"
"      if state.cur[cg] ~= nil then\n"
"        CUSTOM_DEFS[cg].set(state.cur[cg])\n"
"        state.old[cg] = state.cur[cg]\n"
"      end\n"
"    end\n"
"    Mac32_SaveConfig()\n"
"    return orig_ApplySettings(self, a, b, c)\n"
"  end\n"
"end\n"
"\n"
"pane_Graphics.Close = function(self)\n"
"  if not state.applied then\n"
"    for _, g in ipairs(CUSTOM_ORDER) do\n"
"      if state.old[g] ~= nil and state.old[g] ~= state.cur[g] then\n"
"        CUSTOM_DEFS[g].set(state.old[g])\n"
"        state.cur[g] = state.old[g]\n"
"      end\n"
"    end\n"
"  end\n"
"  orig_Close(self)\n"
"end\n"
"\n"
"pane_Graphics.OnLeft = function(self, event)\n"
"  local sel = self.mCurrentSelected\n"
"  local g = sel and AgentGetProperty(sel, 'Menu Control - Group')\n"
"  if g and CUSTOM_DEFS[g] then\n"
"    local la = self.mControlGroups[g] and self.mControlGroups[g]['Arrow Button Left']\n"
"    if la and Menu_SoundPlay then pcall(Menu_SoundPlay, AgentGetProperty(la, 'Menu Button - Sound Activate')) end\n"
"    step_custom(self, g, -1, false)\n"
"    return\n"
"  end\n"
"  return orig_OnLeft(self, event)\n"
"end\n"
"\n"
"pane_Graphics.OnRight = function(self, event)\n"
"  local sel = self.mCurrentSelected\n"
"  local g = sel and AgentGetProperty(sel, 'Menu Control - Group')\n"
"  if g and CUSTOM_DEFS[g] then\n"
"    local ra = self.mControlGroups[g] and self.mControlGroups[g]['Arrow Button Right']\n"
"    if ra and Menu_SoundPlay then pcall(Menu_SoundPlay, AgentGetProperty(ra, 'Menu Button - Sound Activate')) end\n"
"    step_custom(self, g, 1, false)\n"
"    return\n"
"  end\n"
"  return orig_OnRight(self, event)\n"
"end\n"
"\n"
"pane_Graphics.OnMouseLUp = function(self, event)\n"
"  local btn = (Menu_UsingJoystick and Menu_UsingJoystick()) and self.mCurrentSelected or (event and event.agent) or self.mCurrentSelected\n"
"  if btn then\n"
"    local g = AgentGetProperty(btn, 'Menu Control - Group')\n"
"    local role = AgentGetProperty(btn, 'Menu Control - Role')\n"
"    if g and CUSTOM_DEFS[g] then\n"
"      if Menu_SoundPlay then pcall(Menu_SoundPlay, AgentGetProperty(btn, 'Menu Button - Sound Activate')) end\n"
"      if role == 'Arrow Button Left' then\n"
"        step_custom(self, g, -1, false)\n"
"      elseif role == 'Arrow Button Right' then\n"
"        step_custom(self, g, 1, false)\n"
"      else\n"
"        step_custom(self, g, 1, true)\n"
"      end\n"
"      return\n"
"    elseif g == 'Apply' then\n"
"      state.applied = true\n"
"      for _, cg in ipairs(CUSTOM_ORDER) do\n"
"        if state.cur[cg] ~= nil then\n"
"          CUSTOM_DEFS[cg].set(state.cur[cg])\n"
"          state.old[cg] = state.cur[cg]\n"
"        end\n"
"      end\n"
"      Mac32_SaveConfig()\n"
"    elseif g == 'Back' then\n"
"      state.applied = false\n"
"      for _, cg in ipairs(CUSTOM_ORDER) do\n"
"        if state.old[cg] ~= nil and state.old[cg] ~= state.cur[cg] then\n"
"          CUSTOM_DEFS[cg].set(state.old[cg])\n"
"          state.cur[cg] = state.old[cg]\n"
"        end\n"
"      end\n"
"    end\n"
"  end\n"
"  return orig_OnMouseLUp(self, event)\n"
"end\n"
"_G._mac32_our_open = pane_Graphics.Open\n"
"if type(pane_Graphics.mControlGroups) == 'table' and not has_live_custom_rows(pane_Graphics) then\n"
"  inject_rows(pane_Graphics)\n"
"end\n"
"Mac32_Log('pane_Graphics hooks installed')\n";

// Embedded Lua patch for Telltale Tool 2013+ UIZ menus (The Wolf Among Us, TWD S2, etc.).
// Hooks UIZ_ListMenu('ui_menu_graphics') + UIZ_PushMenu + ApplySettingsChanges and injects
// the exact same 8 MetalFX/RenderScale/AA/FG/3D-Only/FullMacScreen/FPS/HUD toggle rows.
static const char *kInstallUizMenuLua =
"if type(UIZ_ListMenu) ~= 'function' or type(UIZ_PushMenu) ~= 'function' or type(uiz_Setting_Toggle) ~= 'function' then return end\n"
"if _G._mac32_gfx_hooked and _G._mac32_our_uiz_lm == UIZ_ListMenu then return end\n"
"_G._mac32_gfx_hooked = true\n"
"\n"
"local FPS_VALS = { 0, 30, 40, 60, 90, 120 }\n"
"local RS_VALS  = { 100, 75, 67, 50, 35 }\n"
"local function idx_in(tbl, v)\n"
"  for i, x in ipairs(tbl) do if x == v then return i end end\n"
"  return 1\n"
"end\n"
"\n"
"local CUSTOM_ORDER = { 'MetalFX', 'RenderScale', 'MetalAA', 'FrameGen', 'Metal3DOnly', 'FullMacScreen', 'FpsLimit', 'PerfHud' }\n"
"local CUSTOM_DEFS = {\n"
"  MetalFX = {\n"
"    label = 'METALFX UPSCALER',\n"
"    opts  = { 'OFF', '1.25X PERF', '1.5X BALANCED', '2X NATIVE' },\n"
"    get = function()\n"
"      local m = Mac32_GetUpscale()\n"
"      if m == 2 then return 2 elseif m == 1 then return 3 elseif m == 3 then return 4 else return 1 end\n"
"    end,\n"
"    set = function(v)\n"
"      if v == 2 then Mac32_SetUpscale(2) elseif v == 3 then Mac32_SetUpscale(1) elseif v == 4 then Mac32_SetUpscale(3) else Mac32_SetUpscale(0) end\n"
"    end,\n"
"  },\n"
"  RenderScale = {\n"
"    label = '3D RENDER SCALE',\n"
"    opts  = { '100% NATIVE', '75% QUALITY', '67% BALANCED', '50% PERF', '35% ULTRA PERF' },\n"
"    get = function() return idx_in(RS_VALS, Mac32_GetRenderScale()) end,\n"
"    set = function(v) Mac32_SetRenderScale(RS_VALS[v] or 100) end,\n"
"  },\n"
"  MetalAA = {\n"
"    label = 'METAL ANTI-ALIASING',\n"
"    opts  = { 'OFF', 'ON' },\n"
"    get = function() return Mac32_GetMetalAA() and 2 or 1 end,\n"
"    set = function(v) Mac32_SetMetalAA(v == 2) end,\n"
"  },\n"
"  FrameGen = {\n"
"    label = 'FRAME GENERATION',\n"
"    opts  = { 'OFF', '2X FAST', '2X QUALITY' },\n"
"    get = function() return (Mac32_GetFrameGen() or 0) + 1 end,\n"
"    set = function(v) Mac32_SetFrameGen((v or 1) - 1) end,\n"
"  },\n"
"  Metal3DOnly = {\n"
"    label = 'METAL 3D ONLY',\n"
"    opts  = { 'OFF', 'ON' },\n"
"    get = function() return Mac32_GetUiSplit() and 2 or 1 end,\n"
"    set = function(v) Mac32_SetUiSplit(v == 2) end,\n"
"  },\n"
"  FullMacScreen = {\n"
"    label = 'FULL MAC SCREEN',\n"
"    opts  = { 'OFF', 'NO NOTCH', 'FULL' },\n"
"    get = function()\n"
"      local m = Mac32_GetFullScreen()\n"
"      if m == 2 then return 2 elseif m == 1 then return 3 else return 1 end\n"
"    end,\n"
"    set = function(v)\n"
"      if v == 2 then Mac32_SetFullScreen(2) elseif v == 3 then Mac32_SetFullScreen(1) else Mac32_SetFullScreen(0) end\n"
"    end,\n"
"  },\n"
"  FpsLimit = {\n"
"    label = 'FPS LIMIT',\n"
"    opts  = { 'UNLIMITED', '30 FPS', '40 FPS', '60 FPS', '90 FPS', '120 FPS' },\n"
"    get = function() return idx_in(FPS_VALS, Mac32_GetFpsLimit()) end,\n"
"    set = function(v) Mac32_SetFpsLimit(FPS_VALS[v] or 0) end,\n"
"  },\n"
"  PerfHud = {\n"
"    label = 'PERF HUD',\n"
"    opts  = { 'OFF', 'ON' },\n"
"    get = function() return Mac32_GetHud() and 2 or 1 end,\n"
"    set = function(v) Mac32_SetHud(v == 2) end,\n"
"  },\n"
"}\n"
"\n"
"local state = { old = {}, cur = {}, applied = false }\n"
"\n"
"local function commit_custom()\n"
"  state.applied = true\n"
"  for _, g in ipairs(CUSTOM_ORDER) do\n"
"    if state.cur[g] ~= nil then\n"
"      CUSTOM_DEFS[g].set(state.cur[g])\n"
"      state.old[g] = state.cur[g]\n"
"    end\n"
"  end\n"
"  Mac32_SaveConfig()\n"
"end\n"
"\n"
"local function revert_custom()\n"
"  if state.applied then return end\n"
"  for _, g in ipairs(CUSTOM_ORDER) do\n"
"    if state.old[g] ~= nil and state.old[g] ~= state.cur[g] then\n"
"      CUSTOM_DEFS[g].set(state.old[g])\n"
"      state.cur[g] = state.old[g]\n"
"    end\n"
"  end\n"
"end\n"
"\n"
"local function scale_text(a, factor)\n"
"  if not a then return end\n"
"  local ok, cur = pcall(AgentGetProperty, a, 'Text Scale')\n"
"  if ok and type(cur) == 'number' and cur > 0 then\n"
"    pcall(AgentSetProperty, a, 'Text Scale', cur * factor)\n"
"  end\n"
"end\n"
"\n"
"local function scale_mesh(a, factor)\n"
"  if not a then return end\n"
"  local ok, cur = pcall(AgentGetProperty, a, 'Render Global Scale')\n"
"  if ok and type(cur) == 'number' and cur > 0 then\n"
"    pcall(AgentSetProperty, a, 'Render Global Scale', cur * factor)\n"
"  else\n"
"    pcall(AgentSetProperty, a, 'Render Global Scale', factor)\n"
"  end\n"
"end\n"
"\n"
"local function compact_toggle_row(w)\n"
"  if not w or w._mac32_scaled then return end\n"
"  w._mac32_scaled = true\n"
"  scale_text(w, 0.46)\n"
"  if AgentGetChildren then\n"
"    local ok, ch = pcall(AgentGetChildren, w)\n"
"    if ok and type(ch) == 'table' then\n"
"      for _, c in ipairs(ch) do\n"
"        local nm = ''\n"
"        local okn, n = pcall(AgentGetName, c)\n"
"        if okn and type(n) == 'string' then nm = n end\n"
"        if nm:find('_text_', 1, true) then\n"
"          scale_text(c, 0.56)\n"
"        else\n"
"          scale_mesh(c, 0.48)\n"
"        end\n"
"      end\n"
"    end\n"
"  end\n"
"end\n"
"\n"
"local function find_apply_btn(m)\n"
"  if not m or type(m.registeredWidgets) ~= 'table' then return nil, nil end\n"
"  for i, w in ipairs(m.registeredWidgets) do\n"
"    local ok, nm = pcall(AgentGetName, w)\n"
"    if ok and nm == 'ui_button_applyChanges' then return w, i end\n"
"  end\n"
"  return nil, nil\n"
"end\n"
"\n"
"local function layout_uiz_graphics(m)\n"
"  if not m or type(m.registeredWidgets) ~= 'table' then return end\n"
"  local toggles = {}\n"
"  for _, w in ipairs(m.registeredWidgets) do\n"
"    if type(w) == 'table' and w.src == 'ui_setting_toggle' then\n"
"      table.insert(toggles, w)\n"
"    end\n"
"  end\n"
"  if #toggles <= 5 then return end\n"
"  local yTop = 3.04\n"
"  local yBot = -2.20\n"
"  local dy = (yBot - yTop) / (#toggles - 1)\n"
"  for i, w in ipairs(toggles) do\n"
"    compact_toggle_row(w)\n"
"    local y = yTop + (i - 1) * dy\n"
"    local okp, p = pcall(AgentGetPos, w)\n"
"    local x = (okp and p and p.x) or 0\n"
"    local z = (okp and p and p.z) or 0\n"
"    if Vector then pcall(AgentSetPos, w, Vector(x, y, z))\n"
"    else pcall(AgentSetPos, w, { x = x, y = y, z = z }) end\n"
"  end\n"
"  local applyBtn = find_apply_btn(m)\n"
"  if applyBtn then\n"
"    if Vector then pcall(AgentSetPos, applyBtn, Vector(0, -2.92, 0))\n"
"    else pcall(AgentSetPos, applyBtn, { x = 0, y = -2.92, z = 0 }) end\n"
"  end\n"
"end\n"
"\n"
"local function sync_toggle_text(w, txt)\n"
"  if not w or not AgentGetChildren then return end\n"
"  local okc, ch = pcall(AgentGetChildren, w)\n"
"  if okc and type(ch) == 'table' then\n"
"    for _, c in ipairs(ch) do\n"
"      local okn, cn = pcall(AgentGetName, c)\n"
"      if okn and type(cn) == 'string' and cn:find('_text_', 1, true) then\n"
"        if TextSet then pcall(TextSet, c, txt or '') end\n"
"      end\n"
"    end\n"
"  end\n"
"end\n"
"\n"
"local function set_widget_val(w, idx)\n"
"  if not w or not idx then return end\n"
"  if type(w.setValue) == 'function' then\n"
"    local ok = pcall(w.setValue, w, idx)\n"
"    if not ok then pcall(w.setValue, idx) end\n"
"  end\n"
"end\n"
"\n"
"local function sync_all_custom_widgets(m)\n"
"  if not m or type(m.registeredWidgets) ~= 'table' then return end\n"
"  state.applied = false\n"
"  local prevSync = state._syncing\n"
"  state._syncing = true\n"
"  for _, g in ipairs(CUSTOM_ORDER) do\n"
"    local v = CUSTOM_DEFS[g].get()\n"
"    state.old[g] = v\n"
"    state.cur[g] = v\n"
"  end\n"
"  for _, w in ipairs(m.registeredWidgets) do\n"
"    if type(w) == 'table' and w._mac32_id then\n"
"      local g = w._mac32_id\n"
"      set_widget_val(w, state.cur[g])\n"
"      sync_toggle_text(w, CUSTOM_DEFS[g].opts[state.cur[g]])\n"
"    end\n"
"  end\n"
"  state._syncing = prevSync\n"
"  layout_uiz_graphics(m)\n"
"end\n"
"\n"
"local function inject_uiz_graphics(m)\n"
"  local ok, err = pcall(function()\n"
"    if not m or type(m.registeredWidgets) ~= 'table' then return end\n"
"    for _, w in ipairs(m.registeredWidgets) do\n"
"      if type(w) == 'table' and w._mac32_id then\n"
"        sync_all_custom_widgets(m)\n"
"        return\n"
"      end\n"
"    end\n"
"    state.applied = false\n"
"    for _, g in ipairs(CUSTOM_ORDER) do\n"
"      local v = CUSTOM_DEFS[g].get()\n"
"      state.old[g] = v\n"
"      state.cur[g] = v\n"
"    end\n"
"    local applyBtn = find_apply_btn(m)\n"
"    if applyBtn and type(applyBtn.Execute) == 'function' and not applyBtn._mac32_exec_wrapped then\n"
"      applyBtn._mac32_exec_wrapped = true\n"
"      local orig_exec = applyBtn.Execute\n"
"      applyBtn.Execute = function(self, ...)\n"
"        commit_custom()\n"
"        return orig_exec(self, ...)\n"
"      end\n"
"    end\n"
"    local created = {}\n"
"    state._syncing = true\n"
"    for _, g in ipairs(CUSTOM_ORDER) do\n"
"      local def = CUSTOM_DEFS[g]\n"
"      local w = uiz_Setting_Toggle('ui_mac32_' .. g, def.label, def.opts, true)\n"
"      if type(w) == 'table' then\n"
"        w._mac32_id = g\n"
"        if TextSet then pcall(TextSet, w, def.label) end\n"
"        pcall(AgentSetProperty, w, 'Text String', def.label)\n"
"        local orig_sv = w.setValue\n"
"        if type(orig_sv) == 'function' then\n"
"          w.setValue = function(a, b, ...)\n"
"            local isMethod = (a == w)\n"
"            local val = isMethod and b or a\n"
"            if not w._mac32_user_op and not state._syncing then\n"
"              val = state.cur[g] or def.get()\n"
"            end\n"
"            if isMethod then return orig_sv(a, val, ...) else return orig_sv(val, b, ...) end\n"
"          end\n"
"        end\n"
"        local orig_inc = w.increment\n"
"        if type(orig_inc) == 'function' then\n"
"          w.increment = function(self, delta, ...)\n"
"            w._mac32_user_op = true\n"
"            local r1, r2 = orig_inc(self, delta, ...)\n"
"            w._mac32_user_op = false\n"
"            return r1, r2\n"
"          end\n"
"        end\n"
"        local orig_rel = w.OnRelease\n"
"        if type(orig_rel) == 'function' then\n"
"          w.OnRelease = function(self, ...)\n"
"            w._mac32_user_op = true\n"
"            local r1, r2 = orig_rel(self, ...)\n"
"            w._mac32_user_op = false\n"
"            return r1, r2\n"
"          end\n"
"        end\n"
"        set_widget_val(w, state.cur[g])\n"
"        sync_toggle_text(w, def.opts[state.cur[g]])\n"
"        local orig_set = w.onSet\n"
"        w.onSet = function(a, b)\n"
"          if orig_set then pcall(orig_set, a, b) end\n"
"          local idx = (type(a) == 'number') and a or (type(b) == 'number' and b or nil)\n"
"          if not w._mac32_user_op then\n"
"            sync_toggle_text(w, def.opts[state.cur[g] or def.get()])\n"
"            return\n"
"          end\n"
"          if idx then\n"
"            state.cur[g] = idx\n"
"            def.set(idx)\n"
"            sync_toggle_text(w, def.opts[idx])\n"
"            if applyBtn and type(applyBtn.enable) == 'function' then pcall(applyBtn.enable, applyBtn) end\n"
"          end\n"
"        end\n"
"        if type(w.activate) == 'function' then\n"
"          local orig_wa = w.activate\n"
"          w.activate = function(self, ...)\n"
"            local prev = state._syncing\n"
"            state._syncing = true\n"
"            local r1, r2 = orig_wa(self, ...)\n"
"            local cur = state.cur[g] or def.get()\n"
"            set_widget_val(self, cur)\n"
"            sync_toggle_text(self, def.opts[cur])\n"
"            state._syncing = prev\n"
"            return r1, r2\n"
"          end\n"
"        end\n"
"        -- Register with menu if uiz_Setting_Toggle did not already add it\n"
"        local inList = false\n"
"        for _, ew in ipairs(m.registeredWidgets) do if ew == w then inList = true; break end end\n"
"        if not inList and UIZ_Widget then pcall(UIZ_Widget, w, m) end\n"
"        table.insert(created, w)\n"
"      end\n"
"    end\n"
"    state._syncing = false\n"
"    -- Order custom toggle widgets right before ui_button_applyChanges so Up/Down navigation is seamless\n"
"    if #created > 0 then\n"
"      local setC = {}\n"
"      for _, w in ipairs(created) do setC[w] = true end\n"
"      local cleaned = {}\n"
"      local insAt = nil\n"
"      for _, ew in ipairs(m.registeredWidgets) do\n"
"        if not setC[ew] then\n"
"          local okn, nm = pcall(AgentGetName, ew)\n"
"          if okn and nm == 'ui_button_applyChanges' and not insAt then insAt = #cleaned + 1 end\n"
"          table.insert(cleaned, ew)\n"
"        end\n"
"      end\n"
"      if not insAt then insAt = #cleaned + 1 end\n"
"      for i = #created, 1, -1 do table.insert(cleaned, insAt, created[i]) end\n"
"      m.registeredWidgets = cleaned\n"
"    end\n"
"    layout_uiz_graphics(m)\n"
"    Mac32_Log('injected ' .. #created .. ' Metal/FPS rows into UIZ ui_menu_graphics')\n"
"  end)\n"
"  if not ok then Mac32_Log('UIZ inject error: ' .. tostring(err)) end\n"
"end\n"
"\n"
"local function hook_gfx_menu(m)\n"
"  if type(m) ~= 'table' or m._mac32_wrapped then return end\n"
"  m._mac32_wrapped = true\n"
"  if type(m.populate) == 'function' then\n"
"    local orig_pop = m.populate\n"
"    m.populate = function(...)\n"
"      local r1, r2 = orig_pop(...)\n"
"      inject_uiz_graphics(m)\n"
"      return r1, r2\n"
"    end\n"
"  end\n"
"  if type(m.layout) == 'function' then\n"
"    local orig_lay = m.layout\n"
"    m.layout = function(...)\n"
"      local r1, r2 = orig_lay(...)\n"
"      layout_uiz_graphics(m)\n"
"      return r1, r2\n"
"    end\n"
"  end\n"
"  if type(m.activate) == 'function' then\n"
"    local orig_act = m.activate\n"
"    m.activate = function(...)\n"
"      local prev = state._syncing\n"
"      state._syncing = true\n"
"      local r1, r2 = orig_act(...)\n"
"      sync_all_custom_widgets(m)\n"
"      state._syncing = prev\n"
"      return r1, r2\n"
"    end\n"
"  end\n"
"  if type(m.deactivate) == 'function' then\n"
"    local orig_deact = m.deactivate\n"
"    m.deactivate = function(...)\n"
"      revert_custom()\n"
"      return orig_deact(...)\n"
"    end\n"
"  end\n"
"end\n"
"\n"
"local orig_LM = UIZ_ListMenu\n"
"UIZ_ListMenu = function(nm, ...)\n"
"  local m = orig_LM(nm, ...)\n"
"  if nm == 'ui_menu_graphics' then _G._mac32_gfx_menu = m end\n"
"  return m\n"
"end\n"
"_G._mac32_our_uiz_lm = UIZ_ListMenu\n"
"\n"
"local function is_gfx_menu(m)\n"
"  if not m then return false end\n"
"  if m == _G._mac32_gfx_menu then return true end\n"
"  if type(m) == 'string' and m == 'ui_menu_graphics' then return true end\n"
"  if type(m) == 'table' then\n"
"    local okn, nm = pcall(AgentGetName, m)\n"
"    if okn and nm == 'ui_menu_graphics' then _G._mac32_gfx_menu = m; return true end\n"
"  end\n"
"  return false\n"
"end\n"
"\n"
"local orig_Push = UIZ_PushMenu\n"
"UIZ_PushMenu = function(m, ...)\n"
"  if _G._mac32_gfx_menu and type(_G._mac32_gfx_menu.populate) == 'function' then\n"
"    hook_gfx_menu(_G._mac32_gfx_menu)\n"
"  end\n"
"  local isGfx = is_gfx_menu(m)\n"
"  local prev = state._syncing\n"
"  if isGfx then\n"
"    if _G._mac32_gfx_menu then hook_gfx_menu(_G._mac32_gfx_menu) end\n"
"    state._syncing = true\n"
"  end\n"
"  local r1, r2 = orig_Push(m, ...)\n"
"  if isGfx and _G._mac32_gfx_menu then\n"
"    sync_all_custom_widgets(_G._mac32_gfx_menu)\n"
"  end\n"
"  if isGfx then state._syncing = prev end\n"
"  return r1, r2\n"
"end\n"
"\n"
"if type(UIZ_ActivateMenu) == 'function' then\n"
"  local orig_Act = UIZ_ActivateMenu\n"
"  UIZ_ActivateMenu = function(m, ...)\n"
"    if _G._mac32_gfx_menu and type(_G._mac32_gfx_menu.populate) == 'function' then\n"
"      hook_gfx_menu(_G._mac32_gfx_menu)\n"
"    end\n"
"    local isGfx = is_gfx_menu(m)\n"
"    local prev = state._syncing\n"
"    if isGfx then state._syncing = true end\n"
"    local r1, r2 = orig_Act(m, ...)\n"
"    if isGfx and _G._mac32_gfx_menu then\n"
"      sync_all_custom_widgets(_G._mac32_gfx_menu)\n"
"    end\n"
"    if isGfx then state._syncing = prev end\n"
"    return r1, r2\n"
"  end\n"
"end\n"
"\n"
"if type(SettingsCheck) == 'function' and not _G._mac32_sc_wrapped then\n"
"  _G._mac32_sc_wrapped = true\n"
"  local orig_sc = SettingsCheck\n"
"  SettingsCheck = function(...)\n"
"    local prev = state._syncing\n"
"    state._syncing = true\n"
"    local r1, r2 = orig_sc(...)\n"
"    if _G._mac32_gfx_menu then sync_all_custom_widgets(_G._mac32_gfx_menu) end\n"
"    state._syncing = prev\n"
"    return r1, r2\n"
"  end\n"
"end\n"
"\n"
"if type(ApplySettingsChanges) == 'function' and not _G._mac32_apply_wrapped then\n"
"  _G._mac32_apply_wrapped = true\n"
"  local orig_apply = ApplySettingsChanges\n"
"  ApplySettingsChanges = function(...)\n"
"    commit_custom()\n"
"    return orig_apply(...)\n"
"  end\n"
"end\n"
"Mac32_Log('UIZ ui_menu_graphics hooks installed')\n";

static int is_lua_hook_alive(g32 L)
{
	int top = (int)gcall(fn_lua_gettop, 1, L);
	lua_get_global_var(L, "_mac32_gfx_hooked");
	int ok = (int)gcall(fn_lua_toboolean, 2, L, (uint32_t)-1);
	gcall(fn_lua_settop, 2, L, (uint32_t)top);
	return ok;
}

static void on_frame(void)
{
	if (fn_toggle_windowed && m32_consume_fs_toggle()) {
		gcall(fn_toggle_windowed, 1, 1);
	}
	sync_engine_flags();
	if (g_need_ae_reinit) {
		g_need_ae_reinit = 0;
		if (fn_ae_release_all) gcall(fn_ae_release_all, 0);
		if (fn_ae_prepare_sizes) gcall(fn_ae_prepare_sizes, 0);
	}
	if (!g_lua_ready) return;
	g32 L = (g32)gcall(fn_get_state, 0);
	if (!L) return;

	// Universal Telltale intro skip (runs even before/without pane_Graphics!)
	static int s_intro_tick = 0;
	if (!g_intro_done) {
		const char *es = getenv("MAC32_SKIP_INTRO");
		if (es && atoi(es) == 0) {
			g_intro_done = 1;
		} else if ((s_intro_tick++ % 5) == 0) {
			reg_lua_fn(L, "Mac32_Log", &h_log);
			static const char *kSkipIntroLua =
				"pcall(function()\n"
				"  if not _G._mac32_tel_off and type(SessionLogUploadSetEnabled) == 'function' then\n"
				"    _G._mac32_tel_off = true\n"
				"    pcall(SessionLogUploadSetEnabled, false)\n"
				"  end\n"
				"  if _G._mac32_intro_skipped then return end\n"
				"  if type(AllowIntroCutscenes) == 'function' then AllowIntroCutscenes = function() return false end end\n"
				"  if not _G._mac32_start_disabled and type(Menu_DisableStartPane) == 'function' then\n"
				"    _G._mac32_start_disabled = true\n"
				"    pcall(Menu_DisableStartPane)\n"
				"  end\n"
				"  local sc = SceneGetBottomScene and SceneGetBottomScene()\n"
				"  local isLegal = false\n"
				"  if sc and type(SceneGetAgentNames) == 'function' then\n"
				"    for _, a in ipairs(SceneGetAgentNames(sc) or {}) do\n"
				"      local an = tostring(a)\n"
				"      if an:find('legal', 1, true) or an:find('Telltale', 1, true) then isLegal = true; break end\n"
				"    end\n"
				"  end\n"
				"  if isLegal then\n"
				"    if not _G._mac32_legal_killed then\n"
				"      _G._mac32_legal_killed = true\n"
				"      if type(SceneRemove) == 'function' then pcall(SceneRemove, sc) end\n"
				"      if type(MainMenu_Open) == 'function' then pcall(MainMenu_Open) end\n"
				"      Mac32_Log('skipped intro logos -> Main Menu')\n"
				"    end\n"
				"    return\n"
				"  end\n"
				"  if type(pane_Start) == 'table' and pane_Start.mbActive then\n"
				"    if type(pane_Start.OnStartButton) == 'function' then\n"
				"      pane_Start:OnStartButton()\n"
				"    elseif type(StartScreenExit) == 'function' then\n"
				"      StartScreenExit()\n"
				"    end\n"
				"    _G._mac32_intro_skipped = true\n"
				"    Mac32_Log('skipped start screen -> Main Menu')\n"
				"  elseif type(pane_Main) == 'table' and pane_Main.mbActive then\n"
				"    _G._mac32_intro_skipped = true\n"
				"  elseif type(PressStart) == 'function' and type(ThreadStart) == 'function' and not _G._mac32_press_started then\n"
				"    _G._mac32_ps_wait = (_G._mac32_ps_wait or 0) + 1\n"
				"    if _G._mac32_ps_wait >= 3 then\n"
				"      _G._mac32_press_started = true\n"
				"      pcall(ThreadStart, PressStart)\n"
				"      Mac32_Log('skipped start screen (PressStart) -> Main Menu')\n"
				"    end\n"
				"  elseif type(Menu_Main) == 'function' then\n"
				"    _G._mac32_intro_skipped = true\n"
				"  end\n"
				"end)";
			run_lua(L, kSkipIntroLua);
			int top0 = (int)gcall(fn_lua_gettop, 1, L);
			lua_get_global_var(L, "_mac32_intro_skipped");
			if (gcall(fn_lua_toboolean, 2, L, (uint32_t)-1)) g_intro_done = 1;
			gcall(fn_lua_settop, 2, L, (uint32_t)top0);
		}
	}

	// Re-check if lua_State was recreated (e.g. engine reset after Apply in Graphics Settings)
	// or infrequently verify the Lua hooks weren't overwritten by a scene/menu reload (no per-second GC churn!).
	if (L == g_hooked_L) {
		if ((++g_hook_tick % 180) != 0) return;
		if (is_lua_hook_alive(L)) {
			static const char *kRehookCheck =
				"if type(pane_Graphics) == 'table' and pane_Graphics.Open ~= _G._mac32_our_open then _G._mac32_gfx_hooked = nil end\n"
				"if type(UIZ_ListMenu) == 'function' and _G._mac32_our_uiz_lm and UIZ_ListMenu ~= _G._mac32_our_uiz_lm then _G._mac32_gfx_hooked = nil end";
			run_lua(L, kRehookCheck);
			if (is_lua_hook_alive(L)) return;
		}
	}

	// Wait until either pane_Graphics (TWD S1) or UIZ_ListMenu + Menu_Settings (Wolf Among Us / TWD S2+) is loaded
	int top = (int)gcall(fn_lua_gettop, 1, L);
	lua_get_global_var(L, "pane_Graphics");
	int has_pane = (int)gcall(fn_lua_toboolean, 2, L, (uint32_t)-1);
	gcall(fn_lua_settop, 2, L, (uint32_t)top);

	int has_uiz = 0;
	if (!has_pane) {
		lua_get_global_var(L, "Menu_Settings");
		int has_ms = (int)gcall(fn_lua_toboolean, 2, L, (uint32_t)-1);
		gcall(fn_lua_settop, 2, L, (uint32_t)top);
		if (has_ms) {
			lua_get_global_var(L, "UIZ_ListMenu");
			has_uiz = (int)gcall(fn_lua_toboolean, 2, L, (uint32_t)-1);
			gcall(fn_lua_settop, 2, L, (uint32_t)top);
		}
	}
	if (!has_pane && !has_uiz) return;

	reg_lua_fn(L, "Mac32_GetUpscale", &h_get_upscale);
	reg_lua_fn(L, "Mac32_SetUpscale", &h_set_upscale);
	reg_lua_fn(L, "Mac32_GetFrameGen", &h_get_fg);
	reg_lua_fn(L, "Mac32_SetFrameGen", &h_set_fg);
	reg_lua_fn(L, "Mac32_GetMetalAA", &h_get_aa);
	reg_lua_fn(L, "Mac32_SetMetalAA", &h_set_aa);
	reg_lua_fn(L, "Mac32_GetFullScreen", &h_get_fs);
	reg_lua_fn(L, "Mac32_SetFullScreen", &h_set_fs);
	reg_lua_fn(L, "Mac32_GetUiSplit", &h_get_ui);
	reg_lua_fn(L, "Mac32_SetUiSplit", &h_set_ui);
	reg_lua_fn(L, "Mac32_GetRenderScale", &h_get_rs);
	reg_lua_fn(L, "Mac32_SetRenderScale", &h_set_rs);
	reg_lua_fn(L, "Mac32_GetFpsLimit", &h_get_fps);
	reg_lua_fn(L, "Mac32_SetFpsLimit", &h_set_fps);
	reg_lua_fn(L, "Mac32_GetHud", &h_get_hud);
	reg_lua_fn(L, "Mac32_SetHud", &h_set_hud);
	reg_lua_fn(L, "Mac32_SaveConfig", &h_save_conf);
	reg_lua_fn(L, "Mac32_Log", &h_log);

	if (run_lua(L, has_pane ? kInstallMenuLua : kInstallUizMenuLua)) g_hooked_L = L;
}

// Find exact symbol first, else fall back to substring match (survives C++ parameter tweaks across Telltale builds)
static g32 find_sym(struct image *img, const char *exact, const char *sub1, const char *sub2)
{
	g32 a = exact ? macho_local_sym(img, exact) : 0;
	if (!a && sub1) a = macho_local_sym_sub(img, sub1, sub2);
	return a;
}

// Universal x86 rel32 call-site scanner: scans function `fn_start` (bounded by Mach-O symbol table)
// and redirects every `call target_sym` (`0xe8 rel32`) to `hfn_stub(h)`. Zero hardcoded offsets!
static int patch_calls_in_fn(struct image *img, g32 fn_start, g32 target_sym, struct hfn *h)
{
	if (!fn_start || !target_sym) return 0;
	size_t len = macho_sym_size(img, fn_start);
	if (len < 5) return 0;
	uint8_t *ins = (uint8_t *)G2H(fn_start);
	g32 stub = 0;
	int patched = 0;
	for (size_t i = 0; i + 5 <= len; i++) {
		if (ins[i] != 0xe8) continue;
		int32_t rel = 0;
		memcpy(&rel, ins + i + 1, 4);
		if ((g32)(fn_start + (g32)i + 5u + (uint32_t)rel) == target_sym) {
			if (!stub) stub = hfn_stub(h);
			int32_t new_rel = (int32_t)(stub - (fn_start + (g32)i + 5u));
			memcpy(ins + i + 1, &new_rel, 4);
			patched++;
			i += 4;
		}
	}
	return patched;
}

// Universal shadow-map size patcher: scans T3RenderShadowLightManager ctor for `movl $512, disp(%reg)`
static uint32_t patch_shadow_size_in_ctor(struct image *img, g32 ctor, uint32_t want_sz)
{
	if (!ctor) return 0;
	size_t len = macho_sym_size(img, ctor);
	if (len > 0x300) len = 0x300;
	uint8_t *ins = (uint8_t *)G2H(ctor);
	for (size_t i = 0; i + 7 <= len; i++) {
		// c7 40..47 <disp8> 00 02 00 00  -> movl $512, disp8(%reg)
		if (ins[i] == 0xc7 && (ins[i + 1] & 0xf8) == 0x40 &&
		    ins[i + 3] == 0x00 && ins[i + 4] == 0x02 && ins[i + 5] == 0x00 && ins[i + 6] == 0x00) {
			memcpy(ins + i + 3, &want_sz, 4);
			return want_sz;
		}
		// c7 80..87 <disp32> 00 02 00 00 -> movl $512, disp32(%reg)
		if (i + 10 <= len && ins[i] == 0xc7 && (ins[i + 1] & 0xf8) == 0x80 &&
		    ins[i + 6] == 0x00 && ins[i + 7] == 0x02 && ins[i + 8] == 0x00 && ins[i + 9] == 0x00) {
			memcpy(ins + i + 6, &want_sz, 4);
			return want_sz;
		}
	}
	return 0;
}

// The engine sets a flag in its preferences domain while it starts. If the flag is
// still set at the next start, the last one died early, and the engine clears
// prefs.prop: full screen, resolution and all other settings are gone, and the game
// opens in a 1024x768 window. Under mac32 an early end is no sign of bad settings
// (a killed or restarted program does it), so clear the flag and keep them.
// MAC32_TELLTALE_SAFE_MODE=1 leaves the engine's own behavior.
static void keep_preferences(void)
{
	const char *e = getenv("MAC32_TELLTALE_SAFE_MODE");
	if (e && atoi(e)) return;
	CFStringRef key = CFSTR("ttg:initializationInProgress"), app = CFSTR("com.TelltaleGames.Platform");
	CFTypeRef v = CFPreferencesCopyAppValue(key, app);
	if (!v) return;
	if (CFGetTypeID(v) == CFStringGetTypeID() && CFEqual(v, CFSTR("true"))) {
		CFPreferencesSetAppValue(key, CFSTR("false"), app);
		CFPreferencesAppSynchronize(app);
		fprintf(stderr, "[mac32] telltale: the last start was interrupted; keeping the game's settings\n");
	}
	CFRelease(v);
}

extern int m32_twd_shadow_fix;

static int apply(struct image *img)
{
	// 1. Fingerprint Telltale Tool engine (must match at least 2 core engine symbols)
	fn_get_state       = find_sym(img, "__ZN13ScriptManager8GetStateEv", "13ScriptManager", "GetState");
	fn_get_backbuf_res = find_sym(img, "__ZN12RenderDevice23GetBackBufferResolutionERmS0_", "12RenderDevice", "GetBackBufferResolution");
	g32 sm_ctor        = find_sym(img, "__ZN26T3RenderShadowLightManagerC2EP5Scene", "T3RenderShadowLightManagerC2", NULL);
	if (!sm_ctor) sm_ctor = macho_local_sym_sub(img, "T3RenderShadowLightManagerC1", NULL);
	g32 rfx            = find_sym(img, "__ZN10GameRender21RenderFX_AfterEffectsEv", "10GameRender", "RenderFX_AfterEffects");
	g32 set_aa_sig     = find_sym(img, "__ZN12RenderDevice16SetFXAntialiasedEb", "12RenderDevice", "SetFXAntialiased");
	g32 dev_res_sig    = find_sym(img, "__ZN12RenderDevice19GetDeviceResolutionERiS0_", "12RenderDevice", "GetDeviceResolution");
	fn_get_viewport    = find_sym(img, "__ZN21RenderObject_Viewport11GetViewportER16T3RenderViewport", "RenderObject_Viewport", "GetViewport");
	int sigs = (fn_get_state != 0) + (fn_get_backbuf_res != 0) + (sm_ctor != 0) + (rfx != 0) +
		   (set_aa_sig != 0) + (dev_res_sig != 0) + (fn_get_viewport != 0);
	if (sigs < 2) return 0; // Not a Telltale Tool executable

	// 2. Enable Telltale runtime mode (hotkeys, Metal/Retina, GL cache, fullscreen bridge)
	//    plus universal GLSL PCF shadow fix & micro-draw foliage batcher
	m32_telltale_mode = 1;
	m32_twd_shadow_fix = 1;
	uint32_t want_sm = 1024;
	const char *esm = getenv("MAC32_SHADOW_SIZE");
	if (esm) {
		int v = atoi(esm);
		if (v == 512 || v == 1024 || v == 2048) want_sm = (uint32_t)v;
	}
	uint32_t sm_patched = patch_shadow_size_in_ctor(img, sm_ctor, want_sm);

	keep_preferences();

	// 3. Hook 3D world vs UI split:
	//    - Telltale Tool 2012 (TWD S1): RenderFX_AfterEffects -> RenderDevice::ClearLetterBoxes
	//    - Telltale Tool 2013+ (Wolf Among Us, TWD S2, etc.): GameRender::RenderFrame -> T3AfterEffectManager::EndFrame
	fn_clear_letterboxes = find_sym(img, "__ZN12RenderDevice16ClearLetterBoxesEi", "12RenderDevice", "ClearLetterBoxes");
	int n_split = patch_calls_in_fn(img, rfx, fn_clear_letterboxes, &h_post_3d_world);
	if (n_split == 0) {
		g32 rframe = find_sym(img, "__ZN10GameRender11RenderFrameEv", "10GameRender", "RenderFrame");
		fn_ae_end_frame = find_sym(img, "__ZN20T3AfterEffectManager8EndFrameEv", "T3AfterEffectManager", "8EndFrame");
		n_split = patch_calls_in_fn(img, rframe, fn_ae_end_frame, &h_post_3d_world_ae);
	}

	// 4. Hook 3D offscreen buffer & viewport resolution queries for true 3D-only Render Scale
	if (!fn_get_backbuf_res)
		fn_get_backbuf_res = find_sym(img, "__ZN12RenderDevice17GetGameResolutionERiS0_", "12RenderDevice", "GetGameResolution");
	fn_get_viewport     = find_sym(img, "__ZN21RenderObject_Viewport11GetViewportER16T3RenderViewport", "RenderObject_Viewport", "GetViewport");
	fn_ae_release_all   = find_sym(img, "__ZN26T3AfterEffectBufferManager10ReleaseAllEv", "T3AfterEffectBufferManager", "ReleaseAll");
	fn_ae_prepare_sizes = find_sym(img, "__ZN26T3AfterEffectBufferManager18PrepareBuffersSizeEv", "T3AfterEffectBufferManager", "PrepareBuffersSize");
	int n_rs = 0;
	if (fn_get_backbuf_res && fn_get_viewport) {
		g32 s_pbs  = fn_ae_prepare_sizes;
		g32 s_gbs  = find_sym(img, "__ZN26T3AfterEffectBufferManager18GetGaussBufferSizeERmS0_", "T3AfterEffectBufferManager", "GetGaussBufferSize");
		g32 s_sssz = find_sym(img, "__ZN18T3RenderSSSManager10GetZBufferEv", "T3RenderSSSManager", "GetZBuffer");
		g32 s_sssr = find_sym(img, "__ZN18T3RenderSSSManager15GetRenderTargetEv", "T3RenderSSSManager", "GetRenderTarget");
		g32 s_aess = find_sym(img, "__ZN30T3EffectAEScreenSpaceInterface5ApplyEP8T3EffectRK18T3EffectParametersPS_PK26T3EffectParameterInterface",
				      "T3EffectAEScreenSpaceInterface", "5Apply");
		g32 s_rsae = find_sym(img, "__ZN10GameRender26RenderSceneFX_AfterEffectsE15SceneRenderPassP5SceneP21RenderObject_Viewportbbb",
				      "10GameRender", "RenderSceneFX_AfterEffects");
		g32 s_mat  = find_sym(img, "__ZN25T3EffectMatricesInterface5ApplyEP8T3EffectRK18T3EffectParametersPS_PK26T3EffectParameterInterface",
				      "T3EffectMatricesInterface", "5Apply");
		g32 s_mesh = find_sym(img, "__ZN17RenderObject_Mesh6RenderERK16RenderParameters", "RenderObject_Mesh", "6Render");

		n_rs += patch_calls_in_fn(img, s_pbs,           fn_get_backbuf_res, &h_get_3d_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_gbs,           fn_get_backbuf_res, &h_get_3d_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_sssz,          fn_get_backbuf_res, &h_get_3d_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_sssr,          fn_get_backbuf_res, &h_get_3d_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_aess,          fn_get_backbuf_res, &h_get_3d_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_rsae,          fn_get_viewport,    &h_get_3d_viewport);
		n_rs += patch_calls_in_fn(img, s_mat,           fn_get_backbuf_res, &h_get_world_backbuf_res);
		n_rs += patch_calls_in_fn(img, s_mesh,          fn_get_backbuf_res, &h_get_world_backbuf_res);
		n_rs += patch_calls_in_fn(img, fn_get_viewport, fn_get_backbuf_res, &h_get_vp_backbuf_res);
	}

	// 5. Hook RenderDevice::SetFXAntialiased & sbForceAspectRatio (Metal AA + Full Mac Screen)
	sym_fxaa_flag    = find_sym(img, "__ZN12RenderDevice16smbFXAntialiasingE", "12RenderDevice", "FXAntialiasing");
	sym_force_aspect = find_sym(img, "__ZN12RenderDevice18sbForceAspectRatioE", "12RenderDevice", "ForceAspectRatio");
	int n_aa = 0;
	if (sym_fxaa_flag) {
		g32 set_aa = find_sym(img, "__ZN12RenderDevice16SetFXAntialiasedEb", "12RenderDevice", "SetFXAntialiased");
		if (set_aa) {
			uint8_t *p = (uint8_t *)G2H(set_aa);
			int32_t rel = (int32_t)(hfn_stub(&h_set_fx_aa) - (set_aa + 5));
			p[0] = 0xe9;
			memcpy(p + 1, &rel, 4);
			n_aa = 1;
		}
	}

	// 6. Enable Cmd+F fullscreen toggle on SDL2 Telltale builds (The Wolf Among Us, etc.)
	fn_toggle_windowed = find_sym(img, "__ZN12RenderDevice14ToggleWindowedEb", "12RenderDevice", "ToggleWindowed");
	if (fn_toggle_windowed && macho_local_sym(img, "_SDL_SetWindowFullscreen"))
		m32_enable_cmd_f_toggle(1);

	// 7. Bind embedded Lua (5.1 or 5.2) for Graphics Settings menu injection & intro skip
	fn_lua_gettop       = macho_local_sym(img, "_lua_gettop");
	fn_lua_settop       = macho_local_sym(img, "_lua_settop");
	fn_lua_pushcclosure = macho_local_sym(img, "_lua_pushcclosure");
	fn_lua_setfield     = macho_local_sym(img, "_lua_setfield");
	fn_lua_getfield     = macho_local_sym(img, "_lua_getfield");
	fn_lua_setglobal    = macho_local_sym(img, "_lua_setglobal");
	fn_lua_getglobal    = macho_local_sym(img, "_lua_getglobal");
	fn_lua_pushinteger  = macho_local_sym(img, "_lua_pushinteger");
	fn_lua_pushboolean  = macho_local_sym(img, "_lua_pushboolean");
	fn_lua_tointeger    = macho_local_sym(img, "_lua_tointeger");
	fn_lua_toboolean    = macho_local_sym(img, "_lua_toboolean");
	fn_lua_tolstring    = macho_local_sym(img, "_lua_tolstring");
	fn_luaL_loadstring  = macho_local_sym(img, "_luaL_loadstring");
	fn_lua_pcall        = macho_local_sym(img, "_lua_pcall");
	fn_lua_pcallk       = macho_local_sym(img, "_lua_pcallk");

	int has_glob = (fn_lua_getglobal && fn_lua_setglobal) || (fn_lua_getfield && fn_lua_setfield);
	int has_call = (fn_lua_pcall || fn_lua_pcallk);
	g_lua_ready = (fn_get_state && fn_lua_gettop && fn_lua_settop && fn_lua_pushcclosure &&
		       has_glob && fn_lua_pushinteger && fn_lua_pushboolean &&
		       fn_lua_tointeger && fn_lua_toboolean && fn_lua_tolstring &&
		       fn_luaL_loadstring && has_call);

	m32_register_frame_cb(on_frame);
	fprintf(stderr, "[mac32] telltale: universal hooks shadow=%u ui_split=%d render_scale=%d aa=%d aspect=%d lua=%d\n",
		sm_patched, n_split, n_rs, n_aa, sym_force_aspect != 0, g_lua_ready);
	return 1;
}

const struct guest_patch patch_telltale_engine = {
	.library = NULL,	// universal: matches any Telltale Tool main executable
	.sha256  = NULL,
	.game    = "Telltale Tool Engine",
	.what    = "universal MetalFX/AA/FG/3D-Only/RenderScale/FullScreen/FPS/HUD, PCF shadow fix, batcher & intro skip",
	.apply   = apply,
};
