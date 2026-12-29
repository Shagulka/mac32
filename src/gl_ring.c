// The OpenGL command ring: void OpenGL calls that the guest makes in a row reach
// the host together, in one mode switch. The guest side is in tramp.s.
//
// One thread at a time owns the ring, and only in one context. While the ring is
// armed, the 32-bit stubs write that thread's calls into guest memory. They run
// at the thread's next host call of any kind, before the call itself. So OpenGL
// sees the thread's calls in their order, and nothing the thread does through the
// host (unlock a mutex, signal a condition, flush the drawable, call into Cocoa)
// can happen before the OpenGL calls it made earlier. (Mutexes are unlocked in 32-bit
// code, but not while calls wait here.)
//
// The rules that keep it safe for every program:
// - Arrays are copied into the ring: the program may reuse its memory at once.
// - A draw call waits only if all it reads is in buffer objects. Once a program
//   sets a vertex array in client memory (glr.client), its draws no longer wait,
//   and neither does an indexed draw with no element buffer known to be bound.
// - During a host call that could run guest code, change the context or block, the
//   ring is disarmed. It is armed again only if the context is still the same.
// - Guest code called from the host (a drawRect:) leaves nothing waiting behind.
// - In a display list the ring is off: glNewList compiles calls as they are made.
// - Other threads, and guest code on a stack of its own making, do not pass the
//   stack check of the stubs and make plain host calls.
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/mman.h>
#include "thunks.h"
#include "gl_metal.h"

#define NVAO 4096
struct glr {			// tramp.s has the offsets (GLR_*)
	g32 wr, end;		// next command; the last place a command of any size fits
	g32 win;		// lowest esp of the 8 MB in which the owner's calls go to the ring
	uint32_t client;	// vertex arrays may be in client memory
	uint32_t abuf, ebuf;	// bound buffers: a name, 0 unknown, NONE
	uint32_t vao;		// bound vertex array object, UNKNOWN
	g32 base;		// wr when nothing is waiting
	uint32_t pad[8];
	uint32_t vao_ebuf[NVAO];	// ebuf of each vertex array object
};
_Static_assert(offsetof(struct glr, client) == 12 && offsetof(struct glr, vao) == 24 && offsetof(struct glr, base) == 28 && offsetof(struct glr, vao_ebuf) == 64, "tramp.s GLR_*");
#define NONE    0xffffffffu
#define UNKNOWN 0xffffffffu
#define NO_WIN  0xff800000u	// esp - NO_WIN is over 8 MB for every esp
#define RING_BYTES (512u << 10)
#define CMD_MAX (4 * (5 + 256 * 16))	// glUniformMatrix4fv of 256 matrices (GLR_MAX_COUNT)

extern char t_start[];
struct glr_cmd { const char *name; uint32_t fast, slow, op, pad; };
extern const struct glr_cmd glr_cmd[], glr_cmd_end[];

int glr_on;
_Atomic(uintptr_t) glr_state;		// owner (struct hthread *), + GLR_ARMED
static struct glr *glr;
static g32 glr_base, glr_spare;
static CGLContextObj glr_ctx;		// retained: its address stays its own
static struct hfn *op_fn[128];

// Which thread owns the ring: one that makes many OpenGL calls should. Commands
// that go through the ring add to the score, calls of other threads take from it.
#define SCORE_MAX 8192
static _Atomic int score;

static _Atomic int shared;	// another thread has made calls in the ring's context

// what a call does to the state the stubs track (hfn.track)
enum { T_BINDBUF = 1, T_BINDVAO, T_FORGET_VAO, T_DELBUF, T_DELVAO, T_POPCLIENT, T_DRAWEL, T_LIST, T_PTR };	// T_PTR + index of the pointer argument

// what the stubs know of the bindings is out of date
static void forget(void)
{
	glr->abuf = glr->ebuf = 0;
	glr->vao = UNKNOWN;
	memset(glr->vao_ebuf, 0, sizeof glr->vao_ebuf);
}

static void run_commands(void)
{
	g32 p = glr_base, e = glr->wr;
	struct hthread *t = hthread();
	int n = 0;
	if (gl_metal_enabled) {
		// Array arguments contain absolute guest pointers into this page.
		// Hand the intact page to Metal, then write into the previous one.
		// gl_metal_run drains the previous run before returning its page.
		if (!glr_spare) glr_spare = low_pages(RING_BYTES, PROT_READ | PROT_WRITE);
		gl_metal_run(G2H(p), G2H(e), op_fn);
		glr->base = glr_base = glr_spare;
		glr->end = glr_base + RING_BYTES - CMD_MAX;
		glr_spare = p;
		// (one entry in the call history for the whole run: walking 8000
		// commands here as well would read all of them twice)
		t->recent[t->calls++ % RECENT_CALLS] = op_fn[*(uint32_t *)G2H(p) & 0xffff]->idx;
		n = (int)((e - p) / 32);	// about the size of a command
	} else for (; p < e; n++) {
		uint32_t *c = G2H(p);
		struct hfn *h = op_fn[c[0] & 0xffff];
		t->recent[t->calls++ % RECENT_CALLS] = h->idx;
		if (__builtin_expect(m32_gl_batch_pending && !h->batch_ok, 0)) m32_gl_flush_batch();
		struct hres r = { 0, 0, 0, 0 };
		hfn_call(h, c + 1, &r);
		p += (c[0] >> 16) * 4;
	}
	glr->wr = glr_base;
	int s = atomic_load_explicit(&score, memory_order_relaxed) + n;
	atomic_store_explicit(&score, s < SCORE_MAX ? s : SCORE_MAX, memory_order_relaxed);
}

void glr_flush(void)
{
	if (glr->wr != glr_base) run_commands();
	if (__builtin_expect(atomic_load_explicit(&shared, memory_order_relaxed), 0)) {
		atomic_store(&shared, 0);
		forget();
	}
}

// for host code that is about to present or change the context
void m32_gl_ring_flush(void)
{
	if (glr_on && glr_armed(hthread())) glr_flush();
}

static void set_window(struct hthread *t)
{
	g32 w = m32_gl_in_dlist() ? NO_WIN : t->win;
	if (glr->win != w) glr->win = w;
}

// Call with nothing waiting. Another thread may take the ring from here on.
void glr_disarm(struct hthread *t)
{
	glr->win = NO_WIN;
	atomic_store_explicit(&glr_state, (uintptr_t)t, memory_order_release);
}

static int arm(struct hthread *t, uintptr_t from)
{
	if (!atomic_compare_exchange_strong(&glr_state, &from, (uintptr_t)t | GLR_ARMED)) return 0;
	set_window(t);
	return 1;
}

// after a host call that disarmed the ring
void glr_rearm(struct hthread *t)
{
	if (CGLGetCurrentContext() == glr_ctx && arm(t, (uintptr_t)t)) glr_flush();
}

// An OpenGL call from a thread for which the ring is not armed: arm it if that is
// possible. The context is current (if there is one).
int glr_enter(struct hthread *t)
{
	if (!t->win) return 0;
	uintptr_t s = atomic_load(&glr_state);
	CGLContextObj c = CGLGetCurrentContext();
	if (s && s != (uintptr_t)t &&
	    (atomic_fetch_sub_explicit(&score, 1, memory_order_relaxed) > 0 || s & GLR_ARMED)) {
		if (c && c == glr_ctx) atomic_store_explicit(&shared, 1, memory_order_relaxed);
		return 0;
	}
	if (!c || !arm(t, s)) return 0;
	if (s != (uintptr_t)t) {
		atomic_store(&score, SCORE_MAX);
		forget();
	}
	if (c != glr_ctx) {
		CGLContextObj old = glr_ctx;
		glr_ctx = CGLRetainContext(c);
		if (old) CGLReleaseContext(old);
		forget();
	}
	return 1;
}

void glr_thread_end(struct hthread *t)
{
	if (!glr_armed(t) && !arm(t, (uintptr_t)t)) return;	// not the owner
	glr->wr = glr_base;
	glr->win = NO_WIN;
	atomic_store(&glr_state, 0);
}

static uint32_t binding(GLenum what)
{
	GLint b = 0;
	if (gl_metal_enabled) b = (GLint)gl_metal_binding(what);
	else glGetIntegerv(what, &b);
	return b ? (uint32_t)b : NONE;
}

static void set_ebuf(uint32_t b)
{
	glr->ebuf = b;
	if (glr->vao < NVAO) glr->vao_ebuf[glr->vao] = b;
}

// Before an OpenGL call goes to the host directly. armed: from the ring's owner,
// with nothing waiting.
void glr_track(struct hfn *h, uint32_t *a, int armed)
{
	if (h->track >= T_PTR) {
		// (a null pointer only clears an old one)
		if (glr->client || !a[h->track - T_PTR]) return;
		uint32_t b = armed ? glr->abuf : 0;
		if (!b) b = binding(GL_ARRAY_BUFFER_BINDING);
		if (armed) glr->abuf = b;
		if (b == NONE) {
			glr->client = 1;
			LOG("%s in client memory: draw calls will not wait in the OpenGL ring\n", h->name);
		}
		return;
	}
	if (!armed) return;
	switch (h->track) {
	case T_BINDBUF:
		if (a[0] == GL_ARRAY_BUFFER) glr->abuf = a[1] ? a[1] : NONE;
		else if (a[0] == GL_ELEMENT_ARRAY_BUFFER) set_ebuf(a[1] ? a[1] : NONE);
		break;
	case T_BINDVAO:
		glr->vao = a[0];
		glr->ebuf = a[0] < NVAO ? glr->vao_ebuf[a[0]] : 0;
		break;
	case T_DELBUF:
		for (uint32_t i = 0; i < a[0] && (int32_t)a[0] > 0; i++) {
			uint32_t b = ((uint32_t *)G2H(a[1]))[i];
			if (!b) continue;
			if (glr->abuf == b) glr->abuf = 0;
			if (glr->ebuf == b) glr->ebuf = 0;
			for (int k = 0; k < NVAO; k++) if (glr->vao_ebuf[k] == b) glr->vao_ebuf[k] = 0;
		}
		break;
	case T_DELVAO:
		for (uint32_t i = 0; i < a[0] && (int32_t)a[0] > 0; i++) {
			uint32_t v = ((uint32_t *)G2H(a[1]))[i];
			if (v < NVAO) glr->vao_ebuf[v] = 0;
		}
		glr->vao = UNKNOWN;
		glr->ebuf = 0;
		break;
	case T_POPCLIENT:
		glr->abuf = 0;
		set_ebuf(0);
		glr->vao = UNKNOWN;
		break;
	case T_FORGET_VAO:
		glr->vao = UNKNOWN;
		glr->ebuf = 0;
		break;
	case T_DRAWEL:
		if (!glr->client && !glr->ebuf) set_ebuf(binding(GL_ELEMENT_ARRAY_BUFFER_BINDING));
		break;
	}
}
void glr_after(struct hfn *h, struct hthread *t) { if (h->track == T_LIST) set_window(t); }

static void set_track(const char *name, int track)
{
	struct hfn *h = thunk_find(name);
	if (h) h->track = (uint8_t)track;
}
static void track_pointers(struct hfn *h)
{
	// the pointer is the last argument of all of these
	if (!h->gl || !strncmp(h->name, "_glGet", 6)) return;
	if (strstr(h->name, "AttribPointer") && h->kind == 'R') h->track = T_PTR + 5;
	else if (h->kind == 'G' && (strstr(h->name, "Pointer") || strstr(h->name, "InterleavedArrays") ||
				    !strcmp(h->name, "_glVertexArrayRangeAPPLE") || !strcmp(h->name, "_glVertexArrayRangeNV")))
		h->track = (uint8_t)(T_PTR + strlen(h->sig) - 3);	// (after "v:", one letter each)
}

// Host calls that never run guest code or change the OpenGL context, so the ring
// stays armed. (Only for speed: these are called all the time.)
static const char *const leaf_fn[] = {
	"_pthread_mutex_lock", "_pthread_mutex_unlock", "_pthread_mutex_trylock", "_pthread_self",
	"_pthread_getspecific", "_pthread_setspecific", "_pthread_cond_signal", "_pthread_cond_broadcast",
	"_malloc", "_calloc", "_realloc", "_free", "_malloc_size", "__Znwm", "__Znam", "__ZdlPv", "__ZdaPv",
	"_memcpy", "_memmove", "_memset", "_mach_absolute_time", "_gettimeofday", "_usleep",
	"_sinf", "_cosf", "_tanf", "_acosf", "_asinf", "_atan2f", "_powf", "_fmodf",
	"_sin", "_cos", "_tan", "_acos", "_asin", "_atan2", "_pow", "_fmod",
};

// After every host function is registered. bind: as for cpu_fast_init.
void glr_init(g32 (*bind)(const char *name, g32 fast))
{
	thunk_each(track_pointers);
	// (pthread_mutex_unlock in tramp.s looks at this even if there is no ring)
	glr = G2H(low_pages(sizeof *glr, PROT_READ | PROT_WRITE));
	glr->win = NO_WIN;
	cpu_reloc(REL_GLR, H2G(glr));
	const char *e = getenv("MAC32_GL_RING");
	if (trace_calls || (e && !atoi(e))) return;

	glr_base = low_pages(RING_BYTES, PROT_READ | PROT_WRITE);
	glr->wr = glr->base = glr_base;
	glr->end = glr_base + RING_BYTES - CMD_MAX;
	glr->vao = UNKNOWN;
	for (const struct glr_cmd *c = glr_cmd; c < glr_cmd_end; c++) {
		if (!thunk_find(c->name)) continue;		// this macOS does not have it
		if (c->op >= sizeof op_fn / sizeof op_fn[0]) die("OpenGL ring: too many commands");
		if (!op_fn[c->op]) {
			op_fn[c->op] = thunk_find(c->name);
			cpu_slow_jump(t_start + c->slow, bind(c->name, 0));
		}
		bind(c->name, cpu_tramp_addr(t_start + c->fast));
	}

	set_track("_glBindBuffer", T_BINDBUF); set_track("_glBindBufferARB", T_BINDBUF);
	set_track("_glBindVertexArrayAPPLE", T_BINDVAO); set_track("_glBindVertexArray", T_FORGET_VAO);
	set_track("_glDeleteBuffers", T_DELBUF); set_track("_glDeleteBuffersARB", T_DELBUF);
	set_track("_glDeleteVertexArraysAPPLE", T_DELVAO); set_track("_glDeleteVertexArrays", T_FORGET_VAO);
	set_track("_glPopClientAttrib", T_POPCLIENT);
	set_track("_glDrawElements", T_DRAWEL); set_track("_glDrawRangeElements", T_DRAWEL);
	set_track("_glNewList", T_LIST); set_track("_glEndList", T_LIST);
	for (size_t i = 0; i < sizeof leaf_fn / sizeof leaf_fn[0]; i++) {
		struct hfn *h = thunk_find(leaf_fn[i]);
		if (h) h->leaf = 1;
	}
	glr_on = 1;
}
