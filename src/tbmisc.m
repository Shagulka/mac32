// The rest of what Apple's 32-bit QuickTime 7 calls that 64-bit macOS lacks
// (see toolbox.c): bundle resource files, Gestalt values, Pascal strings, dates.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <objc/runtime.h>
#include "toolbox.h"
#include <limits.h>
#include <pthread.h>
#include <string.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void t_no(uint32_t *args, struct hres *r) { (void)args; RET(0); }

int tb_res_open(const char *path);	// toolbox.c
// Bundle.rsrc next to the executable's name, as CoreFoundation did it
static void t_CFBundleOpenBundleResourceMap(uint32_t *args, struct hres *r)
{
	CFBundleRef b = hobj_unwrap(A(0));
	NSBundle *n = b ? [NSBundle bundleWithURL:[(NSURL *)CFBundleCopyBundleURL(b) autorelease]] : nil;
	NSString *exe = [n objectForInfoDictionaryKey:@"CFBundleExecutable"];
	NSString *p = exe ? [n pathForResource:exe ofType:@"rsrc"] : nil;
	RET(p ? tb_res_open(p.fileSystemRepresentation) : -1);
}
static void t_CFBundleGetFunctionPointerForName(uint32_t *args, struct hres *r)
{
	char nm[256] = "_";
	CFStringGetCString(hobj_unwrap(A(1)), nm + 1, sizeof nm - 1, kCFStringEncodingUTF8);
	g32 a = host_lookup(nm);
	if (!a) a = macho_find_any(nm);
	LOG("CFBundleGetFunctionPointerForName(%s): %#x\n", nm + 1, a);
	RET(a);
}

// CoreFoundation classes QuickTime makes for itself. The object is a guest block
// (8 bytes of CF header, then the class's fields) tied to a small host object,
// which counts references and calls the class's finalize.
// class record: version 0, name 4, init 8, copy 12, finalize 16, equal 20, hash 24
@interface M32CFObject : NSObject { @public g32 block, finalize; }
@end
@implementation M32CFObject
- (void)dealloc
{
	if (finalize) gcall(finalize, 1, block);
	P32(block) = 0;			// a new object at this host address gets a new block
	[super dealloc];
}
@end
static g32 cfclass[64];
static uint32_t ncfclass;
static void t_CFRuntimeRegisterClass(uint32_t *args, struct hres *r)
{
	if (ncfclass == 64) { RET(0); return; }
	cfclass[ncfclass++] = A(0);
	RET(0x4d330000 + ncfclass);
}
static void t_CFRuntimeCreateInstance(uint32_t *args, struct hres *r)
{
	// (allocator, type id, extra bytes, category)
	g32 hobj_wrap_block(void *h, uint32_t size, g32 first_word);
	uint32_t i = A(1) - 0x4d330001;
	if (i >= ncfclass) { RET(0); return; }
	M32CFObject *o = [M32CFObject new];
	o->block = hobj_wrap_block(o, 8 + A(2), A(1));
	o->finalize = P32(cfclass[i] + 16);
	if (P32(cfclass[i] + 8)) gcall(P32(cfclass[i] + 8), 1, o->block);
	RET(o->block);
}

static struct { uint32_t sel, val; } gv[64];
static int ngv;
static int gset(uint32_t sel, uint32_t v)
{
	for (int i = 0; i < ngv; i++) if (gv[i].sel == sel) { gv[i].val = v; return 0; }
	if (ngv == 64) return -108;
	gv[ngv].sel = sel;
	gv[ngv++].val = v;
	return 0;
}
static void t_SetGestaltValue(uint32_t *args, struct hres *r) { RET(gset(A(0), A(1))); }
static void t_Gestalt(uint32_t *args, struct hres *r)
{
	for (int i = 0; i < ngv; i++) if (gv[i].sel == A(0)) { if (A(1)) P32(A(1)) = gv[i].val; RET(0); return; }
	SInt32 v = 0;
	int e = (int16_t)Gestalt(A(0), &v);
	if (A(0) == 'sysv') v = 0x1058, e = 0;		// the last system this QuickTime was made for
	if (A(0) == 'sys1') v = 10, e = 0;
	if (A(0) == 'sys2') v = 5, e = 0;
	if (A(0) == 'sys3') v = 8, e = 0;
	if (A(1)) P32(A(1)) = (uint32_t)v;
	RET(e);
}

static void t_p2cstrcpy(uint32_t *args, struct hres *r) { uint8_t n = P8(A(1)); memmove(G2H(A(0)), (char *)G2H(A(1)) + 1, n); P8(A(0) + n) = 0; RET(A(0)); }
static void t_c2pstrcpy(uint32_t *args, struct hres *r) { size_t n = MIN(strlen(G2H(A(1))), 255u); memmove((char *)G2H(A(0)) + 1, G2H(A(1)), n); P8(A(0)) = (uint8_t)n; RET(A(0)); }
static void t_CopyPascalStringToC(uint32_t *args, struct hres *r) { uint8_t n = P8(A(0)); memmove(G2H(A(1)), (char *)G2H(A(0)) + 1, n); P8(A(1) + n) = 0; RET(0); }
static void t_CopyCStringToPascal(uint32_t *args, struct hres *r) { size_t n = MIN(strlen(G2H(A(0))), 255u); memmove((char *)G2H(A(1)) + 1, G2H(A(0)), n); P8(A(1)) = (uint8_t)n; RET(0); }
static void t_NumToString(uint32_t *args, struct hres *r) { char b[16]; int n = snprintf(b, sizeof b, "%d", (int32_t)A(0)); P8(A(1)) = (uint8_t)n; memcpy((char *)G2H(A(1)) + 1, b, (size_t)n); RET(0); }
static void t_StringToNum(uint32_t *args, struct hres *r) { char b[256] = ""; memcpy(b, (char *)G2H(A(0)) + 1, P8(A(0))); P32(A(1)) = (uint32_t)atoi(b); RET(0); }
static void t_EqualString(uint32_t *args, struct hres *r)
{
	uint8_t n = P8(A(0));
	const char *a = (char *)G2H(A(0)) + 1, *b = (char *)G2H(A(1)) + 1;
	RET(n == P8(A(1)) && !((A(2) & 0xff) ? strncmp(a, b, n) : strncasecmp(a, b, n)));
}
static void t_GetDateTime(uint32_t *args, struct hres *r) { P32(A(0)) = (uint32_t)(CFAbsoluteTimeGetCurrent() + 3061152000.0 + (double)[NSTimeZone localTimeZone].secondsFromGMT); RET(0); }
static void t_Delay(uint32_t *args, struct hres *r) { usleep(A(0) * 16667); if (A(1)) P32(A(1)) = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 16666667); RET(0); }
static void t_CompareAndSwap(uint32_t *args, struct hres *r) { uint32_t o = A(0); RET(__atomic_compare_exchange_n((uint32_t *)G2H(A(2)), &o, A(1), 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)); }
static void t_AddAtomic(uint32_t *args, struct hres *r) { RET(__atomic_fetch_add((uint32_t *)G2H(A(1)), A(0), __ATOMIC_SEQ_CST)); }
static void t_main(uint32_t *args, struct hres *r) { (void)args; RET(pthread_main_np()); }
static void t_yes(uint32_t *args, struct hres *r) { (void)args; RET(1); }
static g32 progname;
static void t_getprogname(uint32_t *args, struct hres *r) { (void)args; if (!progname) progname = gstrdup("mac32"); RET(progname); }

// UTCDateTime / LocalDateTime: high 16 bits, low 32, fraction 16
static int shift_time(g32 in, g32 out, int sign)
{
	int64_t s = (int64_t)P16(in) << 32 | P32(in + 2);
	s += sign * [NSTimeZone localTimeZone].secondsFromGMT;
	uint16_t f = P16(in + 6);
	P16(out) = (uint16_t)(s >> 32); P32(out + 2) = (uint32_t)s; P16(out + 6) = f;
	return 0;
}
static void t_LocalToUTC(uint32_t *args, struct hres *r) { P32(A(1)) = A(0) - (uint32_t)[NSTimeZone localTimeZone].secondsFromGMT; RET(0); }
static void t_UTCToLocal(uint32_t *args, struct hres *r) { P32(A(1)) = A(0) + (uint32_t)[NSTimeZone localTimeZone].secondsFromGMT; RET(0); }
static void t_LocalToUTCDateTime(uint32_t *args, struct hres *r) { RET(shift_time(A(0), A(1), -1)); }
static void t_UTCToLocalDateTime(uint32_t *args, struct hres *r) { RET(shift_time(A(0), A(1), 1)); }

// CarbonCore's private threads and semaphores. The guest's semaphore is a block
// it owns, which may be all zero to start with; its first word becomes ours.
static dispatch_semaphore_t tsem(g32 s)
{
	static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
	pthread_mutex_lock(&lk);
	if (!P32(s)) P32(s) = hobj_wrap((void *)dispatch_semaphore_create(0));
	dispatch_semaphore_t d = hobj_unwrap(P32(s));
	pthread_mutex_unlock(&lk);
	return d;
}
static void t_TSInitSemaphore(uint32_t *args, struct hres *r)
{
	P32(A(0)) = 0;
	for (uint32_t i = 0; i < A(1); i++) dispatch_semaphore_signal(tsem(A(0)));
	RET(0);
}
static void t_TSDestroySemaphore(uint32_t *args, struct hres *r) { P32(A(0)) = 0; RET(0); }	// kept alive: a signal may still be on its way out
static void t_TSSignalSemaphore(uint32_t *args, struct hres *r) { dispatch_semaphore_signal(tsem(A(0))); RET(0); }
static void t_TSDurationToTimeSpec(uint32_t *args, struct hres *r)	// (Duration, timespec *) -> the timespec, or 0 for ever
{
	int32_t d = (int32_t)A(0);
	if (d == 0x7fffffff) { RET(0); return; }
	int64_t ns = d >= 0 ? (int64_t)d * 1000000 : -(int64_t)d * 1000;
	P32(A(1)) = (uint32_t)(ns / 1000000000);
	P32(A(1) + 4) = (uint32_t)(ns % 1000000000);
	RET(A(1));
}
static void t_TSWaitOnSemaphoreRelative(uint32_t *args, struct hres *r)
{
	dispatch_time_t t = A(1) ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)P32(A(1)) * 1000000000 + P32(A(1) + 4)) : DISPATCH_TIME_FOREVER;
	RET(dispatch_semaphore_wait(tsem(A(0)), t) ? -29296 : 0);
}
static void t_TSCreateThread(uint32_t *args, struct hres *r)	// (entry, argument, policy, detached)
{
	g32 t = gcalloc(1, 4);
	uint32_t a[4] = { t, 0, A(0), A(1) };
	extern void thunk_pthread_create(uint32_t *args, struct hres *r);
	thunk_pthread_create(a, r);
	RET(r->rax ? 0 : P32(t));
	gfree(t);
}


// event loop timers: run loop timers. An event loop is its CFRunLoop.
@interface M32Timer : NSObject { @public g32 fn, data, me; CFRunLoopTimerRef t; }
@end
@implementation M32Timer
@end
static void timer_fire(CFRunLoopTimerRef t, void *info) { (void)t; M32Timer *m = info; @autoreleasepool { gcall(m->fn, 2, m->me, m->data); } }
static void t_InstallEventLoopTimer(uint32_t *args, struct hres *r)
{
	// (loop, double delay, double interval, handler, data, EventLoopTimerRef *)
	double delay, every;
	memcpy(&delay, &args[1], 8);
	memcpy(&every, &args[3], 8);
	M32Timer *m = [M32Timer new];		// kept: a removed timer may still be named
	m->fn = A(5);
	m->data = A(6);
	m->me = hobj_wrap(m);
	CFRunLoopTimerContext c = { 0, m, NULL, NULL, NULL };
	// delay for ever: a timer that waits for SetEventLoopTimerNextFireTime. One
	// that must live on past its first firing needs an interval; the host drops others.
	CFAbsoluteTime at = delay < 0 ? CFAbsoluteTimeGetCurrent() + 1e9 : CFAbsoluteTimeGetCurrent() + delay;
	m->t = CFRunLoopTimerCreate(NULL, at, every > 0 ? every : 1e9, 0, 0, timer_fire, &c);
	CFRunLoopAddTimer(A(0) ? hobj_unwrap(A(0)) : CFRunLoopGetMain(), m->t, kCFRunLoopCommonModes);
	if (A(7)) P32(A(7)) = m->me;
	RET(0);
}
static void t_SetEventLoopTimerNextFireTime(uint32_t *args, struct hres *r)
{
	M32Timer *m = hobj_unwrap(A(0));
	double d;
	memcpy(&d, &args[1], 8);
	if (m && m->t) CFRunLoopTimerSetNextFireDate(m->t, CFAbsoluteTimeGetCurrent() + (d < 0 ? 1e9 : d));
	RET(m && m->t ? 0 : -9860);
}
static void t_RemoveEventLoopTimer(uint32_t *args, struct hres *r)
{
	M32Timer *m = hobj_unwrap(A(0));
	if (m && m->t) { CFRunLoopTimerInvalidate(m->t); CFRelease(m->t); m->t = NULL; }
	RET(0);
}
static void t_GetCurrentEventLoop(uint32_t *args, struct hres *r) { (void)args; RET(hobj_wrap(CFRunLoopGetCurrent())); }
static void t_GetMainEventLoop(uint32_t *args, struct hres *r) { (void)args; RET(hobj_wrap(CFRunLoopGetMain())); }
static void t_GetCurrentThread(uint32_t *args, struct hres *r) { P32(A(0)) = pthread_main_np() ? 2 : pthread_mach_thread_np(pthread_self()); RET(0); }
static void t_GetThreadState(uint32_t *args, struct hres *r) { if (A(1)) P16(A(1)) = 2; RET(0); }	// running

// Allocators made by the guest. QuickTime also uses one as a plain counted
// object: it asks for the context back and relies on the release call.
// context: version 0, info 4, retain 8, release 12, describe 16, allocate 20,
// reallocate 24, deallocate 28, preferred size 32
@interface M32Allocator : NSObject { @public uint32_t c[9]; }
@end
@implementation M32Allocator
- (void)dealloc { if (c[3]) gcall(c[3], 1, c[1]); [super dealloc]; }
@end
static M32Allocator *galloc_of(g32 a) { id o = a ? hobj_unwrap(a) : nil; return [o isKindOfClass:[M32Allocator class]] ? o : nil; }
static void t_CFAllocatorCreate(uint32_t *args, struct hres *r)
{
	M32Allocator *m = [M32Allocator new];
	memcpy(m->c, G2H(A(1)), 36);
	if (m->c[2]) m->c[1] = gcall(m->c[2], 1, m->c[1]);
	RET(hobj_wrap(m));
}
// the default allocator's own functions, which a guest may keep and call
static void t_defalloc(uint32_t *args, struct hres *r) { RET(gmalloc(A(0))); }
static void t_defrealloc(uint32_t *args, struct hres *r) { RET(grealloc(A(0), A(1))); }
static void t_deffree(uint32_t *args, struct hres *r) { gfree(A(0)); RET(0); }
static void t_CFAllocatorGetContext(uint32_t *args, struct hres *r)
{
	M32Allocator *m = galloc_of(A(0));
	uint32_t v = P32(A(1));
	if (m) memcpy(G2H(A(1)), m->c, 36);
	else {
		static struct hfn f[3] = { R("_cf_default_allocate", t_defalloc), R("_cf_default_reallocate", t_defrealloc), R("_cf_default_deallocate", t_deffree) };
		memset(G2H(A(1)), 0, 36);
		for (int i = 0; i < 3; i++) P32(A(1) + 20 + 4 * (g32)i) = hfn_stub(&f[i]);
	}
	P32(A(1)) = v;
	RET(0);
}
static void t_CFAllocatorAllocate(uint32_t *args, struct hres *r) { M32Allocator *m = galloc_of(A(0)); RET(m && m->c[5] ? gcall(m->c[5], 3, A(1), A(2), m->c[1]) : gmalloc(A(1))); }
static void t_CFAllocatorReallocate(uint32_t *args, struct hres *r) { M32Allocator *m = galloc_of(A(0)); RET(m && m->c[6] ? gcall(m->c[6], 4, A(1), A(2), A(3), m->c[1]) : grealloc(A(1), A(2))); }
static void t_CFAllocatorDeallocate(uint32_t *args, struct hres *r) { M32Allocator *m = galloc_of(A(0)); if (m && m->c[7]) gcall(m->c[7], 2, A(1), m->c[1]); else if (!m || !m->c[5]) gfree(A(1)); RET(0); }
static void t_S64Compare(uint32_t *args, struct hres *r) { int64_t a = (int64_t)((uint64_t)A(1) << 32 | A(0)), b = (int64_t)((uint64_t)A(3) << 32 | A(2)); RET(a < b ? -1 : a > b); }
static void t_U64Compare(uint32_t *args, struct hres *r) { uint64_t a = (uint64_t)A(1) << 32 | A(0), b = (uint64_t)A(3) << 32 | A(2); RET(a < b ? -1 : a > b); }
static void t_UpperString(uint32_t *args, struct hres *r) { uint8_t *s = G2H(A(0)); for (int i = 1; i <= s[0]; i++) if (s[i] >= 'a' && s[i] <= 'z') s[i] -= 32; RET(0); }
static void t_ICfail(uint32_t *args, struct hres *r) { (void)args; RET(-666); }	// Internet Config is gone: no such setting
// (task, 64-bit address, 64-bit size): the decoders free what vm_allocate gave them
static void t_mach_vm_deallocate(uint32_t *args, struct hres *r) { if (A(1) && !A(2)) low_free(A(1)); RET(0); }
static void t_param(uint32_t *args, struct hres *r) { (void)args; RET(-50); }
static void t_NoResourceList(uint32_t *args, struct hres *r) { if (A(6)) P32(A(6)) = 0; RET(-192); }

// CFData whose bytes are guest memory: QuickTime keeps records in them and
// writes to those through CFDataGetBytePtr.
@interface M32Data : NSMutableData { @public g32 p; uint32_t len, cap; M32Allocator *a; }
@end
@implementation M32Data
- (NSUInteger)length { return len; }
- (const void *)bytes { return G2H(p); }
- (void *)mutableBytes { return G2H(p); }
- (void)setLength:(NSUInteger)n
{
	if (n > cap) { cap = (uint32_t)n * 2; p = grealloc(p, cap + 16); }
	if (n > len) memset((char *)G2H(p) + len, 0, n - len);
	len = (uint32_t)n;
}
- (Class)classForCoder { return [NSMutableData class]; }
- (void)dealloc
{
	if (a && a->c[7]) gcall(a->c[7], 2, p, a->c[1]);
	else gfree(p);
	[a release];
	[super dealloc];
}
@end
static g32 data_new(g32 alloc, const void *b, uint32_t n)
{
	M32Data *d = [M32Data alloc];
	d = [d init];
	d->a = [galloc_of(alloc) retain];
	d->p = d->a && d->a->c[5] ? gcall(d->a->c[5], 3, n + 16, 0, d->a->c[1]) : gmalloc(n + 16);
	d->len = d->cap = n;
	if (n && b) memcpy(G2H(d->p), b, n);
	return hobj_wrap(d);
}
static void t_CFDataCreate(uint32_t *args, struct hres *r) { RET(data_new(A(0), A(1) ? G2H(A(1)) : NULL, A(2))); }
static void t_CFDataCreateMutable(uint32_t *args, struct hres *r) { RET(data_new(0, NULL, 0)); (void)args; }
static void t_CFDataCreateMutableCopy(uint32_t *args, struct hres *r) { NSData *d = hobj_unwrap(A(2)); RET(d ? data_new(0, d.bytes, (uint32_t)d.length) : 0); }
static void t_CFDataCreateCopy(uint32_t *args, struct hres *r) { NSData *d = hobj_unwrap(A(1)); RET(d ? data_new(A(0), d.bytes, (uint32_t)d.length) : 0); }
static void t_CFDataGetBytePtr(uint32_t *args, struct hres *r)
{
	NSData *d = hobj_unwrap(A(0));
	if (!d) { RET(0); return; }
	if (![d isKindOfClass:[M32Data class]]) {
		// the host's own data: one guest copy, kept as long as the data is
		static char key;
		M32Data *c = objc_getAssociatedObject(d, &key);
		if (!c) {
			c = hobj_unwrap(data_new(0, d.bytes, (uint32_t)d.length));
			objc_setAssociatedObject(d, &key, c, OBJC_ASSOCIATION_RETAIN);
			[c release];
		}
		d = c;
	}
	RET(((M32Data *)d)->p);
}

static void t_Random(uint32_t *args, struct hres *r)	// QuickDraw's own: seed * 16807 mod 2^31-1, low word
{
	(void)args;
	static uint32_t seed = 1;
	seed = (uint32_t)((uint64_t)seed * 16807 % 0x7fffffff);
	int16_t v = (int16_t)seed;
	RET((uint32_t)(v == INT16_MIN ? 0 : v));
}
static void t_IdenticalText(uint32_t *args, struct hres *r)	// 0 if the same but for case
{
	uint32_t a = A(2) & 0xffff, b = A(3) & 0xffff;
	RET(a != b || strncasecmp(G2H(A(0)), G2H(A(1)), a));
}
// a DateTimeRec: year, month, day, hour, minute, second, day of the week from 1
// for Sunday; seconds count from 1904, local time
static void t_DateToSeconds(uint32_t *args, struct hres *r)
{
	(void)r;
	int16_t *d = G2H(A(0));
	struct tm t = { .tm_year = d[0] - 1900, .tm_mon = d[1] - 1, .tm_mday = d[2], .tm_hour = d[3], .tm_min = d[4], .tm_sec = d[5] };
	P32(A(1)) = (uint32_t)((int64_t)timegm(&t) + 2082844800);
}
static void t_SecondsToDate(uint32_t *args, struct hres *r)
{
	(void)r;
	time_t s = (time_t)A(0) - 2082844800;
	struct tm t;
	gmtime_r(&s, &t);
	int16_t *d = G2H(A(1));
	d[0] = (int16_t)(t.tm_year + 1900); d[1] = (int16_t)(t.tm_mon + 1); d[2] = (int16_t)t.tm_mday;
	d[3] = (int16_t)t.tm_hour; d[4] = (int16_t)t.tm_min; d[5] = (int16_t)t.tm_sec; d[6] = (int16_t)(t.tm_wday + 1);
}
static void date_out(uint32_t secs, const char *fmt, g32 out)	// as a Pascal string
{
	time_t s = (time_t)secs - 2082844800;
	struct tm t;
	char b[128];
	gmtime_r(&s, &t);
	size_t n = strftime(b, sizeof b, fmt, &t);
	P8(out) = (uint8_t)n;
	memcpy(G2H(out + 1), b, n);
}
static void t_LongSecondsToDate(uint32_t *args, struct hres *r)	// (64-bit seconds *, LongDateRec *): era first
{
	(void)r;
	int64_t v;
	memcpy(&v, G2H(A(0)), 8);
	uint32_t x[2] = { (uint32_t)v, A(1) + 2 };
	P16(A(1)) = 0;
	t_SecondsToDate(x, r);
}
static void t_ReadLocation(uint32_t *args, struct hres *r)	// latitude, longitude, seconds from GMT with a daylight flag on top
{
	(void)r;
	P32(A(0)) = P32(A(0) + 4) = 0;
	P32(A(0) + 8) = (uint32_t)NSTimeZone.localTimeZone.secondsFromGMT & 0xffffff;
}
static void t_CompareString(uint32_t *args, struct hres *r)	// two Pascal strings: -1, 0, 1
{
	uint32_t a = P8(A(0)), b = P8(A(1));
	int c = strncasecmp(G2H(A(0) + 1), G2H(A(1) + 1), MIN(a, b));
	RET(c ? (c < 0 ? -1 : 1) : a == b ? 0 : a < b ? -1 : 1);
}
static void t_nothing(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static void t_DateString(uint32_t *args, struct hres *r) { (void)r; date_out(A(0), (A(1) & 0xff) == 0 ? "%m/%d/%y" : (A(1) & 0xff) == 1 ? "%A, %B %e, %Y" : "%a, %b %e, %Y", A(2)); }
static void t_TimeString(uint32_t *args, struct hres *r) { (void)r; date_out(A(0), A(1) & 0xff ? "%I:%M:%S %p" : "%I:%M %p", A(2)); }
static struct hfn misc[] = {
	R("__InitHLTB", t_no), R("_CFBundleOpenBundleResourceMap", t_CFBundleOpenBundleResourceMap), R("_CFBundleCloseBundleResourceMap", t_no),
	R("_CFBundleGetFunctionPointerForName", t_CFBundleGetFunctionPointerForName),
	R("__CFRuntimeRegisterClass", t_CFRuntimeRegisterClass), R("__CFRuntimeCreateInstance", t_CFRuntimeCreateInstance),
	R("_Gestalt", t_Gestalt), R("_NewGestaltValue", t_SetGestaltValue), R("_SetGestaltValue", t_SetGestaltValue), R("_ReplaceGestaltValue", t_SetGestaltValue),
	R("_RegisterSystemControlDefinition", t_no), R("_NQDMisc", t_no), R("_HIObjectRegisterSubclass", t_no),
	R("_p2cstrcpy", t_p2cstrcpy), R("_c2pstrcpy", t_c2pstrcpy), R("_CopyPascalStringToC", t_CopyPascalStringToC), R("_CopyCStringToPascal", t_CopyCStringToPascal),
	R("_LongSecondsToDate", t_LongSecondsToDate), R("_ReadLocation", t_ReadLocation), R("_CompareString", t_CompareString), R("__objcInit", t_nothing),
	R("_Random", t_Random), R("_IdenticalText", t_IdenticalText), R("_DateToSeconds", t_DateToSeconds), R("_SecondsToDate", t_SecondsToDate),
	R("_DateString", t_DateString), R("_TimeString", t_TimeString),
	R("_NumToString", t_NumToString), R("_StringToNum", t_StringToNum), R("_EqualString", t_EqualString), R("_GetDateTime", t_GetDateTime), R("_Delay", t_Delay),
	R("_CompareAndSwap", t_CompareAndSwap), R("_AddAtomic", t_AddAtomic),
	R("_pthread_main_np", t_main), R("_pthread_is_threaded_np", t_yes), R("_getprogname", t_getprogname),
	R("_ConvertLocalTimeToUTC", t_LocalToUTC), R("_ConvertUTCToLocalTime", t_UTCToLocal), R("_ConvertLocalToUTCDateTime", t_LocalToUTCDateTime), R("_ConvertUTCToLocalDateTime", t_UTCToLocalDateTime),
	R("_TSInitSemaphore", t_TSInitSemaphore), R("_TSDestroySemaphore", t_TSDestroySemaphore), R("_TSSignalSemaphore", t_TSSignalSemaphore),
	R("_TSDurationToTimeSpec", t_TSDurationToTimeSpec), R("_TSWaitOnSemaphoreRelative", t_TSWaitOnSemaphoreRelative), R("_TSCreateThreadWithPolicy", t_TSCreateThread),
	R("_CGSServerOperationState", t_no),
	R("_InstallEventLoopTimer", t_InstallEventLoopTimer), R("_InstallEventLoopIdleTimer", t_InstallEventLoopTimer),
	R("_SetEventLoopTimerNextFireTime", t_SetEventLoopTimerNextFireTime), R("_RemoveEventLoopTimer", t_RemoveEventLoopTimer),
	R("_GetCurrentEventLoop", t_GetCurrentEventLoop), R("_GetMainEventLoop", t_GetMainEventLoop), R("_GetThreadState", t_GetThreadState),
	R("_GetCurrentThread", t_GetCurrentThread),
	R("_CFAllocatorCreate", t_CFAllocatorCreate), R("_CFAllocatorGetContext", t_CFAllocatorGetContext), R("_CFAllocatorAllocate", t_CFAllocatorAllocate),
	R("_CFAllocatorReallocate", t_CFAllocatorReallocate), R("_CFAllocatorDeallocate", t_CFAllocatorDeallocate),
	R("_S64Compare", t_S64Compare), R("_U64Compare", t_U64Compare), R("_UpperString", t_UpperString), R("_IntlScript", t_no), R("_GetScriptVariable", t_no),
	R("_ICStart", t_ICfail), R("_ICStop", t_no), R("_ICMapTypeCreator", t_ICfail), R("_ICMapFilename", t_ICfail), R("_ICGetPref", t_ICfail), R("_ICFindPrefHandle", t_ICfail), R("_ICBegin", t_ICfail), R("_ICEnd", t_no),
	R("_GetForkPhysicalInfo", t_param), R("_GetComponentPublicResourceList", t_NoResourceList),
	R("_CFDataCreate", t_CFDataCreate), R("_CFDataCreateMutable", t_CFDataCreateMutable), R("_CFDataCreateMutableCopy", t_CFDataCreateMutableCopy),
	R("_CFDataCreateCopy", t_CFDataCreateCopy), R("_CFDataGetBytePtr", t_CFDataGetBytePtr), R("_CFDataGetMutableBytePtr", t_CFDataGetBytePtr),
	R("_DTCurrentContextIsDeferredTask", t_no), R("_mach_vm_deallocate", t_mach_vm_deallocate),
	R("__MPIsFullyInitialized", t_yes),
};

// Values QuickTime reads out of the system's libraries. A program or library
// that asks for a value mac32 does not have reads the stub's code instead, so
// a zero must be here too: with kCFUseCollectableAllocator on, QuickTime hands
// its classes' finalize functions to the garbage collector, and no frame's
// buffer is ever freed.
static void init_zero(g32 a) { P32(a) = 0; }
static void init_pi(g32 a) { long double v = 3.14159265358979323846264338327950288L; memcpy(G2H(a), &v, 10); }
static void init_since1970(g32 a) { double v = 978307200; memcpy(G2H(a), &v, 8); }
static void init_pagesize(g32 a) { P32(a) = 4096; }
static double w_nan(const char *s) { return nan(s); }
static struct hfn values[] = {
	D("_kCFUseCollectableAllocator", 4, init_zero), D("_pi", 16, init_pi), D("_vm_page_size", 4, init_pagesize),
	D("_kCFAbsoluteTimeIntervalSince1970", 8, init_since1970), D("_kCFTypeSetCallBacks", 24, init_zero),
	G("_nan", w_nan, "d:p"),
};
void thunks_tbmisc_init(void) { if (macho_quicktime_root()) { OVERRIDE(misc); OVERRIDE(values); } }
