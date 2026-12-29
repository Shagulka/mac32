// CFAllocatorCreate: CoreFoundation calls the program's own allocator
// callbacks, with the program's info pointer, and the memory it hands back
// is memory the program can use.
typedef const void *CFAllocatorRef;
typedef long CFIndex;
typedef unsigned long CFOptionFlags;
typedef struct {
	CFIndex version;
	void *info;
	const void *(*retain)(const void *);
	void (*release)(const void *);
	const void *(*copyDescription)(const void *);
	void *(*allocate)(CFIndex, CFOptionFlags, void *);
	void *(*reallocate)(void *, CFIndex, CFOptionFlags, void *);
	void (*deallocate)(void *, void *);
	CFIndex (*preferredSize)(CFIndex, CFOptionFlags, void *);
} CFAllocatorContext;
_Static_assert(sizeof(CFAllocatorContext) == 36, "i386 CFAllocatorContext size");

extern CFAllocatorRef CFAllocatorCreate(CFAllocatorRef, CFAllocatorContext *);
extern void *CFAllocatorAllocate(CFAllocatorRef, CFIndex, CFOptionFlags);
extern void *CFAllocatorReallocate(CFAllocatorRef, void *, CFIndex, CFOptionFlags);
extern void CFAllocatorDeallocate(CFAllocatorRef, void *);
extern CFIndex CFAllocatorGetPreferredSizeForSize(CFAllocatorRef, CFIndex, CFOptionFlags);
extern void CFRelease(const void *);
extern void *malloc(unsigned long);
extern void *realloc(void *, unsigned long);
extern void free(void *);

struct counts { int allocs, reallocs, frees, retains, releases; };

static const void *on_retain(const void *info) { ((struct counts *)info)->retains++; return info; }
static void on_release(const void *info) { ((struct counts *)info)->releases++; }
static void *on_allocate(CFIndex size, CFOptionFlags hint, void *info)
{
	((struct counts *)info)->allocs++;
	return malloc(size);
}
static void *on_reallocate(void *p, CFIndex size, CFOptionFlags hint, void *info)
{
	((struct counts *)info)->reallocs++;
	return realloc(p, size);
}
static void on_deallocate(void *p, void *info)
{
	((struct counts *)info)->frees++;
	free(p);
}
static CFIndex on_preferred(CFIndex size, CFOptionFlags hint, void *info) { return (size + 63) & ~63; }

int main(void)
{
	struct counts c = { 0 };
	CFAllocatorContext context = {
		0, &c, on_retain, on_release, 0, on_allocate, on_reallocate, on_deallocate, on_preferred,
	};
	CFAllocatorRef a = CFAllocatorCreate(0, &context);
	if (!a) return 1;
	if (c.retains != 1) return 2;

	int before = c.allocs;
	unsigned char *p = CFAllocatorAllocate(a, 100, 0);
	if (!p || c.allocs != before + 1) return 3;
	for (int i = 0; i < 100; i++) p[i] = (unsigned char)i;

	p = CFAllocatorReallocate(a, p, 5000, 0);
	if (!p || c.reallocs != 1) return 4;
	for (int i = 0; i < 100; i++) if (p[i] != (unsigned char)i) return 5;

	if (CFAllocatorGetPreferredSizeForSize(a, 100, 0) != 128) return 6;

	CFAllocatorDeallocate(a, p);
	if (c.frees != 1) return 7;

	CFRelease(a);
	return c.releases == 1 ? 0 : 8;
}
