// CPU glue: the 32-bit code selector, the low trampoline page, import stubs,
// guest stacks per thread, and calls in both directions.
#include "thunks.h"
#include <string.h>
#include <stdarg.h>
#include <pthread.h>
#include <errno.h>
#include <signal.h>
#include <unistd.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <execinfo.h>
#include <i386/user_ldt.h>
#include <architecture/i386/table.h>

extern char t_start[], t_end[], t_call32[], t_hostcall32[];
extern char t_cs32[], t_tsd_off[], t_dispatch[], t_const[];

static g32 tramp;			// low copy of t_start..t_end
#define TADDR(sym) (tramp + (g32)((sym) - t_start))
static uint64_t (*call32)(g32 eip, g32 esp, double *st0);

// Host functions with a hybrid fast path in tramp.s. slow, where there is one,
// is the jump taken when the 32-bit code leaves the call to the host.
#define F0(f) extern char g32_##f[];
#define F1(f) extern char g32_##f[], g32_##f##_slow[];
F1(memmove) F1(memset) F1(bzero) F1(tolower) F1(toupper)
F0(memcmp) F0(strlen) F0(strcmp) F0(strncmp) F0(strchr) F0(strcpy) F0(fpclassifyf)
F0(sqrtf) F0(floorf) F0(ceilf) F0(fabsf) F0(sqrt) F0(floor) F0(ceil) F0(fabs)
F1(sinf) F1(cosf) F1(__sincosf) F1(tanf) F1(asinf) F1(acosf) F1(atan2f)
F1(pthread_mutex_lock) F1(pthread_mutex_trylock) F1(pthread_mutex_unlock)
F1(pthread_cond_signal) F1(pthread_cond_broadcast) F1(pthread_self)
F0(udivdi3) F0(umoddi3) F0(divdi3) F0(moddi3) F0(malloc_size) F1(malloc) F1(free)
#undef F0
#undef F1
static const struct fast { const char *name; char *fast, *slow; } fast_fn[] = {
	{ "_memcpy", g32_memmove, g32_memmove_slow }, { "_memmove", g32_memmove, g32_memmove_slow },
	{ "_memset", g32_memset, g32_memset_slow }, { "_memcmp", g32_memcmp },
	{ "_bzero", g32_bzero, g32_bzero_slow }, { "___bzero", g32_bzero, g32_bzero_slow },
	{ "_tolower", g32_tolower, g32_tolower_slow }, { "___tolower", g32_tolower, g32_tolower_slow },
	{ "_toupper", g32_toupper, g32_toupper_slow }, { "___toupper", g32_toupper, g32_toupper_slow },
	{ "_strlen", g32_strlen }, { "_strcmp", g32_strcmp }, { "_strncmp", g32_strncmp },
	{ "_strchr", g32_strchr }, { "_strcpy", g32_strcpy }, { "___fpclassifyf", g32_fpclassifyf },
	{ "_sqrtf", g32_sqrtf }, { "_floorf", g32_floorf }, { "_ceilf", g32_ceilf }, { "_fabsf", g32_fabsf },
	{ "_sqrt", g32_sqrt }, { "_floor", g32_floor }, { "_ceil", g32_ceil }, { "_fabs", g32_fabs },
	{ "_sinf", g32_sinf, g32_sinf_slow }, { "_cosf", g32_cosf, g32_cosf_slow },
	{ "___sincosf", g32___sincosf, g32___sincosf_slow }, { "_tanf", g32_tanf, g32_tanf_slow },
	{ "_asinf", g32_asinf, g32_asinf_slow }, { "_acosf", g32_acosf, g32_acosf_slow },
	{ "_atan2f", g32_atan2f, g32_atan2f_slow }, { "_pthread_self", g32_pthread_self, g32_pthread_self_slow },
	{ "___udivdi3", g32_udivdi3 }, { "___umoddi3", g32_umoddi3 },
	{ "___divdi3", g32_divdi3 }, { "___moddi3", g32_moddi3 },
	{ "_malloc_size", g32_malloc_size },
}, fast_heap_fn[] = {
	{ "_malloc", g32_malloc, g32_malloc_slow }, { "_free", g32_free, g32_free_slow },
}, fast_mutex_fn[] = {	// (only for the mutexes of pthread.c, not with MAC32_FAST_MUTEX=0)
	{ "_pthread_mutex_lock", g32_pthread_mutex_lock, g32_pthread_mutex_lock_slow },
	{ "_pthread_mutex_trylock", g32_pthread_mutex_trylock, g32_pthread_mutex_trylock_slow },
	{ "_pthread_mutex_unlock", g32_pthread_mutex_unlock, g32_pthread_mutex_unlock_slow },
	{ "_pthread_cond_signal", g32_pthread_cond_signal, g32_pthread_cond_signal_slow },
	{ "_pthread_cond_broadcast", g32_pthread_cond_broadcast, g32_pthread_cond_broadcast_slow },
};

g32 cpu_tramp_addr(const char *sym) { return TADDR(sym); }
void cpu_slow_jump(const char *slow, g32 stub)
{
	g32 at = TADDR(slow);
	int32_t rel = (int32_t)(stub - (at + 5));
	memcpy(G2H(at + 1), &rel, 4);
}

// Tell the instructions of tramp.s that use data of this kind (REL there) where it is.
void cpu_reloc(int kind, g32 base)
{
	extern const struct { uint32_t at, kind; } t_rel[], t_rel_end[];
	for (typeof(&t_rel[0]) r = t_rel; r < t_rel_end; r++) {
		if (r->kind != (uint32_t)kind) continue;
		g32 at = TADDR(t_start + r->at), v;
		memcpy(&v, G2H(at), 4);
		if (v >= 0x10000) die("tramp.s: bad address field at %#x", r->at);
		v += base;
		memcpy(G2H(at), &v, 4);
	}
}

// Asks bind(name, 0) for each function's host stub, points the slow jump at it,
// and gives bind(name, fast) the 32-bit entry. Before any guest code runs: the
// jumps are written into code.
static void wire(const struct fast *f, size_t n, g32 (*bind)(const char *name, g32 fast))
{
	for (; n--; f++) {
		if (f->slow) cpu_slow_jump(f->slow, bind(f->name, 0));
		bind(f->name, TADDR(f->fast));
	}
}
void cpu_fast_init(g32 (*bind)(const char *name, g32 fast))
{
	wire(fast_fn, sizeof fast_fn / sizeof fast_fn[0], bind);
	// The cache holds up to 16 slab blocks per small class. Bypass it when
	// lowmem must poison and verify every free. Anonymous pages start at zero.
	if (!getenv("MAC32_HEAPCHECK")) {
		cpu_reloc(REL_HEAP, low_pages(16 * 64, PROT_READ | PROT_WRITE));
		wire(fast_heap_fn, sizeof fast_heap_fn / sizeof fast_heap_fn[0], bind);
	}
	if (fast_mutex) wire(fast_mutex_fn, sizeof fast_mutex_fn / sizeof fast_mutex_fn[0], bind);
}

static g32 stubs;			// 10-byte "push idx; jmp hostcall" stubs
#define STUB_SIZE 10
#define MAX_STUBS 16384

static pthread_key_t tsd_key;		// slot read by the trampoline via %gs
static __thread g32 guest_stack_top;

// For each 4 KB page of the guest stacks, the pthread_t of its thread (SELF in tramp.s)
static uint32_t *stack_self;
static void set_stack_self(g32 base, uint32_t size, g32 self)
{
	for (uint32_t i = 0; i < size >> 12; i++) stack_self[(base >> 12) + i] = self;
}

static pthread_key_t hthread_key;
uint64_t hthread_off;
struct hthread *hthread_new(void)
{
	struct hthread *t = calloc(1, sizeof *t);
	if (!t || pthread_setspecific(hthread_key, t)) die("no memory for a thread");
	return t;
}
static void hthread_free(void *t)
{
	if (glr_on) glr_thread_end(t);
	free(t);
}

// each thread's guest stack goes back when the thread ends (GCD retires
// idle worker threads all the time, and each one that ran guest code has one)
static pthread_key_t stack_key;
static void free_stack(void *base)
{
	set_stack_self((g32)(uintptr_t)base, low_block_len((g32)(uintptr_t)base), 0);
	low_free((g32)(uintptr_t)base);
	guest_stack_top = 0;	// a guest key destructor that runs later gets a new one
	struct hthread *t = pthread_getspecific(hthread_key);
	if (t) {
		if (glr_on) glr_thread_end(t);	// the ring goes by the stack's address
		t->win = 0;
		t->guest_errno = NULL;		// it was above the stack
	}
}


void hostcall_dispatch(uint32_t idx, uint32_t *args, struct hres *r);

// read guest memory without faulting inside the signal handler
static int safe_read32(g32 a, g32 *out)
{
	vm_size_t n = 4;
	return vm_read_overwrite(mach_task_self(), a, 4, (vm_address_t)out, &n) == KERN_SUCCESS;
}

static void crash(int sig, siginfo_t *si, void *ucv)
{
	ucontext_t *uc = ucv;
	uint64_t ip = uc->uc_mcontext->__ss.__rip;
	g32 off = 0;
	const char *where = ip < 0x100000000ull ? macho_addr_name((g32)ip, &off) : NULL;
	fprintf(stderr, "\n[mac32] signal %d at %#llx", sig, (unsigned long long)ip);
	if (where) fprintf(stderr, " (%s+%#x)", where, off);
	fprintf(stderr, ", fault addr %p, cs %#llx\n", si->si_addr,
		(unsigned long long)uc->uc_mcontext->__ss.__cs);
	if ((uintptr_t)si->si_addr < LOW_END) low_describe((g32)(uintptr_t)si->si_addr);
	if (uc->uc_mcontext->__ss.__rsp < LOW_END) {
		fprintf(stderr, "  stack pointer: ");
		low_describe((g32)uc->uc_mcontext->__ss.__rsp);
	}
	fprintf(stderr, "  eax %08llx ebx %08llx ecx %08llx edx %08llx\n",
		uc->uc_mcontext->__ss.__rax & 0xffffffff, uc->uc_mcontext->__ss.__rbx & 0xffffffff,
		uc->uc_mcontext->__ss.__rcx & 0xffffffff, uc->uc_mcontext->__ss.__rdx & 0xffffffff);
	fprintf(stderr, "  esi %08llx edi %08llx ebp %08llx esp %08llx\n",
		uc->uc_mcontext->__ss.__rsi & 0xffffffff, uc->uc_mcontext->__ss.__rdi & 0xffffffff,
		uc->uc_mcontext->__ss.__rbp & 0xffffffff, uc->uc_mcontext->__ss.__rsp & 0xffffffff);
	if (ip >> 32) {		// host code: print the host stack too
		void *bt[64];
		int n = backtrace(bt, 64);
		backtrace_symbols_fd(bt, n, 2);
	}
	extern void print_recent_calls(void);
	print_recent_calls();
	// walk the guest ebp chain
	g32 ebp = (g32)uc->uc_mcontext->__ss.__rbp;
	int frames = 0;
	for (int i = 0; i < 16 && ebp > 0x1000 && ebp < LOW_END; i++) {
		g32 ret, next;
		if (!safe_read32(ebp + 4, &ret) || !safe_read32(ebp, &next)) break;
		const char *n = macho_addr_name(ret, &off);
		fprintf(stderr, "  #%d %08x %s+%#x\n", i, ret, n ? n : "?", off);
		ebp = next;
		frames++;
	}
	if (!frames) {
		g32 sp = (g32)uc->uc_mcontext->__ss.__rsp;
		fprintf(stderr, "  guest stack return scan from esp=%#x:\n", sp);
		int shown = 0;
		for (int i = 0; i < 1024 && shown < 24 && sp > 0x1000 && sp < LOW_END; i++, sp += 4) {
			g32 w = 0;
			if (!safe_read32(sp, &w)) break;
			if (w < 0x1000 || w >= LOW_END) continue;
			const char *n = macho_addr_name(w, &off);
			if (n && off < 0x4000) {
				fprintf(stderr, "    [esp+%#04x] %08x %s+%#x\n", i * 4, w, n, off);
				shown++;
			}
		}
	}
	_exit(128 + sig);
}

void guest_backtrace(g32 ret, g32 ebp)
{
	g32 off;
	const char *n = macho_addr_name(ret, &off);
	fprintf(stderr, "  called from %08x %s+%#x\n", ret, n ? n : "?", off);
	for (int i = 0; i < 16 && ebp > 0x1000 && ebp < LOW_END; i++) {
		g32 r, next;
		if (!safe_read32(ebp + 4, &r) || !safe_read32(ebp, &next)) break;
		n = macho_addr_name(r, &off);
		fprintf(stderr, "  #%d %08x %s+%#x\n", i, r, n ? n : "?", off);
		ebp = next;
	}
}

void cpu_init(void)
{
	// flat 32-bit code segment in the LDT. Rosetta wants an explicit index.
	union ldt_entry d;
	memset(&d, 0, sizeof d);
	d.code.limit00 = 0xffff;
	d.code.limit16 = 0xf;
	d.code.type = DESC_CODE_READ;
	d.code.dpl = 3;
	d.code.present = 1;
	d.code.opsz = 1;
	d.code.granular = 1;
	int sel = -1;
	for (int i = 16; i < 8192 && sel < 0; i++)
		sel = i386_set_ldt(i, &d, 1);
	if (sel < 0) die("i386_set_ldt failed");

	if (pthread_key_create(&tsd_key, NULL)) die("pthread_key_create");
	if (pthread_key_create(&stack_key, free_stack)) die("pthread_key_create");
	if (pthread_key_create(&hthread_key, hthread_free)) die("pthread_key_create");
	hthread_off = (uint64_t)hthread_key * 8;

	size_t tlen = t_end - t_start;
	tramp = low_pages((uint32_t)tlen, PROT_READ | PROT_WRITE);
	memcpy(G2H(tramp), t_start, tlen);
	*(uint16_t *)G2H(TADDR(t_cs32)) = (uint16_t)((sel << 3) | 7);
	*(uint64_t *)G2H(TADDR(t_tsd_off)) = (uint64_t)tsd_key * 8;
	*(uint64_t *)G2H(TADDR(t_dispatch)) = (uint64_t)(uintptr_t)hostcall_dispatch;
	if (mprotect(G2H(tramp & ~0xfffu), (tlen + 0xfff) & ~0xfffu,
		     PROT_READ | PROT_WRITE | PROT_EXEC))
		die("mprotect trampoline");
	call32 = (void *)G2H(TADDR(t_call32));
	stack_self = G2H(low_pages((1 << 20) * sizeof *stack_self, PROT_READ | PROT_WRITE));
	cpu_reloc(REL_CONST, TADDR(t_const));
	cpu_reloc(REL_SELF, H2G(stack_self));

	stubs = low_pages(MAX_STUBS * STUB_SIZE, PROT_READ | PROT_WRITE | PROT_EXEC);
	LOG("cs32 %#x, trampoline %#x, stubs %#x\n", (sel << 3) | 7, tramp, stubs);

	struct sigaction sa = { .sa_sigaction = crash, .sa_flags = SA_SIGINFO | SA_RESETHAND | SA_ONSTACK };
	sigaction(SIGSEGV, &sa, NULL);
	sigaction(SIGBUS, &sa, NULL);
	sigaction(SIGILL, &sa, NULL);
	sigaction(SIGFPE, &sa, NULL);
}

g32 make_stub(uint32_t idx)
{
	if (idx >= MAX_STUBS) die("too many host stubs");
	g32 s = stubs + idx * STUB_SIZE;
	uint8_t *p = G2H(s);
	p[0] = 0x68;				// push imm32
	memcpy(p + 1, &idx, 4);
	p[5] = 0xe9;				// jmp rel32
	int32_t rel = (int32_t)(TADDR(t_hostcall32) - (s + 10));
	memcpy(p + 6, &rel, 4);
	return s;
}

// The per-thread slot where t_call32 keeps the host stack pointer. A host
// longjmp out of guest code must put back the value it had before the call.
uint64_t cpu_tsd_get(void) { return (uint64_t)(uintptr_t)pthread_getspecific(tsd_key); }
void cpu_tsd_set(uint64_t v) { pthread_setspecific(tsd_key, (void *)(uintptr_t)v); }

// the crash report needs a stack of its own: the usual reason to crash is
// having used this thread's stack up
static void alt_stack(void)
{
	static __thread int done;
	if (done) return;
	done = 1;
	stack_t ss = { .ss_sp = malloc(256 << 10), .ss_size = 256 << 10 };
	sigaltstack(&ss, NULL);
}

void cpu_thread_init(uint32_t stack_size)
{
	alt_stack();
	g32 base = low_pages(stack_size, PROT_READ | PROT_WRITE);
	guest_stack_top = base + stack_size - 64;
	set_stack_self(base, stack_size, guest_self());
	pthread_setspecific(stack_key, (void *)(uintptr_t)base);
	hthread()->win = stack_size >= 8 << 20 ? base + stack_size - (8 << 20) : 0;
}

// This thread's errno as the program sees it. It is in the 64 bytes that
// cpu_thread_init keeps free above the guest stack, so it lives as long as the
// stack. hostcall_dispatch keeps it equal to ours from now on.
int *guest_errno_address(void)
{
	return hthread()->guest_errno = G2H(guest_stack_top + 16);
}

// This thread's guest stack: its lowest address and its size (0 if it has none)
void cpu_stack_bounds(g32 *base, uint32_t *size)
{
	*base = (g32)(uintptr_t)pthread_getspecific(stack_key);
	*size = *base && guest_stack_top ? guest_stack_top + 64 - *base : 0;
}

// Give this thread's guest stack back as fresh zeroed pages. The program's
// initializers ran on it; main runs on it next, and on a Mac it gets stack
// that nothing has used yet. Some programs read locals they never set and
// rely on those being zero (Deus Ex: Human Revolution's app object).
void cpu_fresh_stack(void)
{
	g32 base = (g32)(uintptr_t)pthread_getspecific(stack_key);
	if (!guest_stack_top || !base) return;
	low_commit(base, guest_stack_top + 64 - base, PROT_READ | PROT_WRITE);
}

// Where the next guest call's arguments go: well under the current stack
// pointer if we are already running on a guest stack (inside a host call),
// else at the top of this thread's guest stack. The gap must cover what
// t_call32 pushes below rsp (saved registers).
static inline __attribute__((always_inline)) g32 arg_area(int nargs)
{
	uintptr_t sp;
	__asm__ volatile("mov %%rsp, %0" : "=r"(sp));
	g32 top;
	if (sp < LOW_END) top = (g32)sp - 1024;
	else {
		if (!guest_stack_top) cpu_thread_init(8 << 20);
		top = guest_stack_top;
	}
	return (top - 4 * (uint32_t)nargs) & ~15u;
}

uint64_t gcallv(g32 fn, int nargs, const uint32_t *args, double *st0)
{
	struct hthread *t = hthread();
	// Inside a host call (we are on a guest stack) the program and the host
	// function share errno: hand it over on the way in and on the way back.
	// Before the arguments are in place, as they are below our stack pointer.
	int nested = (uintptr_t)__builtin_frame_address(0) < LOW_END;
	if (nested && t->guest_errno) *t->guest_errno = errno;
	g32 esp = arg_area(nargs);
	if (nargs) memcpy(G2H(esp), args, 4 * (size_t)nargs);
	int armed = glr_armed(t);
	uint64_t v = call32(fn, esp, st0);
	if (nested && t->guest_errno) errno = *t->guest_errno;
	if (glr_armed(t)) {	// OpenGL calls it made must not wait past the host code we return to
		glr_flush();
		if (!armed) glr_disarm(t);
	}
	return v;
}

uint64_t gcall(g32 fn, int nargs, ...)
{
	uint32_t a[16];
	va_list ap;
	va_start(ap, nargs);
	for (int i = 0; i < nargs; i++) a[i] = va_arg(ap, uint32_t);
	va_end(ap);
	return gcallv(fn, nargs, a, NULL);
}

double gcall_fp(g32 fn, int nargs, ...)
{
	uint32_t a[16];
	double d = 0;
	va_list ap;
	va_start(ap, nargs);
	for (int i = 0; i < nargs; i++) a[i] = va_arg(ap, uint32_t);
	va_end(ap);
	gcallv(fn, nargs, a, &d);
	return d;
}
