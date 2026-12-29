// Portal 2: drawing on a thread of its own, as the other Source games on the
// Mac do.
//
// CMaterialSystem::AllowThreading(yes, core) says whether the setting mat_queue_mode counts.
// In the Mac build of Portal 2 it always writes "no", so one thread does everything. The code
// for the drawing thread is all there. Here the function keeps what it is told again, and
// returns what was there before, as in Half-Life 2. And "by default" (mat_queue_mode -1) means
// with the thread; the engine says without. mat_queue_mode 0 still switches it off.
// From Valve32 by Gabor Pinkova, https://github.com/vakesz/Valve32-MacOS (GPL-3.0-or-later).
#include "../src/patches.h"
#include <string.h>

// where a CMaterialSystem keeps whether threads are allowed, and the mode for -1
enum { allowed = 0x2b81, normal = 0x2a78 };
static int apply(struct image *img)
{
	const uint8_t a = (uint8_t)allowed, b = allowed >> 8, was[] = {
		0x55, 0x89, 0xe5, 0x8b, 0x45, 0x08,		// push %ebp; mov %esp, %ebp; mov 8(%ebp), %eax
		0xc6, 0x80, a, b, 0, 0, 0,			// movb $0, allowed(%eax)
		0x31, 0xc0, 0x5d, 0xc3,				// xor %eax, %eax; pop %ebp; ret
	}, now[] = {
		0x8a, 0x4d, 0x0c,				// mov 12(%ebp), %cl
		0x86, 0x88, a, b, 0, 0,				// xchg %cl, allowed(%eax)
		0x0f, 0xb6, 0xc1, 0x5d, 0xc3,			// movzbl %cl, %eax; pop %ebp; ret
	};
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
