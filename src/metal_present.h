// MetalFX Spatial Upscaler, Metal Optical-Flow Frame Generator,
// Borderless Fullscreen presenter, and precision FPS limiter for mac32.
#pragma once
#include <stdint.h>

// Enabled automatically when patches/telltale_engine.c fingerprints a Telltale Tool game.
// Gates Telltale-specific overrides (F6-F9 hotkeys, GL state cache, Retina, kCGLCEMPEngine,
// CGDisplaySwitchToMode / borderless fullscreen) so other 32-bit games stay untouched.
extern int m32_telltale_mode;
int  m32_metal_wants_present(void);

// Fullscreen bridge (replaces broken legacy NSOpenGLContext setFullScreen / CGDisplaySwitchToMode)
void m32_fs_set_requested_size(int w, int h);
void m32_fs_set_sdl_mode_size(int w, int h);
void m32_enable_cmd_f_toggle(int on);
int  m32_consume_fs_toggle(void);
int  m32_fs_is_active(void);
int  m32_fs_is_ctx(void *ns_opengl_context);
void m32_fs_enter(void *ns_opengl_context);
void m32_fs_exit(void);
// A window for a w x h game that does not fit the screen: 1 if it was sized to fit.
int  m32_win_fit(void *ns_window, double w, double h);
int  m32_fs_map_mouse_location(double *x, double *y);
int  m32_fs_unmap_cg_point(double *x, double *y, uint32_t display_id);

// Hotkey & live key-state handler (Ctrl+Opt+U/G/F/H or F6/F7/F8).
// Returns 1 if the event was consumed.
int  m32_metal_handle_event(void *ns_event);
int  m32_is_key_down(uint32_t cg_keycode);

// Present hooks called from -[NSOpenGLContext flushBuffer] and CGLFlushDrawable.
// Always handles FPS limiting and (when enabled) MetalFX upscaling + Frame Generation.
void m32_metal_present_nsgl(void *ns_opengl_context);
int  m32_metal_present_cgl(void *cgl_context);

// Live settings API (used by in-game menu patches and hotkeys)
int  m32_metal_get_upscale(void);
void m32_metal_set_upscale(int on);
int  m32_metal_get_fg(void);
void m32_metal_set_fg(int on);
int  m32_metal_get_aa(void);
void m32_metal_set_aa(int on);
int  m32_metal_get_full_screen(void);
void m32_metal_set_full_screen(int on);
int  m32_metal_get_ui_split(void);
void m32_metal_set_ui_split(int on);
int  m32_metal_get_render_scale(void);
void m32_metal_set_render_scale(int pct);
void m32_metal_set_3d_size(int w, int h);
int  m32_metal_get_fps_limit(void);
void m32_metal_set_fps_limit(int fps);
int  m32_metal_get_hud(void);
void m32_metal_set_hud(int on);
void m32_metal_save_conf(void);
void m32_register_frame_cb(void (*cb)(void));

// 3D-world vs UI separation hooks (lets Metal AA / MetalFX / FG run only on 3D world)
int  m32_metal_in_ui_pass(void);
void m32_metal_capture_3d_world(void);
