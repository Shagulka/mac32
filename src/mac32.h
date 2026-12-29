// mac32: run 32-bit i386 Mach-O code on Apple Silicon under Rosetta 2.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

typedef uint32_t g32;	// a guest (32-bit) address

#define G2H(a) ((void *)(uintptr_t)(g32)(a))
#define H2G(p) ((g32)(uintptr_t)(p))

void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
extern int verbose;
#define LOG(...) do { if (verbose) fprintf(stderr, "[mac32] " __VA_ARGS__); } while (0)

// lowmem.c: everything the guest sees lives below 4 GB.
#define LOW_START 0x00001000u
#define LOW_END   0xf0000000u
void low_init(void);
void low_commit(g32 addr, uint32_t len, int prot);	// map fixed, zeroed
g32 low_pages(uint32_t len, int prot);			// page-aligned block
int low_free(g32 a);
void low_exe_placed(g32 hi);
void low_describe(g32 a);				// crash reports: what is at a				// main program mapped; free the space below EXE_ZONE					// give a low_pages block back
uint32_t low_block_len(g32 a);				// its length, 0 if a is not one
g32 gmalloc(uint32_t n);
g32 gcalloc(uint32_t n, uint32_t sz);
g32 grealloc(g32 p, uint32_t n);
g32 gmemalign(uint32_t align, uint32_t n);
void gfree(g32 p);
uint32_t gmalloc_size(g32 p);
g32 gstrdup(const char *s);

// cpu.c: mode switching and host calls.
struct hres {			// result of a host call, filled by the thunk
	uint64_t rax;		// edx:eax
	double st0;		// pushed on the x87 stack if F_ST0
	uint32_t flags;
	uint32_t pad;
};
#define F_ST0  1		// return value is in st(0)
#define F_POP4 2		// callee pops 4 bytes (struct return pointer)

typedef void (*rawfn)(uint32_t *args, struct hres *r);

void cpu_init(void);
void cpu_fast_init(g32 (*bind)(const char *name, g32 fast));	// wire up the fast paths of tramp.s
g32 cpu_tramp_addr(const char *sym);			// where the low copy of tramp.s has it
enum { REL_GLR, REL_CONST, REL_SELF, REL_HEAP };
void cpu_reloc(int kind, g32 base);			// give tramp.s the address of its data
void cpu_slow_jump(const char *slow, g32 stub);		// point a SLOW jump of tramp.s at a host stub
void cpu_thread_init(uint32_t stack_size);	// give this host thread a guest stack

// What the host keeps per thread for the call path. %gs reads its TSD slot
// directly: a __thread access is a function call, about 5 ns each time.
#define RECENT_CALLS 32
struct hthread {
	uint32_t recent[RECENT_CALLS], calls;	// the last host calls, for crash reports
	int gl_ctx;				// has had an OpenGL context current
	g32 win;				// its guest stack's top 8 MB start here; 0: none
	g32 self;				// the guest's pthread_t for it, once needed
	int *guest_errno;			// errno as the program sees it; NULL until it calls __error()
};
extern uint64_t hthread_off;
struct hthread *hthread_new(void);
int *guest_errno_address(void);
static inline struct hthread *hthread(void)
{
	struct hthread *t;
	__asm__("movq %%gs:(%1), %0" : "=r"(t) : "r"(hthread_off));
	return __builtin_expect(t != NULL, 1) ? t : hthread_new();
}
void cpu_stack_bounds(g32 *base, uint32_t *size);	// this thread's guest stack
void cpu_fresh_stack(void);			// zeroed guest stack for main, after the initializers
uint64_t gcall(g32 fn, int nargs, ...);
uint64_t cpu_tsd_get(void);				// host stack slot of t_call32; restore it after
void cpu_tsd_set(uint64_t v);				// a longjmp out of guest code			// call cdecl guest code, 32-bit args
double gcall_fp(g32 fn, int nargs, ...);		// same, returns st(0)
uint64_t gcallv(g32 fn, int nargs, const uint32_t *args, double *st0);

// pthread.c
g32 guest_self(void);	// pthread_self() for the guest. Never used again after the thread ends; a multiple of 16
extern int fast_mutex;

// thunks.c: host functions the guest can import.
g32 host_lookup(const char *name);	// stub or data address, 0 if unknown
g32 missing_stub(const char *name);	// stub that reports an unimplemented call
void thunks_init(void);
const char *hostcall_name(uint32_t idx);

// objc.m: host objects (CF, Cocoa, CGL...) seen from the guest.
// Each host object gets one small guest block; the same object always maps
// to the same block. Guest-class instances keep their 32-bit ivars there.
g32 hobj_wrap(void *h);
g32 hobj_wrap_block(void *h, uint32_t size, g32 first_word);	// with room for data after the first word
void *hobj_unwrap(g32 g);
g32 guest_cstr(const char *s);	// copy into a recycled guest buffer

// macho.c
struct image;
void macho_add_search_dir(const char *dir);
struct image *macho_load(const char *path);
void macho_run_initializers(struct image *img);
g32 macho_sym(struct image *img, const char *name);	// exported symbol, 0 if none
g32 macho_find_any(const char *name);
g32 macho_local_sym(struct image *img, const char *name);
g32 macho_local_sym_sub(struct image *img, const char *sub1, const char *sub2);
size_t macho_sym_size(struct image *img, g32 addr);
int macho_is_main(struct image *img);
const char *macho_path_of(struct image *img);
const uint8_t *macho_file_bytes(struct image *img, size_t *n);	// its i386 slice	// local symbols too
struct image *macho_image_at(g32 a);			// the image with this code
int macho_image_since(struct image *img, uint32_t before);
uint32_t macho_image_count(void);			// dyld's image list, main program first
const char *macho_image_name(uint32_t i);
g32 macho_image_header(uint32_t i);
int32_t macho_image_slide(uint32_t i);			// search every loaded image
g32 macho_entry(struct image *img);
g32 macho_main(struct image *img);
void set_guest_bundle(const char *path);
int mac32_fsspec_make(const char *path, void *spec);	// fill the 70-byte record; an OSErr
int mac32_fsspec_dir(const char *dir);			// the directory id that stands for dir
int mac32_fsspec_path(const void *spec, char *buf, size_t len);	// legacy.m: POSIX path of an FSSpec mac32 filled in; an OSErr
int macho_in_quicktime(g32 addr);		// is it code of Apple's own QuickTime?
const char *macho_addr_name(g32 addr, g32 *off);	// for crash reports

// guest-side process state
extern g32 g_argv, g_envp, g_apple, g_progname;
extern int g_argc;
