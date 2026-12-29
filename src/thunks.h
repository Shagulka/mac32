#pragma once
#include "mac32.h"

#define MAX_HFN 16384

struct hfn {
	const char *name;
	char kind;		// G generic, R raw, D data, M missing, C closure
	void *fn;
	const char *sig;
	uint32_t size;		// D: bytes of guest data
	void (*init)(g32 addr);	// D: fill the data
	const void *ctx;	// C: closure data for fn(h, args, r)
	g32 addr;		// stub or data address once bound
	uint32_t idx;
	g32 fast;		// 32-bit code that answers the call itself (tramp.s), or 0
	uint8_t gl;		// an OpenGL/GLU call: needs a current context
	uint8_t batch_ok;	// GL call handled by the micro-draw batcher without auto-flush
	uint8_t leaf;		// never runs guest code, changes the GL context or presents
	uint8_t track;		// gl_ring.c: what the call does to the state it follows
};

#define G(n, f, s) { .name = n, .kind = 'G', .fn = (void *)(f), .sig = s }
#define R(n, f)    { .name = n, .kind = 'R', .fn = (void *)(f) }
#define D(n, sz, i) { .name = n, .kind = 'D', .size = sz, .init = i }

void thunk_register(struct hfn *list, size_t n);
void thunk_override(struct hfn *list, size_t n);	// replaces entries of the same name
void gl_note_context(void *cgl);		// remember the context the program made current
g32 hfn_stub(struct hfn *f);				// a stub for a dynamically made entry
struct hfn *thunk_find(const char *name);
void thunk_each(void (*fn)(struct hfn *f));
void hfn_call(struct hfn *h, uint32_t *args, struct hres *r);
extern int trace_calls;

// gl_ring.c: OpenGL calls that wait in guest memory
#define GLR_ARMED ((uintptr_t)1)
extern int glr_on;
extern _Atomic(uintptr_t) glr_state;
static inline int glr_armed(struct hthread *t)	// this thread's calls may be waiting
{
	return __c11_atomic_load(&glr_state, __ATOMIC_RELAXED) == ((uintptr_t)t | GLR_ARMED);
}
void glr_init(g32 (*bind)(const char *name, g32 fast));
int glr_enter(struct hthread *t);
void glr_flush(void);					// only if armed
void glr_disarm(struct hthread *t);
void glr_rearm(struct hthread *t);
void glr_track(struct hfn *h, uint32_t *args, int armed);
void glr_after(struct hfn *h, struct hthread *t);
void glr_thread_end(struct hthread *t);
void m32_gl_ring_flush(void);				// from any thread, at any time
int m32_gl_in_dlist(void);				// gl_special.c
extern int m32_gl_batch_pending;
void m32_gl_flush_batch(void);
#define OVERRIDE(list) thunk_override(list, sizeof list / sizeof list[0])
#define REGISTER(list) thunk_register(list, sizeof list / sizeof list[0])

void thunks_libc_init(void);
void thunks_pthread_init(void);
void thunks_cxx_init(void);
void thunks_libc2_init(void);
void thunks_objc_init(void);
void thunks_apple_init(void);
void thunks_gl_init(void);
void thunks_libc3_init(void);
void thunks_ats_init(void);
void thunks_steam_init(void);
void thunks_zlib_init(void);
void thunks_curl_init(void);
void thunks_audio_init(void);
void thunks_sndmgr_init(void);
void thunks_openal_init(void);
void thunks_legacy_crypto_init(void);
void thunks_signals_init(void);
void thunks_cf_streams_init(void);
void thunks_carbon_menus_init(void);
void thunks_carbon_windows_init(void);
void thunks_avmedia_init(void);
void thunks_file_manager_init(void);
void thunks_apple_events_init(void);
void thunks_carbon_alerts_init(void);
void thunks_opencl_init(void);
void thunks_apple2_init(void);
void thunks_legacy_init(void);
void thunks_cg_init(void);
void thunks_cf_init(void);
void thunks_carbon_init(void);
void thunks_qd_init(void);
void thunks_qt_init(void);
void thunks_toolbox_init(void);
void thunks_tbfiles_init(void);
void thunks_tbquickdraw_init(void);
void thunks_tbmisc_init(void);
void thunks_tbcoll_init(void);
void thunks_tbmedia_init(void);
void thunks_tbapp_init(void);
void thunks_tbmovieview_init(void);

// raw thunk helpers
#define A(i) (args[i])
#define RET(v) (r->rax = (uint32_t)(v))
#define RET64(v) (r->rax = (uint64_t)(v))

// guest printf engine (format.c): format with i386 varargs at ap
char *gvformat(const char *fmt, const uint32_t *ap, int *len);
char *gvformat_objc(const char *fmt, const uint32_t *ap, int *len, const char *(*obj)(g32));

// guest FILE objects (libc.c)
FILE *gfile_host(g32 gf);
g32 gfile_new(FILE *h);
