// CoreFoundation arrays, dictionaries and sets for programs that keep plain
// numbers or their own structs in them (no callbacks, or callbacks of their
// own), as Apple's 32-bit QuickTime 7 does (see toolbox.c). Such a side of a
// collection is "raw": the host collection holds the guest's 32-bit value as it
// is. The other sides hold host objects, as everywhere else in mac32.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include "toolbox.h"
#include <pthread.h>
#include <string.h>

enum { RAWV = 1, RAWK = 2 };
static char rawkey;
static uint32_t rawof(const void *c) { return c ? (uint32_t)(uintptr_t)objc_getAssociatedObject((id)c, &rawkey) >> 4 : 0; }
static g32 made(const void *c, uint32_t raw)
{
	if (!c) return 0;
	if (raw) objc_setAssociatedObject((id)c, &rawkey, (id)(uintptr_t)(raw << 4), OBJC_ASSOCIATION_ASSIGN);
	return hobj_wrap((void *)c);
}
static const void *in(g32 v, uint32_t raw) { return raw ? (const void *)(uintptr_t)v : hobj_unwrap(v); }
static g32 out(const void *v, uint32_t raw) { return raw ? (g32)(uintptr_t)v : hobj_wrap((void *)v); }

// The guest's callbacks: version 0, retain 4, release 8, describe 12, equal 16,
// hash 20. CoreFoundation gives equal and hash no context, so each set of
// callbacks seen gets one of a fixed number of trampolines.
#define SLOTS 24
static struct { g32 f[6]; } slot[SLOTS];
static int nslot;
static const void *cb_retain(int i, const void *v) { return slot[i].f[1] ? (void *)(uintptr_t)gcall(slot[i].f[1], 2, 0, (g32)(uintptr_t)v) : v; }
static void cb_release(int i, const void *v) { if (slot[i].f[2]) gcall(slot[i].f[2], 2, 0, (g32)(uintptr_t)v); }
static Boolean cb_equal(int i, const void *a, const void *b) { return slot[i].f[4] ? (gcall(slot[i].f[4], 2, (g32)(uintptr_t)a, (g32)(uintptr_t)b) & 0xff) != 0 : a == b; }
static CFHashCode cb_hash(int i, const void *v) { return slot[i].f[5] ? gcall(slot[i].f[5], 1, (g32)(uintptr_t)v) : (CFHashCode)v; }
#define EACH(X) X(0) X(1) X(2) X(3) X(4) X(5) X(6) X(7) X(8) X(9) X(10) X(11) X(12) X(13) X(14) X(15) X(16) X(17) X(18) X(19) X(20) X(21) X(22) X(23)
#define DEF(n) static const void *rt##n(CFAllocatorRef a, const void *v) { (void)a; return cb_retain(n, v); } \
	static void rl##n(CFAllocatorRef a, const void *v) { (void)a; cb_release(n, v); } \
	static Boolean eq##n(const void *a, const void *b) { return cb_equal(n, a, b); } \
	static CFHashCode hs##n(const void *v) { return cb_hash(n, v); }
EACH(DEF)
#define ROW(n) { 0, rt##n, rl##n, NULL, eq##n, hs##n },
static const CFSetCallBacks host_cb[SLOTS] = { EACH(ROW) };	// arrays and dictionaries use the same layout, or its front

static const void *callbacks(g32 cb, uint32_t *raw)
{
	static g32 std[6];
	static const void *hostcb[6];
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		const char *n[6] = { "_kCFTypeArrayCallBacks", "_kCFTypeDictionaryKeyCallBacks", "_kCFTypeDictionaryValueCallBacks",
			"_kCFCopyStringDictionaryKeyCallBacks", "_kCFTypeSetCallBacks", "_kCFCopyStringSetCallBacks" };
		for (int i = 0; i < 6; i++) std[i] = host_lookup(n[i]);
		hostcb[0] = &kCFTypeArrayCallBacks; hostcb[1] = &kCFTypeDictionaryKeyCallBacks; hostcb[2] = &kCFTypeDictionaryValueCallBacks;
		hostcb[3] = &kCFCopyStringDictionaryKeyCallBacks; hostcb[4] = &kCFTypeSetCallBacks; hostcb[5] = &kCFCopyStringSetCallBacks;
	});
	*raw = 0;
	for (int i = 0; i < 6; i++) if (cb && cb == std[i]) return hostcb[i];
	*raw = 1;
	if (!cb) return NULL;
	static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
	pthread_mutex_lock(&lk);
	int i = 0;
	// the hash is there only for keys and sets; reading past an array's callbacks is harmless
	while (i < nslot && memcmp(slot[i].f, G2H(cb), 24)) i++;
	if (i == nslot) {
		if (nslot == SLOTS) die("too many kinds of CF collection callbacks");
		memcpy(slot[nslot++].f, G2H(cb), 24);
	}
	pthread_mutex_unlock(&lk);
	return &host_cb[i];
}
static const void **list(g32 v, int32_t n, uint32_t raw)
{
	const void **h = malloc(sizeof *h * (size_t)MAX(n, 1));
	for (int32_t i = 0; i < n; i++) h[i] = in(P32(v + 4 * (g32)i), raw);
	return h;
}

// ---- arrays ---------------------------------------------------------------------------------------
#define ARR CFMutableArrayRef a = hobj_unwrap(A(0)); uint32_t raw = rawof(a)
#define NOT_NULL if (!a) { RET(0); return; }
static void t_ArrayCreate(uint32_t *args, struct hres *r)
{
	uint32_t raw;
	const void *cb = callbacks(A(3), &raw), **v = list(A(1), (int32_t)A(2), raw);
	RET(made(CFArrayCreate(NULL, v, (int32_t)A(2), cb), raw));
	free(v);
}
static void t_ArrayCreateMutable(uint32_t *args, struct hres *r)
{
	uint32_t raw;
	const void *cb = callbacks(A(2), &raw);
	RET(made(CFArrayCreateMutable(NULL, (int32_t)A(1), cb), raw));
}
static void t_ArrayCreateCopy(uint32_t *args, struct hres *r) { CFArrayRef a = hobj_unwrap(A(1)); RET(a ? made(CFArrayCreateCopy(NULL, a), 0) : 0); }
static void t_ArrayCreateMutableCopy(uint32_t *args, struct hres *r) { CFArrayRef a = hobj_unwrap(A(2)); RET(a ? made(CFArrayCreateMutableCopy(NULL, (int32_t)A(1), a), rawof(a)) : 0); }
static void t_ArrayGet(uint32_t *args, struct hres *r)
{
	ARR; NOT_NULL
	int32_t i = (int32_t)A(1);
	RET(i >= 0 && i < CFArrayGetCount(a) ? out(CFArrayGetValueAtIndex(a, i), raw) : 0);
}
static void t_ArrayGetValues(uint32_t *args, struct hres *r)
{
	ARR; NOT_NULL
	for (int32_t i = 0; i < (int32_t)A(2); i++) P32(A(3) + 4 * (g32)i) = out(CFArrayGetValueAtIndex(a, (int32_t)A(1) + i), raw);
}
static void t_ArrayAppend(uint32_t *args, struct hres *r) { ARR; NOT_NULL CFArrayAppendValue(a, in(A(1), raw)); }
static void t_ArraySet(uint32_t *args, struct hres *r) { ARR; NOT_NULL CFArraySetValueAtIndex(a, (int32_t)A(1), in(A(2), raw)); }
static void t_ArrayInsert(uint32_t *args, struct hres *r) { ARR; NOT_NULL CFArrayInsertValueAtIndex(a, (int32_t)A(1), in(A(2), raw)); }
static void t_ArrayReplace(uint32_t *args, struct hres *r)
{
	ARR; NOT_NULL
	const void **v = list(A(3), (int32_t)A(4), raw);
	CFArrayReplaceValues(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), v, (int32_t)A(4));
	free(v);
}
static void t_ArrayContains(uint32_t *args, struct hres *r) { ARR; NOT_NULL RET(CFArrayContainsValue(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), in(A(3), raw))); }
static void t_ArrayFirst(uint32_t *args, struct hres *r) { ARR; NOT_NULL RET((int32_t)CFArrayGetFirstIndexOfValue(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), in(A(3), raw))); }
struct fnctx { g32 fn, ctx; uint32_t raw; };
static void apply1(const void *v, void *c) { struct fnctx *f = c; gcall(f->fn, 2, out(v, f->raw & RAWV), f->ctx); }
static void apply2(const void *k, const void *v, void *c) { struct fnctx *f = c; gcall(f->fn, 3, out(k, f->raw & RAWK), out(v, f->raw & RAWV), f->ctx); }
static CFComparisonResult compare(const void *x, const void *y, void *c) { struct fnctx *f = c; return (int32_t)gcall(f->fn, 3, out(x, f->raw), out(y, f->raw), f->ctx); }
static void t_ArrayApply(uint32_t *args, struct hres *r) { ARR; NOT_NULL struct fnctx c = { A(3), A(4), raw }; CFArrayApplyFunction(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), apply1, &c); }
static void t_ArraySort(uint32_t *args, struct hres *r) { ARR; NOT_NULL struct fnctx c = { A(3), A(4), raw }; CFArraySortValues(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), compare, &c); }
static void t_ArrayBSearch(uint32_t *args, struct hres *r) { ARR; NOT_NULL struct fnctx c = { A(4), A(5), raw }; RET((int32_t)CFArrayBSearchValues(a, CFRangeMake((int32_t)A(1), (int32_t)A(2)), in(A(3), raw), compare, &c)); }

// ---- dictionaries ---------------------------------------------------------------------------------
static void t_DictCreate(uint32_t *args, struct hres *r)
{
	// (allocator, keys, values, count, key callbacks, value callbacks)
	uint32_t rk, rv;
	const void *ck = callbacks(A(4), &rk), *cv = callbacks(A(5), &rv), **k = list(A(1), (int32_t)A(3), rk), **v = list(A(2), (int32_t)A(3), rv);
	RET(made(CFDictionaryCreate(NULL, k, v, (int32_t)A(3), ck, cv), (rk ? RAWK : 0) | (rv ? RAWV : 0)));
	free(k);
	free(v);
}
static void t_DictCreateMutable(uint32_t *args, struct hres *r)
{
	uint32_t rk, rv;
	const void *ck = callbacks(A(2), &rk), *cv = callbacks(A(3), &rv);
	RET(made(CFDictionaryCreateMutable(NULL, (int32_t)A(1), ck, cv), (rk ? RAWK : 0) | (rv ? RAWV : 0)));
}
#define DICT CFMutableDictionaryRef a = hobj_unwrap(A(0)); uint32_t raw = rawof(a); NOT_NULL const void *k = in(A(1), raw & RAWK)
static void t_DictCreateCopy(uint32_t *args, struct hres *r) { CFDictionaryRef a = hobj_unwrap(A(1)); uint32_t raw = rawof(a); RET(a ? made(raw ? CFDictionaryCreateMutableCopy(NULL, 0, a) : CFDictionaryCreateCopy(NULL, a), raw) : 0); }
static void t_DictCreateMutableCopy(uint32_t *args, struct hres *r) { CFDictionaryRef a = hobj_unwrap(A(2)); RET(a ? made(CFDictionaryCreateMutableCopy(NULL, (int32_t)A(1), a), rawof(a)) : 0); }
static void t_DictGet(uint32_t *args, struct hres *r) { DICT; RET(out(CFDictionaryGetValue(a, k), raw & RAWV)); }
static void t_DictGetIf(uint32_t *args, struct hres *r)
{
	DICT;
	const void *v = NULL;
	Boolean ok = CFDictionaryGetValueIfPresent(a, k, &v);
	if (A(2) && ok) P32(A(2)) = out(v, raw & RAWV);
	RET(ok);
}
static void t_DictSet(uint32_t *args, struct hres *r) { DICT; CFDictionarySetValue(a, k, in(A(2), raw & RAWV)); }
static void t_DictAdd(uint32_t *args, struct hres *r) { DICT; CFDictionaryAddValue(a, k, in(A(2), raw & RAWV)); }
static void t_DictReplace(uint32_t *args, struct hres *r) { DICT; CFDictionaryReplaceValue(a, k, in(A(2), raw & RAWV)); }
static void t_DictRemove(uint32_t *args, struct hres *r) { DICT; CFDictionaryRemoveValue(a, k); }
static void t_DictHasKey(uint32_t *args, struct hres *r) { DICT; RET(CFDictionaryContainsKey(a, k)); }
static void t_DictHasValue(uint32_t *args, struct hres *r) { CFDictionaryRef a = hobj_unwrap(A(0)); NOT_NULL RET(CFDictionaryContainsValue(a, in(A(1), rawof(a) & RAWV))); }
static void t_DictKeysValues(uint32_t *args, struct hres *r)
{
	CFDictionaryRef a = hobj_unwrap(A(0));
	NOT_NULL
	uint32_t raw = rawof(a);
	CFIndex n = CFDictionaryGetCount(a);
	const void **k = malloc(sizeof *k * (size_t)MAX(n, 1) * 2), **v = k + n;
	CFDictionaryGetKeysAndValues(a, k, v);
	for (CFIndex i = 0; i < n; i++) {
		if (A(1)) P32(A(1) + 4 * (g32)i) = out(k[i], raw & RAWK);
		if (A(2)) P32(A(2) + 4 * (g32)i) = out(v[i], raw & RAWV);
	}
	free(k);
}
static void t_DictApply(uint32_t *args, struct hres *r) { CFDictionaryRef a = hobj_unwrap(A(0)); NOT_NULL struct fnctx c = { A(1), A(2), rawof(a) }; CFDictionaryApplyFunction(a, apply2, &c); }

// ---- sets -----------------------------------------------------------------------------------------
#define SET CFMutableSetRef a = hobj_unwrap(A(0)); uint32_t raw = rawof(a); NOT_NULL const void *v = in(A(1), raw)
static void t_SetCreate(uint32_t *args, struct hres *r)
{
	uint32_t raw;
	const void *cb = callbacks(A(3), &raw), **v = list(A(1), (int32_t)A(2), raw);
	RET(made(CFSetCreate(NULL, v, (int32_t)A(2), cb), raw));
	free(v);
}
static void t_SetCreateMutable(uint32_t *args, struct hres *r) { uint32_t raw; const void *cb = callbacks(A(2), &raw); RET(made(CFSetCreateMutable(NULL, (int32_t)A(1), cb), raw)); }
static void t_SetCreateMutableCopy(uint32_t *args, struct hres *r) { CFSetRef a = hobj_unwrap(A(2)); RET(a ? made(CFSetCreateMutableCopy(NULL, (int32_t)A(1), a), rawof(a)) : 0); }
static void t_SetAdd(uint32_t *args, struct hres *r) { SET; CFSetAddValue(a, v); }
static void t_SetSet(uint32_t *args, struct hres *r) { SET; CFSetSetValue(a, v); }
static void t_SetRemove(uint32_t *args, struct hres *r) { SET; CFSetRemoveValue(a, v); }
static void t_SetHas(uint32_t *args, struct hres *r) { SET; RET(CFSetContainsValue(a, v)); }
static void t_SetGet(uint32_t *args, struct hres *r) { SET; RET(out(CFSetGetValue(a, v), raw)); }
static void t_SetGetValues(uint32_t *args, struct hres *r)
{
	CFSetRef a = hobj_unwrap(A(0));
	NOT_NULL
	uint32_t raw = rawof(a);
	CFIndex n = CFSetGetCount(a);
	const void **v = malloc(sizeof *v * (size_t)MAX(n, 1));
	CFSetGetValues(a, v);
	for (CFIndex i = 0; i < n; i++) P32(A(1) + 4 * (g32)i) = out(v[i], raw);
	free(v);
}
static void t_SetApply(uint32_t *args, struct hres *r) { CFSetRef a = hobj_unwrap(A(0)); NOT_NULL struct fnctx c = { A(1), A(2), rawof(a) }; CFSetApplyFunction(a, apply1, &c); }

static struct hfn coll[] = {
	R("_CFArrayCreate", t_ArrayCreate), R("_CFArrayCreateMutable", t_ArrayCreateMutable), R("_CFArrayCreateCopy", t_ArrayCreateCopy),
	R("_CFArrayCreateMutableCopy", t_ArrayCreateMutableCopy), R("_CFArrayGetValueAtIndex", t_ArrayGet), R("_CFArrayGetValues", t_ArrayGetValues),
	R("_CFArrayAppendValue", t_ArrayAppend), R("_CFArraySetValueAtIndex", t_ArraySet), R("_CFArrayInsertValueAtIndex", t_ArrayInsert),
	R("_CFArrayReplaceValues", t_ArrayReplace), R("_CFArrayContainsValue", t_ArrayContains), R("_CFArrayGetFirstIndexOfValue", t_ArrayFirst),
	R("_CFArrayApplyFunction", t_ArrayApply), R("_CFArraySortValues", t_ArraySort), R("_CFArrayBSearchValues", t_ArrayBSearch),
	R("_CFDictionaryCreate", t_DictCreate), R("_CFDictionaryCreateMutable", t_DictCreateMutable), R("_CFDictionaryCreateCopy", t_DictCreateCopy),
	R("_CFDictionaryCreateMutableCopy", t_DictCreateMutableCopy), R("_CFDictionaryGetValue", t_DictGet), R("_CFDictionaryGetValueIfPresent", t_DictGetIf),
	R("_CFDictionarySetValue", t_DictSet), R("_CFDictionaryAddValue", t_DictAdd), R("_CFDictionaryReplaceValue", t_DictReplace),
	R("_CFDictionaryRemoveValue", t_DictRemove), R("_CFDictionaryContainsKey", t_DictHasKey), R("_CFDictionaryContainsValue", t_DictHasValue),
	R("_CFDictionaryGetKeysAndValues", t_DictKeysValues), R("_CFDictionaryApplyFunction", t_DictApply),
	R("_CFSetCreate", t_SetCreate), R("_CFSetCreateMutable", t_SetCreateMutable), R("_CFSetCreateMutableCopy", t_SetCreateMutableCopy),
	R("_CFSetAddValue", t_SetAdd), R("_CFSetSetValue", t_SetSet), R("_CFSetRemoveValue", t_SetRemove), R("_CFSetContainsValue", t_SetHas),
	R("_CFSetGetValue", t_SetGet), R("_CFSetGetValues", t_SetGetValues), R("_CFSetApplyFunction", t_SetApply),
};
void thunks_tbcoll_init(void) { if (macho_quicktime_root()) OVERRIDE(coll); }
