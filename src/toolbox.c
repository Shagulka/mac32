// The old Mac Toolbox that Apple's own 32-bit QuickTime 7 stands on: Memory
// Manager, Resource Manager, Component Manager and fixed-point math. 64-bit
// macOS has only parts of it, and handles it gives out live above 4 GB, so
// QuickTime gets these. They come in only with MAC32_QUICKTIME (see macho.c);
// without it every program keeps the small stand-ins in quickdraw.m,
// quicktime.m and audio.c.
#include "toolbox.h"
extern int trace_calls;
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <string.h>
#include <dirent.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

enum { noErr = 0, paramErr = -50, memFullErr = -108, nilHandleErr = -109, memWZErr = -111,
       resNotFound = -192, resFNotFound = -193, badComponentInstance = (int)0x80008001,
       badComponentSelector = (int)0x80008002, invalidComponentID = -3000, fnfErr = -43 };

static uint16_t be16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

// ---- Memory Manager ------------------------------------------------------------------------
// master block, 16 bytes: data pointer, size, state bits (locked, purgeable,
// resource), magic. The data block has the handle's address in front of it,
// for RecoverHandle.
enum { H_PTR = 0, H_SIZE = 4, H_STATE = 8, H_MAGIC = 12, D_HDR = 16, HMAGIC = 'HNDL', DMAGIC = 'HDAT' };
static __thread int memerr;
void tb_memerr(int e) { memerr = e; }

static int is_handle(g32 h) { return h >= LOW_START && h < LOW_END && !(h & 3) && P32(h + H_MAGIC) == HMAGIC; }
static g32 data_new(g32 h, uint32_t n)
{
	g32 b = gcalloc(1, n + D_HDR);
	if (!b) return 0;
	P32(b) = h;
	P32(b + 4) = DMAGIC;
	return b + D_HDR;
}
g32 tb_newhandle(uint32_t n)
{
	if ((int32_t)n < 0) { memerr = memFullErr; return 0; }
	g32 h = gcalloc(1, 16);
	P32(h + H_PTR) = data_new(h, n);
	P32(h + H_SIZE) = n;
	P32(h + H_MAGIC) = HMAGIC;
	memerr = noErr;
	return h;
}
g32 tb_handle_from(const void *data, uint32_t n)
{
	g32 h = tb_newhandle(n);
	if (h && n) memcpy(G2H(P32(h)), data, n);
	return h;
}
void tb_disposehandle(g32 h)
{
	memerr = noErr;
	if (!h) return;
	if (!is_handle(h)) { memerr = memWZErr; LOG("DisposeHandle(%#x): not a handle\n", h); return; }
	if (P32(h)) gfree(P32(h) - D_HDR);
	P32(h + H_MAGIC) = 0;
	P32(h) = 0;
	gfree(h);
}
uint32_t tb_handlesize(g32 h)
{
	memerr = !h ? nilHandleErr : is_handle(h) ? noErr : memWZErr;
	return memerr ? 0 : P32(h + H_SIZE);
}
int tb_sethandlesize(g32 h, uint32_t n)
{
	if (!is_handle(h)) return memerr = h ? memWZErr : nilHandleErr;
	uint32_t old = P32(h + H_SIZE);
	if ((int32_t)n < 0) return memerr = memFullErr;
	g32 d = P32(h);
	if (!d) d = data_new(h, n);
	else if (n > gmalloc_size(d - D_HDR) - D_HDR) {
		// with room to spare: QuickTime grows its sample tables an entry at a time
		g32 nb = gmalloc(n + n / 2 + D_HDR);
		if (!nb) nb = gmalloc(n + D_HDR);
		if (!nb) return memerr = memFullErr;
		P32(nb) = h;
		P32(nb + 4) = DMAGIC;
		g32 nd = nb + D_HDR;
		memcpy(G2H(nd), G2H(d), old);
		memset((char *)G2H(nd) + old, 0, n - old);
		gfree(d - D_HDR);
		d = nd;
	} else if (n > old) memset((char *)G2H(d) + old, 0, n - old);
	P32(h) = d;
	P32(h + H_SIZE) = n;
	return memerr = noErr;
}
#define ERRP(i) do { if (A(i)) P16(A(i)) = (uint16_t)memerr; } while (0)

static void t_NewHandle(uint32_t *args, struct hres *r) { RET(tb_newhandle(A(0))); }
static void t_CSNewHandle(uint32_t *args, struct hres *r) { RET(tb_newhandle(A(0))); ERRP(1); }
static void t_NewEmptyHandle(uint32_t *args, struct hres *r)
{
	(void)args;
	g32 h = tb_newhandle(0);
	gfree(P32(h) - D_HDR);
	P32(h) = 0;
	RET(h);
}
static void t_CSNewEmptyHandle(uint32_t *args, struct hres *r) { t_NewEmptyHandle(args, r); ERRP(0); }
static void t_DisposeHandle(uint32_t *args, struct hres *r) { tb_disposehandle(A(0)); RET(memerr); }
static void t_GetHandleSize(uint32_t *args, struct hres *r) { RET(tb_handlesize(A(0))); }
static void t_CSGetHandleSize(uint32_t *args, struct hres *r) { RET(tb_handlesize(A(0))); ERRP(1); }
static void t_SetHandleSize(uint32_t *args, struct hres *r) { RET(tb_sethandlesize(A(0), A(1))); }
static void t_EmptyHandle(uint32_t *args, struct hres *r)
{
	g32 h = A(0);
	if (is_handle(h) && P32(h)) { gfree(P32(h) - D_HDR); P32(h) = 0; P32(h + H_SIZE) = 0; }
	RET(memerr = noErr);
}
static void t_ReallocateHandle(uint32_t *args, struct hres *r)
{
	g32 h = A(0);
	if (!is_handle(h)) { RET(memerr = nilHandleErr); return; }
	if (P32(h)) gfree(P32(h) - D_HDR);
	P32(h) = data_new(h, A(1));
	P32(h + H_SIZE) = A(1);
	RET(memerr = noErr);
}
g32 tb_recover(g32 p)
{
	return p > LOW_START + D_HDR && !(p & 3) && P32(p - D_HDR + 4) == DMAGIC && is_handle(P32(p - D_HDR)) && P32(P32(p - D_HDR)) == p ? P32(p - D_HDR) : 0;
}
static void t_RecoverHandle(uint32_t *args, struct hres *r)
{
	g32 h = tb_recover(A(0));
	memerr = h ? noErr : memWZErr;
	RET(h);
}
static void t_CSRecoverHandle(uint32_t *args, struct hres *r) { t_RecoverHandle(args, r); ERRP(1); }
static void state_bit(g32 h, uint8_t set, uint8_t clear)
{
	memerr = is_handle(h) ? noErr : h ? memWZErr : nilHandleErr;
	if (!memerr) P32(h + H_STATE) = (P32(h + H_STATE) | set) & ~(uint32_t)clear;
}
static void t_HLock(uint32_t *args, struct hres *r) { state_bit(A(0), 0x80, 0); RET(memerr); }
static void t_HUnlock(uint32_t *args, struct hres *r) { state_bit(A(0), 0, 0x80); RET(memerr); }
static void t_HNoPurge(uint32_t *args, struct hres *r) { state_bit(A(0), 0, 0); RET(memerr); }	// nothing purges
static void t_HGetState(uint32_t *args, struct hres *r) { state_bit(A(0), 0, 0); RET(memerr ? (uint32_t)memerr : P32(A(0) + H_STATE) & 0xff); }
static void t_CSHGetState(uint32_t *args, struct hres *r) { t_HGetState(args, r); ERRP(1); }
static void t_HSetState(uint32_t *args, struct hres *r)
{
	state_bit(A(0), 0, 0);
	if (!memerr) P32(A(0) + H_STATE) = A(1) & 0xff;
	RET(memerr);
}
static void t_HandToHand(uint32_t *args, struct hres *r)
{
	g32 h = P32(A(0));
	if (!is_handle(h)) { RET(memerr = h ? memWZErr : nilHandleErr); return; }
	P32(A(0)) = tb_handle_from(G2H(P32(h)), P32(h + H_SIZE));
	RET(memerr);
}
static void t_NewHandleFromExternalPtr(uint32_t *args, struct hres *r) { RET(tb_handle_from(G2H(A(0)), A(1))); }
static void t_PtrToHand(uint32_t *args, struct hres *r) { P32(A(1)) = tb_handle_from(G2H(A(0)), A(2)); RET(memerr); }
static void put_in_handle(g32 h, g32 src, uint32_t n)
{
	if (tb_sethandlesize(h, n)) return;
	memmove(G2H(P32(h)), G2H(src), n);
}
static void t_PtrToXHand(uint32_t *args, struct hres *r) { put_in_handle(A(1), A(0), A(2)); RET(memerr); }
static void add_to_handle(g32 h, g32 src, uint32_t n)
{
	uint32_t old = tb_handlesize(h);
	if (memerr) return;
	void *copy = malloc(n + 1);		// src may be in h itself
	memcpy(copy, G2H(src), n);
	if (!tb_sethandlesize(h, old + n)) memcpy((char *)G2H(P32(h)) + old, copy, n);
	free(copy);
}
static void t_PtrAndHand(uint32_t *args, struct hres *r) {
 add_to_handle(A(1), A(0), A(2)); RET(memerr); }
static void t_HandAndHand(uint32_t *args, struct hres *r)
{
	uint32_t n = tb_handlesize(A(0));
	if (!memerr) add_to_handle(A(1), P32(A(0)), n);
	RET(memerr);
}
// (h, offset, find, findLen, with, withLen)
static void t_Munger(uint32_t *args, struct hres *r)
{
	g32 h = A(0);
	uint32_t n = tb_handlesize(h), off = A(1), l1 = A(3), l2 = A(5), at = off;
	if (memerr || off > n) { RET(-1); return; }
	uint8_t *d = G2H(P32(h));
	if (A(2)) {
		for (;; at++) {
			if ((uint64_t)at + l1 > n) { RET(-1); return; }
			if (!memcmp(d + at, G2H(A(2)), l1)) break;
		}
	} else if ((int32_t)l1 < 0 || l1 > n - off) l1 = n - off;
	if (!A(4)) { RET(at); return; }
	uint32_t tail = n - at - l1;
	if (l2 > l1) { if (tb_sethandlesize(h, n + l2 - l1)) { RET(-1); return; } d = G2H(P32(h)); }
	memmove(d + at + l2, d + at + l1, tail);
	if (l2) memcpy(d + at, G2H(A(4)), l2);
	if (l2 < l1) tb_sethandlesize(h, n + l2 - l1);
	RET(at + l2);
}
static void t_CSMunger(uint32_t *args, struct hres *r) { t_Munger(args, r); ERRP(6); }
static void t_MemError(uint32_t *args, struct hres *r) { (void)args; RET(memerr); }
static void t_LMSetMemErr(uint32_t *args, struct hres *r) { (void)r; memerr = (int16_t)A(0); }
static void t_NewPtr(uint32_t *args, struct hres *r)
{
	g32 p = (int32_t)A(0) < 0 ? 0 : gcalloc(1, A(0) ? A(0) : 1);
	memerr = p ? noErr : memFullErr;
	RET(p);
}
static void t_CSNewPtr(uint32_t *args, struct hres *r) { t_NewPtr(args, r); ERRP(1); }
static void t_DisposePtr(uint32_t *args, struct hres *r) { if (A(0)) gfree(A(0)); RET(memerr = noErr); }
static void t_GetPtrSize(uint32_t *args, struct hres *r) { memerr = noErr; RET(A(0) ? gmalloc_size(A(0)) : 0); }
static void t_CSGetPtrSize(uint32_t *args, struct hres *r) { t_GetPtrSize(args, r); ERRP(1); }
static void t_SetPtrSize(uint32_t *args, struct hres *r)
{
	memerr = A(0) && A(1) <= gmalloc_size(A(0)) ? noErr : memFullErr;
	RET(memerr);
}
static void t_BlockMove(uint32_t *args, struct hres *r) { (void)r; if ((int32_t)A(2) > 0) memmove(G2H(A(1)), G2H(A(0)), A(2)); }
static void t_FreeMem(uint32_t *args, struct hres *r) { (void)args; RET(512u << 20); }
static void t_nop(uint32_t *args, struct hres *r) { (void)args; RET(0); }

// ---- Resource Manager ----------------------------------------------------------------------
struct res { uint32_t type; int16_t id; uint8_t attrs; char name[256]; const uint8_t *d; uint32_t n; g32 h; };
struct rfile { struct rfile *local; int ref; uint8_t *data; size_t len; struct res *res; int nres, cap; char path[PATH_MAX]; struct rfile *next; int hidden; };
static struct rfile *rfiles;		// newest first: the search order
static struct rfile *curfile;
static int reserr, resload = 1, next_ref = 200;
static pthread_mutex_t rlk = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

static int parse_map(struct rfile *f)
{
	const uint8_t *b = f->data;
	if (f->len < 16) return -1;
	uint32_t doff = be32(b), moff = be32(b + 4), mlen = be32(b + 12);
	if (doff > f->len || moff > f->len || mlen < 30 || (uint64_t)moff + mlen > f->len) return -1;
	const uint8_t *map = b + moff, *end = map + mlen, *tl = map + be16(map + 24), *nl = map + be16(map + 26);
	if (tl + 2 > end) return -1;
	int nt = (uint16_t)(be16(tl) + 1);
	for (int i = 0; i < nt; i++) {
		const uint8_t *t = tl + 2 + 8 * i;
		if (t + 8 > end) return -1;
		int cnt = be16(t + 4) + 1;
		const uint8_t *ref = tl + be16(t + 6);
		for (int k = 0; k < cnt; k++, ref += 12) {
			if (ref + 12 > end) return -1;
			uint32_t at = doff + (be32(ref + 4) & 0xffffff);
			if ((uint64_t)at + 4 > f->len || (uint64_t)at + 4 + be32(b + at) > f->len) continue;
			if (f->nres == f->cap) f->res = realloc(f->res, (size_t)(f->cap = f->cap ? f->cap * 2 : 64) * sizeof *f->res);
			struct res *x = &f->res[f->nres++];
			memset(x, 0, sizeof *x);
			x->type = be32(t);
			x->id = (int16_t)be16(ref);
			x->attrs = ref[4];
			x->d = b + at + 4;
			x->n = be32(b + at);
			const uint8_t *nm = nl + be16(ref + 2);
			if (be16(ref + 2) != 0xffff && nm < end && nm + 1 + nm[0] <= end) { memcpy(x->name, nm + 1, nm[0]); }
		}
	}
	return 0;
}
// Read a resource file into memory; it is not in the search chain yet.
static struct rfile *rfile_load(const char *path)
{
	uint8_t *d = NULL;
	size_t n = 0;
	struct rfile *f = calloc(1, sizeof *f);
	for (int fork = 0; fork < 2; fork++) {		// resource fork first, then the data fork
		if (tb_read_whole(path, !fork, &d, &n)) continue;
		f->data = d;
		f->len = n;
		if (!parse_map(f)) {
			strlcpy(f->path, path, sizeof f->path);
			f->ref = next_ref++;
			return f;
		}
		free(d);
		f->nres = 0;
	}
	free(f->res);
	free(f);
	return NULL;
}
static struct res *rfile_find(struct rfile *f, uint32_t type, int id)
{
	for (; f; f = f->local)
		for (int i = 0; i < f->nres; i++) if (f->res[i].type == type && f->res[i].id == id) return &f->res[i];
	return NULL;
}
static struct rfile *rfile_ref(int ref)
{
	for (struct rfile *f = rfiles; f; f = f->next) if (f->ref == ref) return f;
	return NULL;
}
// a component keeps its names, strings and dialogs in a file for each language
static void localise(struct rfile *f)
{
	char p[PATH_MAX];
	char *end = strstr(strcpy(p, f->path), ".component/Contents/Resources/");
	if (!end || strstr(end, ".lproj/")) return;
	end += strlen(".component/Contents/Resources/");
	snprintf(end, sizeof p - (size_t)(end - p), "English.lproj/Localized.rsrc");
	if (!access(p, R_OK)) f->local = rfile_load(p);
}
int tb_res_open(const char *path)
{
	struct rfile *f = rfile_load(path);
	if (!f) { reserr = access(path, R_OK) ? fnfErr : -39; return -1; }
	localise(f);
	pthread_mutex_lock(&rlk);
	f->next = rfiles;
	rfiles = curfile = f;
	pthread_mutex_unlock(&rlk);
	reserr = noErr;
	LOG("resource file %d: %s, %d resources\n", f->ref, path, f->nres);
	return f->ref;
}
// Resources are big-endian. The system turned its own types round when it
// loaded them; the ones QuickTime reads through GetResource are here.
static const char *cc(uint32_t t);
static void flip(uint32_t type, uint8_t *d, uint32_t n)
{
	// Resources are big-endian; Intel Mac OS swapped the types it knew on the
	// way in. A letter a field: b, w, l; a digit is that many bytes ten at a time.
	static const struct { uint32_t type; const char *f; } known[] = {
		{ 'STR#', "w" },
		{ 'cdci', "3bbwwllllbbwwbbwwwwl" },	// CodecInfo: Str31 name, versions, flags, speeds
	};
	for (size_t k = 0; k < sizeof known / sizeof known[0]; k++) {
		if (known[k].type != type) continue;
		uint32_t o = 0;
		for (const char *f = known[k].f; *f; f++) {
			uint32_t w = *f == 'w' ? 2 : *f == 'l' ? 4 : *f == 'b' ? 1 : (uint32_t)(*f - '0') * 10;
			if (o + w > n) return;
			if (*f == 'w' || *f == 'l') for (uint32_t i = 0; i < w / 2; i++) { uint8_t t = d[o + i]; d[o + i] = d[o + w - 1 - i]; d[o + w - 1 - i] = t; }
			o += w;
		}
		return;
	}
	if (type != 'STR ' && type != 'TEXT') LOG("resource type %s handed over as it is on disk\n", cc(type));
}
static g32 res_handle(struct res *x)
{
	if (!x) { reserr = resNotFound; return 0; }
	reserr = noErr;
	if (x->h && !is_handle(x->h)) x->h = 0;
	if (!x->h) {
		x->h = tb_handle_from(x->d, x->n);
		flip(x->type, G2H(P32(x->h)), x->n);
		P32(x->h + H_STATE) |= 0x20;
	}
	return x->h;
}
static struct rfile *first(int one) { (void)one; return curfile ? curfile : rfiles; }
static g32 res_get(uint32_t type, int id, int one)
{
	pthread_mutex_lock(&rlk);
	struct res *x = NULL;
	for (struct rfile *f = first(one); f && !x; f = one ? NULL : f->next) x = rfile_find(f, type, id);
	g32 h = res_handle(x);
	pthread_mutex_unlock(&rlk);
	if (!h) LOG("%.4s %d: no such resource\n", (char[5]){ (char)(type >> 24), (char)(type >> 16), (char)(type >> 8), (char)type, 0 }, id);
	return h;
}
static struct res *res_of(g32 h, struct rfile **fp)
{
	for (struct rfile *f = rfiles; f; f = f->next)
		for (int i = 0; i < f->nres; i++) if (f->res[i].h == h && h) { if (fp) *fp = f; return &f->res[i]; }
	return NULL;
}
g32 tb_get_resource(uint32_t type, int id) { return res_get(type, id, 0); }
static void t_GetResource(uint32_t *args, struct hres *r) { RET(res_get(A(0), (int16_t)A(1), 0)); }
static void t_Get1Resource(uint32_t *args, struct hres *r) { RET(res_get(A(0), (int16_t)A(1), 1)); }
static g32 res_index(uint32_t type, int idx, int one)
{
	struct res *x = NULL;
	for (struct rfile *f = first(one); f && !x; f = one ? NULL : f->next)
		for (int i = 0; i < f->nres; i++) if (f->res[i].type == type && !--idx) { x = &f->res[i]; break; }
	return res_handle(x);
}
static int res_count(uint32_t type, int one)
{
	int n = 0;
	for (struct rfile *f = first(one); f; f = one ? NULL : f->next)
		for (int i = 0; i < f->nres; i++) n += f->res[i].type == type;
	return n;
}
static void t_GetIndResource(uint32_t *args, struct hres *r) { RET(res_index(A(0), (int16_t)A(1), 0)); }
static void t_Get1IndResource(uint32_t *args, struct hres *r) { RET(res_index(A(0), (int16_t)A(1), 1)); }
static void t_CountResources(uint32_t *args, struct hres *r) { reserr = 0; RET(res_count(A(0), 0)); }
static void t_Count1Resources(uint32_t *args, struct hres *r) { reserr = 0; RET(res_count(A(0), 1)); }
static void t_LoadResource(uint32_t *args, struct hres *r) { reserr = is_handle(A(0)) ? noErr : resNotFound; RET(0); }
static void t_ReleaseResource(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&rlk);
	struct res *x = res_of(A(0), NULL);
	reserr = x ? noErr : resNotFound;
	if (x) { x->h = 0; tb_disposehandle(A(0)); }
	pthread_mutex_unlock(&rlk);
	RET(0);
}
static void t_DetachResource(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&rlk);
	struct res *x = res_of(A(0), NULL);
	reserr = x ? noErr : resNotFound;
	if (x) { x->h = 0; P32(A(0) + H_STATE) &= ~0x20u; }
	pthread_mutex_unlock(&rlk);
	RET(0);
}
static void t_GetResInfo(uint32_t *args, struct hres *r)
{
	struct res *x = res_of(A(0), NULL);
	reserr = x ? noErr : resNotFound;
	if (x) {
		if (A(1)) P16(A(1)) = (uint16_t)x->id;
		if (A(2)) P32(A(2)) = x->type;
		if (A(3)) { P8(A(3)) = (uint8_t)strlen(x->name); memcpy((char *)G2H(A(3)) + 1, x->name, strlen(x->name)); }
	}
	RET(0);
}
static void t_GetResAttrs(uint32_t *args, struct hres *r) { struct res *x = res_of(A(0), NULL); reserr = x ? 0 : resNotFound; RET(x ? x->attrs : 0); }
static void t_GetResourceSizeOnDisk(uint32_t *args, struct hres *r) { struct res *x = res_of(A(0), NULL); reserr = x ? 0 : resNotFound; RET(x ? x->n : 0); }
static void t_HomeResFile(uint32_t *args, struct hres *r) { struct rfile *f = NULL; res_of(A(0), &f); reserr = f ? 0 : resNotFound; RET(f ? f->ref : -1); }
static void t_CurResFile(uint32_t *args, struct hres *r) { (void)args; RET(curfile ? curfile->ref : 0); }
static void t_UseResFile(uint32_t *args, struct hres *r)
{
	struct rfile *f = rfile_ref((int16_t)A(0));
	if (f) curfile = f;
	reserr = f || !A(0) ? noErr : resFNotFound;
	RET(0);
}
static void t_CloseResFile(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&rlk);
	struct rfile *f = rfile_ref((int16_t)A(0));
	reserr = f ? noErr : resFNotFound;
	if (f) {
		for (struct rfile **q = &rfiles; *q; q = &(*q)->next) if (*q == f) { *q = f->next; break; }
		if (curfile == f) curfile = rfiles;
		for (int i = 0; i < f->nres; i++) if (is_handle(f->res[i].h)) tb_disposehandle(f->res[i].h);
		free(f->data);
		free(f->res);
		free(f);
	}
	pthread_mutex_unlock(&rlk);
	RET(0);
}
static void t_ResError(uint32_t *args, struct hres *r) { (void)args; RET(reserr); }
static void t_SetResLoad(uint32_t *args, struct hres *r) { resload = A(0) & 0xff; RET(0); }
static void t_GetString(uint32_t *args, struct hres *r) { RET(res_get('STR ', (int16_t)A(0), 0)); }
static void t_GetIndString(uint32_t *args, struct hres *r)
{
	// (Str255 out, id, index)
	P8(A(0)) = 0;
	g32 h = res_get('STR#', (int16_t)A(1), 0);
	if (h) {
		const uint8_t *d = G2H(P32(h)), *end = d + P32(h + H_SIZE);
		int n = *(uint16_t *)d, i = (int16_t)A(2);
		d += 2;
		if (i >= 1 && i <= n) {
			while (--i && d < end) d += d[0] + 1;
			if (d < end && d + d[0] < end) memcpy(G2H(A(0)), d, d[0] + 1u);
		}
	}
	RET(0);
}
static void t_FSOpenResFile(uint32_t *args, struct hres *r)
{
	extern int tb_fsref_path(g32 ref, char *out);
	char p[PATH_MAX];
	RET(tb_fsref_path(A(0), p) ? (reserr = fnfErr, -1) : tb_res_open(p));
}
static void t_FSpOpenResFile(uint32_t *args, struct hres *r)
{
	char p[PATH_MAX];
	RET(mac32_fsspec_path(G2H(A(0)), p, sizeof p) ? (reserr = fnfErr, -1) : tb_res_open(p));
}
static void t_FSOpenResourceFile(uint32_t *args, struct hres *r)
{
	// (ref, nameLen, name, perm, short *refnum)
	extern int tb_fsref_path(g32 ref, char *out);
	char p[PATH_MAX];
	int n = tb_fsref_path(A(0), p) ? (reserr = fnfErr, -1) : tb_res_open(p);
	if (A(4)) P16(A(4)) = (uint16_t)n;
	RET(n < 0 ? reserr : 0);
}
// Resource files opened by the private calls, outside the chain: a small
// integer names one, and the data stays big-endian.
static struct rfile *rmf[256];
static int nrmf = 1;
static int g32_low_file(const char *path)
{
	for (int i = 1; i < nrmf; i++) if (!strcmp(rmf[i]->path, path)) return i;
	struct rfile *f = nrmf < 256 ? rfile_load(path) : NULL;
	if (!f) return 0;
	g32 copy = gmalloc((uint32_t)f->len);		// the caller gets pointers into it
	memcpy(G2H(copy), f->data, f->len);
	for (int i = 0; i < f->nres; i++) f->res[i].h = copy + (g32)(f->res[i].d - f->data);
	rmf[nrmf] = f;
	return nrmf++;
}
static void t_RMOpenResourceFileRef(uint32_t *args, struct hres *r)
{
	// (FSRef *, nameLen, name, ResourceFile *out)
	extern int tb_fsref_path(g32 ref, char *out);
	char p[PATH_MAX];
	int i = tb_fsref_path(A(0), p) ? 0 : g32_low_file(p);
	P32(A(3)) = (uint32_t)i;
	RET(i ? 0 : fnfErr);
}
static struct rfile *rm(uint32_t i) { return i && i < (uint32_t)nrmf ? rmf[i] : NULL; }
static void t_RMGetResource(uint32_t *args, struct hres *r)
{
	struct res *x = rfile_find(rm(A(0)), A(1), (int16_t)A(2));
	if (A(3)) P32(A(3)) = x ? x->n : 0;
	RET(x ? x->h : 0);
}
static void t_RMGetResourceCount(uint32_t *args, struct hres *r)
{
	struct rfile *f = rm(A(0));
	int n = 0;
	for (int i = 0; f && i < f->nres; i++) n += f->res[i].type == A(1);
	RET(n);
}
static void t_RMGetIndexedResource(uint32_t *args, struct hres *r)
{
	// (file, type, 1-based index, UInt32 *size, short *id, flags)
	struct rfile *f = rm(A(0));
	int n = (int)A(2);
	for (int i = 0; f && i < f->nres; i++)
		if (f->res[i].type == A(1) && !--n) {
			if (A(3)) P32(A(3)) = f->res[i].n;
			if (A(4)) P16(A(4)) = (uint16_t)f->res[i].id;
			RET(f->res[i].h);
			return;
		}
	RET(0);
}

// ---- Component Manager ---------------------------------------------------------------------
struct comp {
	g32 own;			// its default instance, once something has asked for it
	g32 tok;				// guest block: 'cmpt', index
	uint32_t type, sub, manu, flags, mask;
	g32 entry;				// 0 until its image is loaded
	char *image, *sym;			// where the entry comes from
	struct rfile *rf;			// its resources
	int16_t name_id, info_id, map_id;
	uint32_t name_ty, info_ty, map_ty;
	g32 name, info;				// handles, for components a program registered
	uint32_t alias[3];			// of another component (type, subtype, manufacturer)
	int isalias, captured, gone, asked, open;
	uint32_t refcon;
};
struct inst { g32 tok; struct comp *c; g32 storage, target; int err; };
static struct comp *comps[2048];	// search order
static struct comp *comp_by_id[2048];
static struct inst *insts[1 << 16];
static uint32_t ncomp, ncomp_id = 1, ninst = 1, modseed = 1;
static pthread_mutex_t clk = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

static int low_ok(g32 a) { return a >= LOW_START && a < LOW_END && !(a & 3); }
static struct comp *comp_of(g32 t)
{
	if (!low_ok(t) || P32(t) != 'cmpt') return NULL;
	uint32_t i = P32(t + 4);
	return i < ncomp_id && comp_by_id[i] && comp_by_id[i]->tok == t ? comp_by_id[i] : NULL;
}
static struct inst *inst_of(g32 t)
{
	if (!low_ok(t) || P32(t) != 'cins') return NULL;
	uint32_t i = P32(t + 4);
	return i < ninst && insts[i] && insts[i]->tok == t ? insts[i] : NULL;
}
static struct comp *comp_add(void)
{
	if (ncomp == 2048 || ncomp_id == 2048) return NULL;
	struct comp *c = calloc(1, sizeof *c);
	c->tok = gcalloc(1, 32);
	P32(c->tok) = 'cmpt';
	P32(c->tok + 4) = ncomp_id;
	comp_by_id[ncomp_id++] = c;
	comps[ncomp++] = c;
	return c;
}
static const char *cc(uint32_t t)
{
	static __thread char b[8][5];
	static __thread int n;
	char *s = b[n++ & 7];
	for (int i = 0; i < 4; i++) { uint8_t ch = (uint8_t)(t >> (24 - 8 * i)); s[i] = ch < 32 || ch > 126 ? '.' : (char)ch; }
	return s;
}
static void scan_bundle(const char *dir, const char *name)
{
	char rs[PATH_MAX], im[PATH_MAX];
	snprintf(rs, sizeof rs, "%s/%s.component/Contents/Resources/%s.rsrc", dir, name, name);
	snprintf(im, sizeof im, "%s/%s.component/Contents/MacOS/%s", dir, name, name);
	struct rfile *f = rfile_load(rs);
	if (!f) { LOG("components: no resources in %s\n", rs); return; }
	localise(f);
	int added = 0;
	for (int i = 0; i < f->nres; i++) {
		const uint8_t *d = f->res[i].d;
		uint32_t n = f->res[i].n;
		if (f->res[i].type == 'thga' && n >= 64) {
			struct comp *c = comp_add();
			if (!c) break;
			c->type = be32(d); c->sub = be32(d + 4); c->manu = be32(d + 8); c->flags = be32(d + 12); c->mask = be32(d + 16);
			c->name_ty = be32(d + 26); c->name_id = (int16_t)be16(d + 30);
			c->info_ty = be32(d + 32); c->info_id = (int16_t)be16(d + 36);
			for (int k = 0; k < 3; k++) c->alias[k] = be32(d + 44 + 4 * k);
			if (n >= 70) { c->map_ty = be32(d + 64); c->map_id = (int16_t)be16(d + 68); }
			c->isalias = 1;
			c->rf = f;
			added++;
			continue;
		}
		if (f->res[i].type != 'thng' || n < 58) continue;
		uint32_t np = be32(d + 54);
		for (uint32_t k = 0; k < np && 58 + 12 * (k + 1) <= n; k++) {
			const uint8_t *p = d + 58 + 12 * k;
			if (be16(p + 10) != 6) continue;	// the i386 half
			struct res *e = rfile_find(f, be32(p + 4), (int16_t)be16(p + 8));
			struct comp *c = e ? comp_add() : NULL;
			if (!c) break;
			c->type = be32(d); c->sub = be32(d + 4); c->manu = be32(d + 8); c->flags = be32(p); c->mask = be32(d + 16);
			c->name_ty = be32(d + 26); c->name_id = (int16_t)be16(d + 30);
			c->info_ty = be32(d + 32); c->info_id = (int16_t)be16(d + 36);
			uint32_t t = 58 + 12 * np;
			if (t + 6 <= n) { c->map_ty = be32(d + t); c->map_id = (int16_t)be16(d + t + 4); }
			c->image = strdup(im);
			asprintf(&c->sym, "_%.*s", (int)strnlen((const char *)e->d, e->n), (const char *)e->d);
			c->rf = f;
			added++;
			break;
		}
	}
	LOG("components: %d from %s\n", added, name);
}
static struct comp *follow(struct comp *c)
{
	for (int hops = 0; c && c->isalias && hops < 4; hops++) {
		struct comp *t = NULL;
		for (uint32_t i = 0; i < ncomp && !t; i++) {
			struct comp *x = comps[i];
			if (x->gone || x == c || x->type != c->alias[0] || x->sub != c->alias[1]) continue;
			if (c->alias[2] && x->manu != c->alias[2]) continue;
			t = x;
		}
		c = t;
	}
	return c;
}
static g32 comp_entry(struct comp *c)
{
	if (!c || c->gone) return 0;
	if (!c->entry && c->image) {
		struct image *img = macho_load(c->image);
		if (img) {
			macho_run_initializers(img);
			c->entry = macho_sym(img, c->sym);
			if (!c->entry) c->entry = macho_local_sym(img, c->sym);
		}
		if (!c->entry) { fprintf(stderr, "[mac32] component %s: no %s in %s\n", cc(c->sub), c->sym, c->image); c->gone = 1; }
	}
	return c->entry;
}
// send one Component Manager message (open, close, can do, version, target ...)
static int32_t comp_send(struct inst *in, int what, int bytes, uint32_t p1)
{
	struct comp *c = in->c;
	g32 e = comp_entry(follow(c));
	if (!e) return invalidComponentID;
	g32 cp = gcalloc(1, 32);
	P8(cp + 1) = (uint8_t)bytes;
	P16(cp + 2) = (uint16_t)what;
	if (bytes == 2) P16(cp + 4) = (uint16_t)p1;
	if (bytes == 4) P32(cp + 4) = p1;
	P32(cp + 4 + (uint32_t)bytes) = in->tok;
	int32_t rc = (int32_t)gcall(e, 2, cp, in->storage);
	gfree(cp);
	return rc;
}
static struct inst *inst_new(struct comp *c)
{
	pthread_mutex_lock(&clk);
	uint32_t i = 1;
	while (i < ninst && insts[i]) i++;
	if (i == 1 << 16) { pthread_mutex_unlock(&clk); return NULL; }
	struct inst *in = insts[i] = calloc(1, sizeof *in);
	if (i == ninst) ninst++;
	in->tok = gcalloc(1, 32);
	P32(in->tok) = 'cins';
	P32(in->tok + 4) = i;
	in->c = c;
	pthread_mutex_unlock(&clk);
	return in;
}
static void inst_free(struct inst *in)
{
	pthread_mutex_lock(&clk);
	insts[P32(in->tok + 4)] = NULL;
	P32(in->tok) = 0;
	gfree(in->tok);
	free(in);
	pthread_mutex_unlock(&clk);
}
// open one; 0 and *err on failure
static g32 comp_open(struct comp *c, int *err)
{
	*err = invalidComponentID;
	if (!c || !comp_entry(follow(c))) return 0;
	struct inst *in = inst_new(c);
	if (!in) return 0;
	g32 tok = in->tok;
	LOG("open component %s %s %s\n", cc(c->type), cc(c->sub), cc(c->manu));
	int32_t rc = comp_send(in, -1, 4, tok);
	if (rc) {
		LOG("open component %s %s %s failed: %d\n", cc(c->type), cc(c->sub), cc(c->manu), rc);
		comp_send(in, -2, 4, tok);
		inst_free(in);
		*err = rc;
		return 0;
	}
	c->open++;
	*err = 0;
	return tok;
}
// a component can ask to be told it is being registered, and can decline
static int comp_usable(struct comp *c)
{
	if (c->gone || c->captured) return 0;
	if (!(c->flags & 0x80000000u) || c->asked) return 1;
	c->asked = 1;
	struct inst *in = comp_entry(follow(c)) ? inst_new(c) : NULL;
	if (!in) { c->gone = 1; return 0; }
	int rc = comp_send(in, -1, 4, in->tok);
	if (!rc) rc = comp_send(in, -5, 0, 0);
	comp_send(in, -2, 4, in->tok);
	inst_free(in);
	if (rc) { LOG("component %s %s declines to register (%d)\n", cc(c->type), cc(c->sub), rc); c->gone = 1; }
	return !rc;
}
static int comp_match(struct comp *c, const uint32_t *d)
{
	if (c->gone) return 0;
	if (d[0] && d[0] != c->type) return 0;
	if (d[1] && d[1] != c->sub) return 0;
	if (d[2] && d[2] != c->manu) return 0;
	if ((d[3] & d[4]) != (c->flags & d[4])) return 0;
	return comp_usable(c);
}
void t_FindNextComponent(uint32_t *args, struct hres *r);	// audio.c: the host's
void t_OpenAComponent(uint32_t *args, struct hres *r);
void t_CloseComponent(uint32_t *args, struct hres *r);
static g32 comp_find(g32 prev, const uint32_t *d)
{
	uint32_t i = 0;
	struct comp *p = comp_of(prev);
	if (prev && !p) return 0;
	if (p) { while (i < ncomp && comps[i] != p) i++; i++; }
	for (; i < ncomp; i++) if (comp_match(comps[i], d)) return comps[i]->tok;
	return 0;
}
// AudioUnits and the audio codecs come from the host
static int host_type(uint32_t t) { return t >> 16 == ('a' << 8 | 'u'); }
static void t_tbFindNextComponent(uint32_t *args, struct hres *r)
{
	const uint32_t *d = G2H(A(1));
	g32 t = comp_find(A(0), d);
	if (!t && host_type(d[0])) {
		uint32_t a2[2] = { comp_of(A(0)) ? 0 : A(0), A(1) };
		t_FindNextComponent(a2, r);
		return;
	}
	LOG("FindNextComponent(%#x, %s %s %s %#x/%#x) = %#x\n", A(0), cc(d[0]), cc(d[1]), cc(d[2]), d[3], d[4], t);
	RET(t);
}
static void t_CountComponents(uint32_t *args, struct hres *r)
{
	const uint32_t *d = G2H(A(0));
	int n = 0;
	for (uint32_t i = 0; i < ncomp; i++) n += comp_match(comps[i], d);
	RET(n);
}
static void t_tbOpenAComponent(uint32_t *args, struct hres *r)
{
	struct comp *c = comp_of(A(0));
	if (!c) { t_OpenAComponent(args, r); return; }
	int e;
	P32(A(1)) = comp_open(c, &e);
	RET(e);
}
static void t_OpenComponent2(uint32_t *args, struct hres *r)
{
	void t_OpenComponent(uint32_t *args, struct hres *r);
	struct comp *c = comp_of(A(0));
	if (!c) { t_OpenComponent(args, r); return; }
	int e;
	RET(comp_open(c, &e));
}
static g32 open_default(uint32_t type, uint32_t sub, int *err)
{
	uint32_t d[5] = { type, sub, 0, 0, 0 };
	*err = -2;	// noCodecErr-like: nothing matches
	for (g32 t = 0; (t = comp_find(t, d)); ) {
		g32 i = comp_open(comp_of(t), err);
		if (i) return i;
	}
	*err = invalidComponentID;
	return 0;
}
static void t_OpenDefaultComponent(uint32_t *args, struct hres *r) { int e; RET(open_default(A(0), A(1), &e)); }
static void t_OpenADefaultComponent(uint32_t *args, struct hres *r)
{
	int e;
	P32(A(2)) = open_default(A(0), A(1), &e);
	RET(e);
}
static void t_tbCloseComponent(uint32_t *args, struct hres *r)
{
	struct inst *in = inst_of(A(0));
	if (!in) { if (A(0) && low_ok(A(0)) && P32(A(0)) != 0) t_CloseComponent(args, r); else RET(badComponentInstance); return; }
	int32_t rc = comp_send(in, -2, 4, in->tok);
	in->c->open--;
	inst_free(in);
	RET(rc);
}
static void t_GetComponentInfo(uint32_t *args, struct hres *r)
{
	// (component, desc *, name handle, info handle, icon handle)
	struct comp *c = comp_of(A(0));
	struct inst *in = c ? NULL : inst_of(A(0));
	if (in) c = in->c;
	if (!c) { RET(invalidComponentID); return; }
	// the mask comes back as the component's own ID: QuickTime compares it with
	// what it passed in to tell a component from an open instance
	if (A(1)) { uint32_t *d = G2H(A(1)); d[0] = c->type; d[1] = c->sub; d[2] = c->manu; d[3] = c->flags; d[4] = c->tok; }
	for (int i = 0; i < 2; i++) {
		g32 h = A(2 + i);
		if (!h) continue;
		struct res *x = rfile_find(c->rf, i ? c->info_ty : c->name_ty, i ? c->info_id : c->name_id);
		g32 own = i ? c->info : c->name;
		if (x) { if (!tb_sethandlesize(h, x->n)) memcpy(G2H(P32(h)), x->d, x->n); }
		else if (is_handle(own)) put_in_handle(h, P32(own), P32(own + H_SIZE));
		else if (!tb_sethandlesize(h, 1)) P8(P32(h)) = 0;
	}
	if (A(4)) tb_sethandlesize(A(4), 0);
	RET(0);
}
static int32_t dispatch(struct inst *in, g32 cp)
{
	g32 e = comp_entry(follow(in->c));
	if (!e) return badComponentInstance;
	return (int32_t)gcall(e, 2, cp, in->storage);
}
// A Component given where an instance belongs stands for its default instance,
// which stays open: QuickTime reads records the codec made after the call.
static struct inst *default_inst(struct comp *c, int *e)
{
	if (!c) { *e = badComponentInstance; return NULL; }
	pthread_mutex_lock(&clk);
	if (!inst_of(c->own)) c->own = comp_open(c, e);
	struct inst *in = inst_of(c->own);
	pthread_mutex_unlock(&clk);
	return in;
}
static void t_CallComponentDispatch(uint32_t *args, struct hres *r)
{
	g32 cp = A(0), t = P32(cp + 4 + P8(cp + 1));
	struct inst *in = inst_of(t);
	if (!in) {
		int e = badComponentInstance;
		in = default_inst(comp_of(t), &e);
		if (!in) { LOG("component call %d on %#x: not an instance\n", (int16_t)P16(cp + 2), t); RET(e); return; }
		P32(cp + 4 + P8(cp + 1)) = in->c->own;
		int32_t rc = dispatch(in, cp);
		P32(cp + 4 + P8(cp + 1)) = t;
		RET(rc);
		return;
	}
	if (trace_calls) fprintf(stderr, "[component] %s %s call %d\n", cc(in->c->type), cc(in->c->sub), (int16_t)P16(cp + 2));
	int32_t rc = dispatch(in, cp);
	if (trace_calls) fprintf(stderr, "[component] %s %s = %d\n", cc(in->c->type), cc(in->c->sub), rc);
	RET(rc);
}
static void t_DelegateComponentCall(uint32_t *args, struct hres *r)
{
	// (original params, instance): the same call, answered by another component
	g32 cp = A(0), at = cp + 4 + P8(cp + 1), was = P32(at);
	struct inst *in = inst_of(A(1));
	if (!in) { RET(badComponentInstance); return; }
	P32(at) = A(1);
	int32_t rc = dispatch(in, cp);
	P32(at) = was;
	RET(rc);
}
static void message(uint32_t *args, struct hres *r, int what, int bytes, uint32_t p)
{
	struct inst *in = inst_of(A(0));
	int e = badComponentInstance;
	if (!in) in = default_inst(comp_of(A(0)), &e);
	if (!in) { RET(e); return; }
	RET(comp_send(in, what, bytes, p));
}
static void t_CallComponentOpen(uint32_t *args, struct hres *r) { message(args, r, -1, 4, A(1)); }
static void t_CallComponentClose(uint32_t *args, struct hres *r) { message(args, r, -2, 4, A(1)); }
static void t_CallComponentCanDo(uint32_t *args, struct hres *r) { message(args, r, -3, 2, A(1)); }
static void t_CallComponentVersion(uint32_t *args, struct hres *r) { message(args, r, -4, 0, 0); }
static void t_CallComponentTarget(uint32_t *args, struct hres *r)
{
	struct inst *in = inst_of(A(0));
	if (in) in->target = A(1);
	message(args, r, -6, 4, A(1));
}
static void t_CanDoBool(uint32_t *args, struct hres *r) { message(args, r, -3, 2, A(1)); RET((int32_t)r->rax == 1); }

// Call a component's routine with parameters unpacked from the record. The
// record holds them last to first, each at its Pascal width (one-byte ones
// take two); the ProcInfo gives the widths, four bytes for the storage first.
static int32_t unpack_call(g32 cp, g32 fn, uint32_t info, int with_storage, g32 storage)
{
	uint32_t a[16];
	int n = 0;
	uint32_t off = P8(cp + 1), sizes = info >> 6;
	if (with_storage) { a[n++] = storage; sizes >>= 2; }
	for (; (sizes & 3) && n < 16; sizes >>= 2) {
		uint32_t w = (sizes & 3) == 3 ? 4 : 2;
		if (off < w) {
			// routines that take their own instance as the last parameter
			LOG("component call %d: ProcInfo %#x asks for more than %u bytes\n", (int16_t)P16(cp + 2), info, P8(cp + 1));
			break;
		}
		off -= w;
		g32 at = cp + 4 + off;
		a[n++] = (sizes & 3) == 3 ? P32(at) : (sizes & 3) == 2 ? (uint32_t)(int16_t)P16(at) : P8(at);
	}
	return (int32_t)gcallv(fn, n, a, NULL);
}
static void t_CallComponentFunctionWithStorageProcInfo(uint32_t *args, struct hres *r)
{
	RET(unpack_call(A(1), A(2), A(3), 1, A(0)));
}
static void t_CallComponentFunctionProcInfo(uint32_t *args, struct hres *r) { RET(unpack_call(A(0), A(1), A(2), 0, 0)); }

static void t_SetComponentInstanceStorage(uint32_t *args, struct hres *r) { struct inst *in = inst_of(A(0)); if (in) in->storage = A(1); RET(0); }
static void t_GetComponentInstanceStorage(uint32_t *args, struct hres *r) { struct inst *in = inst_of(A(0)); RET(in ? in->storage : 0); }
static void t_SetComponentInstanceError(uint32_t *args, struct hres *r) { struct inst *in = inst_of(A(0)); if (in) in->err = (int16_t)A(1); RET(0); }
static void t_GetComponentInstanceError(uint32_t *args, struct hres *r)
{
	struct inst *in = inst_of(A(0));
	int e = in ? in->err : invalidComponentID;
	if (in) in->err = 0;
	RET(e);
}
// a component's own resource: from its bundle's file, or that of its language
static struct res *comp_res(struct comp *c, uint32_t type, int id)
{
	if (!c || !c->rf) return NULL;
	struct res *x = rfile_find(c->rf, type, id);
	if (x) return x;
	return rfile_find(c->rf, type, id);
}
static struct comp *either(g32 t) { struct inst *in = inst_of(t); return in ? in->c : comp_of(t); }
static void t_SetComponentRefcon(uint32_t *args, struct hres *r) { struct comp *c = follow(either(A(0))); if (c) c->refcon = A(1); RET(0); }
static void t_GetComponentRefcon(uint32_t *args, struct hres *r) { struct comp *c = follow(either(A(0))); RET(c ? c->refcon : 0); }
static void t_CountComponentInstances(uint32_t *args, struct hres *r) { struct comp *c = comp_of(A(0)); RET(c ? c->open : 0); }
static void t_GetComponentTypeModSeed(uint32_t *args, struct hres *r) { (void)args; RET(modseed); }
static g32 do_register(g32 desc, g32 entry, g32 name, g32 info)
{
	pthread_mutex_lock(&clk);
	struct comp *c = comp_add();
	if (c) {
		const uint32_t *d = G2H(desc);
		c->type = d[0]; c->sub = d[1]; c->manu = d[2]; c->flags = d[3]; c->mask = d[4];
		c->entry = entry;
		if (is_handle(name)) c->name = tb_handle_from(G2H(P32(name)), P32(name + H_SIZE));
		if (is_handle(info)) c->info = tb_handle_from(G2H(P32(info)), P32(info + H_SIZE));
		modseed++;
		LOG("register component %s %s %s, entry %#x\n", cc(d[0]), cc(d[1]), cc(d[2]), entry);
	}
	pthread_mutex_unlock(&clk);
	return c ? c->tok : 0;
}
static void t_RegisterComponent(uint32_t *args, struct hres *r) { RET(do_register(A(0), A(1), A(3), A(4))); }	// (desc, entry, global, name, info, icon)
static void t_UnregisterComponent(uint32_t *args, struct hres *r)
{
	struct comp *c = comp_of(A(0));
	if (c) { c->gone = 1; modseed++; }
	RET(c ? 0 : invalidComponentID);
}
static void t_SetDefaultComponent(uint32_t *args, struct hres *r)
{
	// (component, flags): move it to the front of the search order
	struct comp *c = comp_of(A(0));
	if (!c) { RET(invalidComponentID); return; }
	pthread_mutex_lock(&clk);
	uint32_t i = 0;
	while (i < ncomp && comps[i] != c) i++;
	if (i < ncomp) { memmove(comps + 1, comps, i * sizeof *comps); comps[0] = c; }
	modseed++;
	pthread_mutex_unlock(&clk);
	RET(0);
}
static void t_CaptureComponent(uint32_t *args, struct hres *r) { struct comp *c = comp_of(A(0)); if (c) c->captured = 1; RET(c ? A(0) : 0); }
static void t_UncaptureComponent(uint32_t *args, struct hres *r) { struct comp *c = comp_of(A(0)); if (c) c->captured = 0; RET(c ? 0 : invalidComponentID); }
static void t_ValidComponent(uint32_t *args, struct hres *r) { RET(comp_of(A(0)) || inst_of(A(0))); }
static void t_ResolveComponentAlias(uint32_t *args, struct hres *r) { struct comp *c = follow(either(A(0))); RET(c ? c->tok : A(0)); }
// 'thnr': 16-byte records, {type, public id, flags, resource type, resource id, pad}
static struct res *public_res(struct comp *c, uint32_t type, int id)
{
	struct res *m = c ? rfile_find(c->rf, c->map_ty, c->map_id) : NULL;
	for (uint32_t o = 0; m && o + 14 <= m->n; o += 16) {
		const uint8_t *e = m->d + o;
		if (be32(e) == type && (int16_t)be16(e + 4) == id) return comp_res(c, be32(e + 8), (int16_t)be16(e + 12));
	}
	return NULL;
}
static void t_GetComponentPublicResource(uint32_t *args, struct hres *r)
{
	// (component, type, id, Handle *)
	struct comp *c = either(A(0));
	struct res *x = public_res(c, A(1), (int16_t)A(2));
	if (!x) x = public_res(follow(c), A(1), (int16_t)A(2));
	LOG("public resource %s %d of %s %s: %s\n", cc(A(1)), (int16_t)A(2), c ? cc(c->type) : "?", c ? cc(c->sub) : "?", x ? "found" : "none");
	P32(A(3)) = x ? tb_handle_from(x->d, x->n) : 0;
	if (x) flip(x->type, G2H(P32(P32(A(3)))), x->n);
	RET(x ? 0 : resNotFound);
}
static void t_CallComponentGetPublicResource(uint32_t *args, struct hres *r) { t_GetComponentPublicResource(args, r); }
static void t_GetComponentResource(uint32_t *args, struct hres *r)
{
	struct comp *c = either(A(0));
	struct res *x = comp_res(c, A(1), (int16_t)A(2));
	if (!x) LOG("component resource %s %d of %s %s: none\n", cc(A(1)), (int16_t)A(2), c ? cc(c->type) : "?", c ? cc(c->sub) : "?");
	P32(A(3)) = x ? tb_handle_from(x->d, x->n) : 0;
	if (x) flip(x->type, G2H(P32(P32(A(3)))), x->n);
	RET(x ? 0 : resNotFound);
}
static void t_GetComponentIndString(uint32_t *args, struct hres *r)
{
	// (component, Str255, list id, index)
	struct comp *c = either(A(0));
	struct res *x = comp_res(c, 'STR#', (int16_t)A(2));
	P8(A(1)) = 0;
	if (!x) { RET(resNotFound); return; }
	const uint8_t *d = x->d + 2, *end = x->d + x->n;
	for (int i = (int16_t)A(3); --i > 0 && d < end; ) d += d[0] + 1;
	if (d < end && d + d[0] < end) memcpy(G2H(A(1)), d, d[0] + 1u);
	RET(0);
}
static void t_OpenComponentResFile(uint32_t *args, struct hres *r)
{
	struct comp *c = either(A(0));
	int n = c && c->rf ? tb_res_open(c->rf->path) : -1;
	RET(n);
}
static void t_OpenAComponentResFile(uint32_t *args, struct hres *r)
{
	t_OpenComponentResFile(args, r);
	P16(A(1)) = (uint16_t)r->rax;
	RET((int32_t)r->rax < 0 ? reserr : 0);
}

// ---- fixed point ---------------------------------------------------------------------------
static int32_t sat(double v) { return v >= 2147483647.0 ? INT32_MAX : v <= -2147483648.0 ? INT32_MIN : (int32_t)lrint(v); }
static int32_t w_FixMul(int32_t a, int32_t b) { return sat((double)a * b / 65536); }
static int32_t w_FixRound(int32_t a) { return (int16_t)((a + 0x8000) >> 16); }
static int32_t w_FixRatio(int32_t a, int32_t b) { return (int16_t)b ? sat((double)(int16_t)a / (int16_t)b * 65536) : (int16_t)a < 0 ? INT32_MIN : INT32_MAX; }
static int32_t w_FracMul(int32_t a, int32_t b) { return sat((double)a * b / 1073741824.0); }
static int32_t w_FracDiv(int32_t a, int32_t b) { return b ? sat((double)a / b * 1073741824.0) : INT32_MAX; }
static int32_t w_FracSin(int32_t a) { return sat(sin(a / 65536.0) * 1073741824.0); }
static int32_t w_FracCos(int32_t a) { return sat(cos(a / 65536.0) * 1073741824.0); }
static int32_t w_FracSqrt(int32_t a) { return sat(sqrt((uint32_t)a / 1073741824.0) * 1073741824.0); }
static int32_t w_X2Fix(double x) { return sat(x * 65536); }
static int32_t w_X2Frac(double x) { return sat(x * 1073741824.0); }
static double w_Frac2X(int32_t a) { return a / 1073741824.0; }
// wide is {hi, lo} in the UnsignedWide sense, little-endian on Intel: a plain 64-bit integer
static void t_WideAdd(uint32_t *args, struct hres *r) { *(int64_t *)G2H(A(0)) += *(int64_t *)G2H(A(1)); RET(A(0)); }
static void t_WideSubtract(uint32_t *args, struct hres *r) { *(int64_t *)G2H(A(0)) -= *(int64_t *)G2H(A(1)); RET(A(0)); }

// queue headers: flags 0, head 2, tail 6; an element starts with its link
static pthread_mutex_t qlk = PTHREAD_MUTEX_INITIALIZER;
static void t_Enqueue(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	P32(A(0)) = 0;
	if (P32(A(1) + 6)) P32(P32(A(1) + 6)) = A(0); else P32(A(1) + 2) = A(0);
	P32(A(1) + 6) = A(0);
	pthread_mutex_unlock(&qlk);
	RET(0);
}
static void t_Dequeue(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	g32 prev = 0, e = P32(A(1) + 2);
	while (e && e != A(0)) { prev = e; e = P32(e); }
	if (e) {
		if (prev) P32(prev) = P32(e); else P32(A(1) + 2) = P32(e);
		if (P32(A(1) + 6) == e) P32(A(1) + 6) = prev;
	}
	pthread_mutex_unlock(&qlk);
	RET(e ? 0 : -1);
}

static struct hfn toolbox[] = {
	R("_NewHandle", t_NewHandle), R("_NewHandleClear", t_NewHandle), R("_TempNewHandle", t_CSNewHandle),
	R("_NewEmptyHandle", t_NewEmptyHandle),
	R("_DisposeHandle", t_DisposeHandle), R("_GetHandleSize", t_GetHandleSize), R("_SetHandleSize", t_SetHandleSize),
	R("_EmptyHandle", t_EmptyHandle), R("_ReallocateHandle", t_ReallocateHandle), R("_RecoverHandle", t_RecoverHandle),
	R("_HLock", t_HLock), R("_HLockHi", t_HLock), R("_HUnlock", t_HUnlock), R("_HNoPurge", t_HNoPurge), R("_HPurge", t_HNoPurge),
	R("_MoveHHi", t_HNoPurge), R("_HGetState", t_HGetState), R("_HSetState", t_HSetState),
	R("_HandToHand", t_HandToHand), R("_PtrToHand", t_PtrToHand), R("_PtrToXHand", t_PtrToXHand),
	R("_PtrAndHand", t_PtrAndHand), R("_HandAndHand", t_HandAndHand), R("_Munger", t_Munger),
	R("_NewHandleFromExternalPtr", t_NewHandleFromExternalPtr),
	R("_MemError", t_MemError), R("_LMSetMemErr", t_LMSetMemErr),
	R("_NewPtr", t_NewPtr), R("_NewPtrClear", t_NewPtr), R("_DisposePtr", t_DisposePtr),
	R("_GetPtrSize", t_GetPtrSize), R("_SetPtrSize", t_SetPtrSize),
	R("_BlockMove", t_BlockMove), R("_BlockMoveData", t_BlockMove),
	R("_FreeMem", t_FreeMem), R("_TempFreeMem", t_FreeMem), R("_PurgeSpace", t_nop),
	R("_CSMemNewHandle", t_CSNewHandle), R("_CSMemNewHandleClear", t_CSNewHandle), R("_CSMemNewEmptyHandle", t_CSNewEmptyHandle),
	R("_CSMemDisposeHandle", t_DisposeHandle), R("_CSMemGetHandleSize", t_CSGetHandleSize), R("_CSMemSetHandleSize", t_SetHandleSize),
	R("_CSMemEmptyHandle", t_EmptyHandle), R("_CSMemReallocateHandle", t_ReallocateHandle), R("_CSMemRecoverHandle", t_CSRecoverHandle),
	R("_CSMemHGetState", t_CSHGetState), R("_CSMemHSetState", t_HSetState),
	R("_CSMemHandToHand", t_HandToHand), R("_CSMemPtrToHand", t_PtrToHand), R("_CSMemPtrToXHand", t_PtrToXHand),
	R("_CSMemPtrAndHand", t_PtrAndHand), R("_CSMemHandAndHand", t_HandAndHand), R("_CSMemMunger", t_CSMunger),
	R("_CSMemNewPtr", t_CSNewPtr), R("_CSMemNewPtrClear", t_CSNewPtr), R("_CSMemDisposePtr", t_DisposePtr),
	R("_CSMemGetPtrSize", t_CSGetPtrSize), R("_CSMemSetPtrSize", t_SetPtrSize),

	R("_GetResource", t_GetResource), R("_Get1Resource", t_Get1Resource), R("_GetIndResource", t_GetIndResource),
	R("_Get1IndResource", t_Get1IndResource), R("_CountResources", t_CountResources), R("_Count1Resources", t_Count1Resources),
	R("_LoadResource", t_LoadResource), R("_ReleaseResource", t_ReleaseResource), R("_DetachResource", t_DetachResource),
	R("_GetResInfo", t_GetResInfo), R("_GetResAttrs", t_GetResAttrs), R("_GetResourceSizeOnDisk", t_GetResourceSizeOnDisk),
	R("_HomeResFile", t_HomeResFile), R("_CurResFile", t_CurResFile), R("_UseResFile", t_UseResFile),
	R("_CloseResFile", t_CloseResFile), R("_ResError", t_ResError), R("_LMGetResErr", t_ResError), R("_SetResLoad", t_SetResLoad),
	R("_GetString", t_GetString), R("_GetIndString", t_GetIndString), R("_FSOpenResFile", t_FSOpenResFile),
	R("_FSpOpenResFile", t_FSpOpenResFile), R("_FSOpenResourceFile", t_FSOpenResourceFile),
	R("_RMOpenResourceFileRef", t_RMOpenResourceFileRef), R("_RMGetResource", t_RMGetResource),
	R("_RMGetResourceCount", t_RMGetResourceCount), R("_RMGetIndexedResource", t_RMGetIndexedResource),
	R("_RMCloseResourceFile", t_nop),

	R("_FindNextComponent", t_tbFindNextComponent), R("_CountComponents", t_CountComponents),
	R("_OpenAComponent", t_tbOpenAComponent), R("_OpenComponent", t_OpenComponent2), R("_CloseComponent", t_tbCloseComponent),
	R("_OpenDefaultComponent", t_OpenDefaultComponent), R("_OpenADefaultComponent", t_OpenADefaultComponent),
	R("_GetComponentInfo", t_GetComponentInfo), R("_CallComponentDispatch", t_CallComponentDispatch),
	R("_DelegateComponentCall", t_DelegateComponentCall),
	R("_CallComponentOpen", t_CallComponentOpen), R("_CallComponentClose", t_CallComponentClose),
	R("_CallComponentCanDo", t_CallComponentCanDo), R("_CallComponentVersion", t_CallComponentVersion),
	R("_GetComponentVersion", t_CallComponentVersion), R("_CallComponentTarget", t_CallComponentTarget),
	R("_ComponentFunctionImplemented", t_CanDoBool), R("_ComponentSetTarget", t_CallComponentTarget),
	R("_CallComponentFunctionWithStorageProcInfo", t_CallComponentFunctionWithStorageProcInfo),
	R("_CallComponentFunctionProcInfo", t_CallComponentFunctionProcInfo),
	R("_SetComponentInstanceStorage", t_SetComponentInstanceStorage), R("_GetComponentInstanceStorage", t_GetComponentInstanceStorage),
	R("_SetComponentInstanceError", t_SetComponentInstanceError), R("_GetComponentInstanceError", t_GetComponentInstanceError),
	R("_SetComponentRefcon", t_SetComponentRefcon), R("_GetComponentRefcon", t_GetComponentRefcon),
	R("_CountComponentInstances", t_CountComponentInstances), R("_GetComponentTypeModSeed", t_GetComponentTypeModSeed),
	R("_GetComponentListModSeed", t_GetComponentTypeModSeed),
	R("_RegisterComponent", t_RegisterComponent), R("_UnregisterComponent", t_UnregisterComponent), R("_DestroyComponent", t_UnregisterComponent),
	R("_SetDefaultComponent", t_SetDefaultComponent), R("_CaptureComponent", t_CaptureComponent), R("_UncaptureComponent", t_UncaptureComponent),
	R("_ValidComponent", t_ValidComponent), R("_ResolveComponentAlias", t_ResolveComponentAlias),
	R("_GetComponentPublicResource", t_GetComponentPublicResource), R("_CallComponentGetPublicResource", t_CallComponentGetPublicResource),
	R("_GetComponentResource", t_GetComponentResource), R("_GetComponentIndString", t_GetComponentIndString),
	R("_OpenComponentResFile", t_OpenComponentResFile), R("_OpenAComponentResFile", t_OpenAComponentResFile),
	R("_CloseComponentResFile", t_CloseResFile),
	R("_SetComponentMgrFlags", t_nop), R("_GetComponentMgrFlags", t_nop),
	R("_CSSetComponentsThreadMode", t_nop), R("_CSGetComponentsThreadMode", t_nop),

	G("_FixMul", w_FixMul, "i:ii"), G("_FixRound", w_FixRound, "i:i"), G("_FixRatio", w_FixRatio, "i:ii"),
	G("_FracMul", w_FracMul, "i:ii"), G("_FracDiv", w_FracDiv, "i:ii"), G("_FracSin", w_FracSin, "i:i"), G("_FracCos", w_FracCos, "i:i"),
	G("_FracSqrt", w_FracSqrt, "i:i"), G("_X2Fix", w_X2Fix, "i:d"), G("_X2Frac", w_X2Frac, "i:d"), G("_Frac2X", w_Frac2X, "d:i"),
	R("_WideAdd", t_WideAdd), R("_WideSubtract", t_WideSubtract),
	R("_Enqueue", t_Enqueue), R("_Dequeue", t_Dequeue),
};

void toolbox_components_init(void)
{
	const char *root = macho_quicktime_root();
	char d[PATH_MAX];
	snprintf(d, sizeof d, "%s/System/Library/QuickTime", root);
	// QuickTimeMPEG goes first: QuickTimeComponents has a sound-only alias of
	// the MPEG importer, and a search by type alone must not find that one
	static const char *const own[] = { "QuickTimeMPEG", "QuickTimeComponents", "QuickTimeImporters", "QuickTimeMPEG4", "QuickTimeH264",
		"QuickTime3GPP", "AppleProResDecoder", "QuickTimeFireWireDV", "QuickTimeStreaming", "QuickTimeVR" };
	for (size_t i = 0; i < sizeof own / sizeof own[0]; i++) scan_bundle(d, own[i]);
	snprintf(d, sizeof d, "%s/System/Library/Components", root);
	scan_bundle(d, "CoreMediaAuthoringPrivateComponents");
	scan_bundle(d, "AudioCodecs");
}

void thunks_toolbox_init(void)
{
	if (!macho_quicktime_root()) return;
	OVERRIDE(toolbox);
	toolbox_components_init();
}
