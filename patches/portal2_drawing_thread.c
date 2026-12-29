// Portal 2: drawing on a thread of its own, as the other Source games on the
// Mac do.
//
// CMaterialSystem::AllowThreading(yes, core) says whether the setting mat_queue_mode counts.
// In the Mac build of Portal 2 it always writes "no", so one thread does everything. The code
// for the drawing thread is all there. Here the function keeps what it is told again, and
// returns what was there before, as in Half-Life 2. And "by default" (mat_queue_mode -1) means
// with the thread; the engine says without. mat_queue_mode 0 still switches it off.
// From Valve32 by Gabor Pinkova, https://github.com/vakesz/Valve32-MacOS (GPL-3.0-or-later).
//
// The main thread still makes and fills buffers and textures while a frame is drawn. Windows'
// Direct3D has a mode for that; libtogl, which stands in for it on the Mac, has none. So each
// call that uses the device has it to itself. Which calls those are, and that they need this,
// is from 32Silicon by Jackson Dam, https://github.com/JacksonDam/32Silicon, src/fixes/
// source_drawing.c, whose license is in third_party/LICENSE-32Silicon.txt.
#include "../src/patches.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

// words the 32-bit code shares: a queue of tickets, who has the device, where its call returns
// to, and whether all calls are covered. Without that last one, no drawing thread.
enum { NEXT = 0, SERVING = 4, OWNER = 8, RETURN = 12, READY = 16, WORDS = 32 };
static g32 words(void)
{
	static g32 at;
	if (!at) at = low_pages(4096, PROT_READ | PROT_WRITE);
	return at;
}

// Another thread is in a call. If it needs the main thread for window work, the main thread
// must not just stand here.
static void t_wait(uint32_t *args, struct hres *r)
{
	extern int ui_waiting;
	extern void ui_serve(void);
	(void)r;
	const uint32_t *serving = G2H(words() + SERVING);
	for (int turns = 0; __atomic_load_n(serving, __ATOMIC_ACQUIRE) != A(0); turns++) {
		if (pthread_main_np() && __atomic_load_n(&ui_waiting, __ATOMIC_SEQ_CST)) ui_serve();
		else if (turns < 2000) __builtin_ia32_pause();
		else usleep(20);
	}
}
static struct hfn h_wait = R("Portal 2: wait for the device (mac32 patch)", t_wait);

// ---- 32-bit code around each call --------------------------------------------------
static uint8_t *out;
static void put(const void *p, size_t n) { memcpy(out, p, n); out += n; }
static void put32(uint32_t v) { put(&v, 4); }
static void word(const char *op, size_t n, int which) { put(op, n); put32(words() + (g32)which); }
static void branch(const char *op, size_t n, g32 to) { put(op, n); put32(to - (H2G(out) + 4)); }

// how long the plain instructions are that a jump at the start of fn takes the place of
static uint32_t start_length(g32 fn)
{
	const uint8_t *p = G2H(fn), *q = p;
	while (q < p + 5) {
		if (*q >= 0x50 && *q <= 0x57) q++;				// push
		else if ((q[0] == 0x89 && q[1] == 0xe5) || (q[0] == 0x31 && q[1] == 0xc0)) q += 2;
		else if (q[0] == 0x83 && q[1] == 0xec) q += 3;			// sub $n, %esp
		else if (q[0] == 0x81 && q[1] == 0xec) q += 6;
		else if (q[0] == 0x8b && (q[1] & 0xc7) == 0x45) q += 3;		// mov n(%ebp), reg
		else return 0;
	}
	return (uint32_t)(q - p);
}

static int cover(g32 fn)
{
	const uint32_t n = start_length(fn);
	if (!n) return 0;
	const g32 original = H2G(out);
	put(G2H(fn), n);
	branch("\xe9", 1, fn + n);
	const g32 entry = H2G(out);
	put("\x65\xa1\0\0\0\0", 6);		// mov %gs:0, %eax		this thread
	word("\x3b\x05", 2, OWNER);		// cmp OWNER, %eax
	branch("\x0f\x84", 2, original);	// je original			a call within a call
	put("\xb8\1\0\0\0", 5);		// mov $1, %eax
	word("\xf0\x0f\xc1\x05", 4, NEXT);	// lock xadd %eax, NEXT		take a ticket
	word("\x3b\x05", 2, SERVING);		// cmp SERVING, %eax
	put("\x74\x07", 2);			// je 1f
	put("\x50", 1);				// push %eax
	branch("\xe8", 1, hfn_stub(&h_wait));	// call wait
	put("\x58", 1);				// pop %eax
	put("\x65\xa1\0\0\0\0", 6);		// 1: mov %gs:0, %eax
	word("\xa3", 1, OWNER);			// mov %eax, OWNER
	word("\x8f\x05", 2, RETURN);		// pop RETURN			the arguments are in place again
	branch("\xe8", 1, original);		// call original
	word("\xc7\x05", 2, OWNER); put32(0);	// movl $0, OWNER
	word("\xff\x35", 2, RETURN);		// push RETURN
	word("\xf0\xff\x05", 3, SERVING);	// lock incl SERVING		the next one, please
	put("\xc3", 1);				// ret
	uint8_t *p = G2H(fn);
	const uint32_t rel = entry - (fn + 5);
	p[0] = 0xe9;
	memcpy(p + 1, &rel, 4);
	return 1;
}

// whether a function uses the device, and does not only note something for the next draw
static int uses_device(const char *name)
{
	static const char *const classes[] = { "Device", "Texture", "BaseTexture", "CubeTexture", "VolumeTexture", "Surface",
		"VertexBuffer", "IndexBuffer", "PixelShader", "VertexShader", "Query" };
	static const char *const notes[] = { "SetRenderState", "SetSamplerState", "SetTextureStageState", "SetViewport",
		"SetScissorRect", "SetClipPlane", "SetVertexDeclaration", "SetPixelShaderConstant", "SetVertexShaderConstant",
		"SetGammaRamp", "SetFVF", "SetLight", "SetMaterial", "SetTransform", "LightEnable", "Flush", "Released",
		"BeginScene", "EndScene", "CreateE", "CreateVertexDeclaration", "TestCooperativeLevel", "ValidateDevice",
		"ShowCursor", "EvictManagedResources", "GetDeviceCaps", "GetFVF", "GetTexture", "GetType", "GetDesc",
		"GetLevelDesc", "GetLevelCount", "GetSurfaceLevel", "GetCubeMapSurface" };
	char *s;
	if (strncmp(name, "__ZN", 4)) return 0;
	const size_t n = strtoul(name + 4, &s, 10);
	if (n < 10 || n > strlen(s) || strncmp(s, "IDirect3D", 9) || s[n - 1] != '9') return 0;
	int known = 0;
	for (size_t i = 0; i < sizeof classes / sizeof classes[0]; i++)
		known |= strlen(classes[i]) + 10 == n && !strncmp(s + 9, classes[i], n - 10);
	if (!known) return 0;
	const char *method = s + n;
	if (*method == 'D') return strncmp(s + 9, "Device", 6) != 0;	// what a destructor frees, but not the device itself
	if (!strtoul(method, &s, 10)) return 0;
	for (size_t i = 0; i < sizeof notes / sizeof notes[0]; i++)
		if (!strncmp(s, notes[i], strlen(notes[i]))) return 0;
	return 1;
}

static int apply_device(struct image *img)
{
	size_t size;
	const uint8_t *file = macho_file_bytes(img, &size);
	const struct mach_header *mh = (const void *)file;
	const struct symtab_command *st = NULL;
	const struct load_command *lc = (const void *)(mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const uint8_t *)lc + lc->cmdsize))
		if (lc->cmd == LC_SYMTAB) st = (const void *)lc;
	if (!st) return 0;
	const struct nlist *sym = (const void *)(file + st->symoff);
	const g32 code = low_pages(0x4000, PROT_READ | PROT_WRITE | PROT_EXEC);
	out = G2H(code);
	int covered = 0;
	for (uint32_t i = 0; i < st->nsyms; i++) {
		const char *name = (const char *)file + st->stroff + sym[i].n_un.n_strx;
		if ((sym[i].n_type & N_STAB) || (sym[i].n_type & N_TYPE) != N_SECT || !uses_device(name)) continue;
		const g32 fn = macho_local_sym(img, name);
		if (!memcmp(G2H(fn), "\x55\x89\xe5\x5d\xe9", 5)) continue;	// only goes on to another destructor
		if (out + 256 > (uint8_t *)G2H(code) + 0x4000 || !cover(fn)) return 0;
		covered++;
	}
	if (covered < 40) return 0;
	*(uint32_t *)G2H(words() + READY) = 0xff;
	return 1;
}

// where a CMaterialSystem keeps whether threads are allowed, and the mode for -1
enum { allowed = 0x2b81, normal = 0x2a78 };
static int apply(struct image *img)
{
	const uint8_t a = (uint8_t)allowed, b = allowed >> 8, was[] = {
		0x55, 0x89, 0xe5, 0x8b, 0x45, 0x08,		// push %ebp; mov %esp, %ebp; mov 8(%ebp), %eax
		0xc6, 0x80, a, b, 0, 0, 0,			// movb $0, allowed(%eax)
		0x31, 0xc0, 0x5d, 0xc3,				// xor %eax, %eax; pop %ebp; ret
	};
	uint8_t now[] = {
		0x8a, 0x4d, 0x0c,				// mov 12(%ebp), %cl
		0x22, 0x0d, 0, 0, 0, 0,				// and READY, %cl
		0x86, 0x88, a, b, 0, 0,				// xchg %cl, allowed(%eax)
		0x0f, 0xb6, 0xc1, 0x5d, 0xc3,			// movzbl %cl, %eax; pop %ebp; ret
	};
	const uint32_t ready = words() + READY;
	memcpy(now + 5, &ready, 4);
	const g32 at = macho_local_sym(img, "__ZN15CMaterialSystem14AllowThreadingEbi");
	if (!at || memcmp(G2H(at), was, sizeof was)) return 0;
	// in CMaterialSystem::EndFrame: mov mat_queue_mode, %edi; test %edi, %edi; jns; mov the default, %edi
	const uint8_t pick[] = { 0x8b, 0x78, 0x30, 0x85, 0xff, 0x79, 0x06, 0x8b, 0xbb, (uint8_t)normal, normal >> 8, 0, 0 };
	static const uint8_t threaded[] = { 0xbf, 2, 0, 0, 0, 0x90 };	// mov $2, %edi; nop
	const g32 end = macho_local_sym(img, "__ZN15CMaterialSystem8EndFrameEv");
	uint8_t *mode = end ? memmem(G2H(end), 0x200, pick, sizeof pick) : NULL;
	if (!mode) return 0;
	memcpy(G2H(at + 6), now, sizeof now);			// long nops follow the function
	memcpy(mode + 7, threaded, sizeof threaded);
	return 1;
}

const struct guest_patch patch_portal2_drawing_thread = {
	.library = "materialsystem.dylib",
	.sha256 = "04a4f0433979c533fd1b5d7691bc7af5d65cb2affbd132723f44cb4749a7df96",
	.game = "Portal 2",
	.what = "drawing runs on a thread of its own",
	.apply = apply,
};
const struct guest_patch patch_portal2_device = {
	.library = "libtogl.dylib",
	.sha256 = "4a2dce67e6198010a243064dd572436a14ee63432d91dee4dfbe3ca5e10ab96f",
	.game = "Portal 2",
	.what = "one thread at a time uses the graphics device",
	.apply = apply_device,
};
