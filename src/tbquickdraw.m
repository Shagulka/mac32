// QuickDraw for Apple's 32-bit QuickTime 7 (see toolbox.c): offscreen worlds,
// pixel maps, regions, colours and CopyBits. QuickTime's codecs write straight
// into a pixel map's memory, so what matters is that ports, pixel maps and
// regions are laid out as QuickDraw laid them out. A window's port is a buffer
// too; tb_port_image hands it to the view that shows it.
#import <AppKit/AppKit.h>
#include "toolbox.h"
#include <pthread.h>
#include <string.h>

// ---- rectangles --------------------------------------------------------------------------------
struct qrect { int16_t top, left, bottom, right; };
static struct qrect rd(g32 a) { struct qrect q = {0}; if (a) memcpy(&q, G2H(a), 8); return q; }
static void wr(g32 a, struct qrect q) { if (a) memcpy(G2H(a), &q, 8); }
static int empty(struct qrect q) { return q.bottom <= q.top || q.right <= q.left; }
static struct qrect sect(struct qrect a, struct qrect b)
{
	struct qrect q = { MAX(a.top, b.top), MAX(a.left, b.left), MIN(a.bottom, b.bottom), MIN(a.right, b.right) };
	return empty(q) ? (struct qrect){0} : q;
}
static void t_SetRect(uint32_t *args, struct hres *r) { (void)r; wr(A(0), (struct qrect){ (int16_t)A(2), (int16_t)A(1), (int16_t)A(4), (int16_t)A(3) }); }
static void t_OffsetRect(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qrect q = rd(A(0));
	int16_t dh = (int16_t)A(1), dv = (int16_t)A(2);
	q.left += dh; q.right += dh; q.top += dv; q.bottom += dv;
	wr(A(0), q);
}
static void t_InsetRect(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qrect q = rd(A(0));
	int16_t dh = (int16_t)A(1), dv = (int16_t)A(2);
	q.left += dh; q.right -= dh; q.top += dv; q.bottom -= dv;
	wr(A(0), empty(q) ? (struct qrect){0} : q);
}
static void t_SectRect(uint32_t *args, struct hres *r) { struct qrect q = sect(rd(A(0)), rd(A(1))); wr(A(2), q); RET(!empty(q)); }
static struct qrect unite(struct qrect a, struct qrect b)
{
	if (empty(a)) return b;
	if (empty(b)) return a;
	return (struct qrect){ MIN(a.top, b.top), MIN(a.left, b.left), MAX(a.bottom, b.bottom), MAX(a.right, b.right) };
}
static void t_UnionRect(uint32_t *args, struct hres *r) { (void)r; wr(A(2), unite(rd(A(0)), rd(A(1)))); }
static void t_EmptyRect(uint32_t *args, struct hres *r) { RET(empty(rd(A(0)))); }
static void t_EqualRect(uint32_t *args, struct hres *r) { RET(!memcmp(G2H(A(0)), G2H(A(1)), 8)); }
static void t_PtInRect(uint32_t *args, struct hres *r)
{
	int16_t v = (int16_t)A(0), h = (int16_t)(A(0) >> 16);
	struct qrect q = rd(A(1));
	RET(v >= q.top && v < q.bottom && h >= q.left && h < q.right);
}
static void t_MapRect(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qrect q = rd(A(0)), s = rd(A(1)), d = rd(A(2));
	int sw = s.right - s.left, sh = s.bottom - s.top, dw = d.right - d.left, dh = d.bottom - d.top;
	if (!sw || !sh) return;
	q.left = (int16_t)(d.left + (q.left - s.left) * dw / sw); q.right = (int16_t)(d.left + (q.right - s.left) * dw / sw);
	q.top = (int16_t)(d.top + (q.top - s.top) * dh / sh); q.bottom = (int16_t)(d.top + (q.bottom - s.top) * dh / sh);
	wr(A(0), q);
}

// ---- regions -----------------------------------------------------------------------------------
// The handle's data is QuickDraw's own format: size, bounding box, and for
// anything but one rectangle, per changed row: y, x inversion points, 0x7fff;
// a last 0x7fff ends it.
enum { STOP = 0x7fff };
struct sweep { const int16_t *p, *end; int16_t xs[4096]; int n; int16_t next; struct qrect box; int rect; };

static void sweep_open(struct sweep *s, g32 h)
{
	memset(s, 0, offsetof(struct sweep, xs));
	s->n = 0;
	s->next = STOP;
	if (!h || !P32(h)) return;
	const uint8_t *d = G2H(P32(h));
	uint32_t size = *(uint16_t *)d;
	memcpy(&s->box, d + 2, 8);
	s->rect = size <= 10;
	if (s->rect) { if (!empty(s->box)) s->next = s->box.top; return; }
	s->p = (const int16_t *)(d + 10);
	s->end = (const int16_t *)(d + size);
	s->next = s->p < s->end ? *s->p : STOP;
}
static void toggle(int16_t *xs, int *n, int16_t x)
{
	int i = 0;
	while (i < *n && xs[i] < x) i++;
	if (i < *n && xs[i] == x) { memmove(xs + i, xs + i + 1, (size_t)(*n - i - 1) * 2); (*n)--; return; }
	if (*n >= 4094) return;
	memmove(xs + i + 1, xs + i, (size_t)(*n - i) * 2);
	xs[i] = x;
	(*n)++;
}
static void sweep_to(struct sweep *s, int16_t y)	// apply the change at row y, if it is next
{
	if (s->next != y || y == STOP) return;
	if (s->rect) {
		toggle(s->xs, &s->n, s->box.left);
		toggle(s->xs, &s->n, s->box.right);
		s->next = y == s->box.top ? s->box.bottom : STOP;
		return;
	}
	s->p++;
	while (s->p < s->end && *s->p != STOP) toggle(s->xs, &s->n, *s->p++);
	s->p++;
	s->next = s->p < s->end ? *s->p : STOP;
}
static void rgn_put(g32 h, const int16_t *v, int n, struct qrect box)
{
	// a plain rectangle: two rows of the same two points
	int rect = n == 0 || (n == 9 && v[1] == v[5] && v[2] == v[6] && v[3] == STOP && v[7] == STOP);
	uint32_t size = rect ? 10 : 10 + (uint32_t)n * 2;
	if (tb_sethandlesize(h, size)) return;
	uint8_t *d = G2H(P32(h));
	*(uint16_t *)d = (uint16_t)size;
	memcpy(d + 2, &box, 8);
	if (!rect) memcpy(d + 10, v, (size_t)n * 2);
}
enum { OP_UNION, OP_SECT, OP_DIFF, OP_XOR };
static void rgn_op(g32 a, g32 b, g32 out, int op)
{
	static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
	static struct sweep sa, sb;
	pthread_mutex_lock(&lk);
	sweep_open(&sa, a);
	sweep_open(&sb, b);
	int cap = 1024, n = 0, pn = 0;
	int16_t *v = malloc((size_t)cap * 2), prev[4096];
	struct qrect box = { STOP, STOP, -STOP, -STOP };
	for (;;) {
		int16_t y = MIN(sa.next, sb.next);
		if (y == STOP) break;
		sweep_to(&sa, y);
		sweep_to(&sb, y);
		int16_t cur[4096];
		int cn = 0, i = 0, j = 0, ia = 0, ib = 0, in = 0;
		while (i < sa.n || j < sb.n) {
			int16_t x = i < sa.n && (j >= sb.n || sa.xs[i] <= sb.xs[j]) ? sa.xs[i] : sb.xs[j];
			if (i < sa.n && sa.xs[i] == x) { ia ^= 1; i++; }
			if (j < sb.n && sb.xs[j] == x) { ib ^= 1; j++; }
			int now = op == OP_UNION ? ia | ib : op == OP_SECT ? ia & ib : op == OP_DIFF ? ia & !ib : ia ^ ib;
			if (now != in && cn < 4094) { cur[cn++] = x; in = now; }
		}
		int16_t diff[4096];
		int dn = 0;
		for (int k = 0; k < cn; k++) toggle(diff, &dn, cur[k]);
		for (int k = 0; k < pn; k++) toggle(diff, &dn, prev[k]);
		if (dn) {
			if (n + dn + 3 > cap) v = realloc(v, (size_t)(cap = (n + dn + 3) * 2) * 2);
			v[n++] = y;
			memcpy(v + n, diff, (size_t)dn * 2);
			n += dn;
			v[n++] = STOP;
			box.top = MIN(box.top, y);
			box.bottom = MAX(box.bottom, y);
			if (cn) { box.left = MIN(box.left, cur[0]); box.right = MAX(box.right, cur[cn - 1]); }
		}
		memcpy(prev, cur, (size_t)cn * 2);
		pn = cn;
	}
	if (n) v[n++] = STOP; else box = (struct qrect){0};
	rgn_put(out, v, n, box);
	free(v);
	pthread_mutex_unlock(&lk);
}
static g32 rgn_new(void) { g32 h = tb_newhandle(10); P16(P32(h)) = 10; return h; }
static void rgn_rect(g32 h, struct qrect q) { if (h) rgn_put(h, NULL, 0, empty(q) ? (struct qrect){0} : q); }
static struct qrect rgn_box(g32 h) { return h && P32(h) ? rd(P32(h) + 2) : (struct qrect){0}; }
static int rgn_is_rect(g32 h) { return !h || !P32(h) || P16(P32(h)) <= 10; }

static void t_NewRgn(uint32_t *args, struct hres *r) { (void)args; RET(rgn_new()); }
static void t_DisposeRgn(uint32_t *args, struct hres *r) { (void)r; tb_disposehandle(A(0)); }
static void t_SetEmptyRgn(uint32_t *args, struct hres *r) { (void)r; rgn_rect(A(0), (struct qrect){0}); }
static void t_SetRectRgn(uint32_t *args, struct hres *r) { (void)r; rgn_rect(A(0), (struct qrect){ (int16_t)A(2), (int16_t)A(1), (int16_t)A(4), (int16_t)A(3) }); }
static void t_RectRgn(uint32_t *args, struct hres *r) { (void)r; rgn_rect(A(0), rd(A(1))); }
static void rgn_copy(g32 s, g32 d)
{
	if (!s || !d || s == d) return;
	if (!P32(s)) { rgn_rect(d, (struct qrect){0}); return; }
	uint32_t n = P16(P32(s));
	if (!tb_sethandlesize(d, n)) memcpy(G2H(P32(d)), G2H(P32(s)), n);
}
static void t_CopyRgn(uint32_t *args, struct hres *r) { (void)r; rgn_copy(A(0), A(1)); }
static void t_UnionRgn(uint32_t *args, struct hres *r) { (void)r; rgn_op(A(0), A(1), A(2), OP_UNION); }
static void t_SectRgn(uint32_t *args, struct hres *r) { (void)r; rgn_op(A(0), A(1), A(2), OP_SECT); }
static void t_DiffRgn(uint32_t *args, struct hres *r) { (void)r; rgn_op(A(0), A(1), A(2), OP_DIFF); }
static void t_XorRgn(uint32_t *args, struct hres *r) { (void)r; rgn_op(A(0), A(1), A(2), OP_XOR); }
static void t_EmptyRgn(uint32_t *args, struct hres *r) { RET(empty(rgn_box(A(0)))); }
static void t_EqualRgn(uint32_t *args, struct hres *r)
{
	if (!A(0) || !A(1) || !P32(A(0)) || !P32(A(1))) { RET(A(0) == A(1)); return; }
	uint32_t n = P16(P32(A(0)));
	RET(n == P16(P32(A(1))) && !memcmp(G2H(P32(A(0))), G2H(P32(A(1))), n));
}
static void t_IsRegionRectangular(uint32_t *args, struct hres *r) { RET(rgn_is_rect(A(0))); }
static void t_GetRegionBounds(uint32_t *args, struct hres *r) { wr(A(1), rgn_box(A(0))); RET(A(1)); }
static void t_OffsetRgn(uint32_t *args, struct hres *r)
{
	(void)r;
	if (!A(0) || !P32(A(0))) return;
	int16_t dh = (int16_t)A(1), dv = (int16_t)A(2), *p = G2H(P32(A(0)) + 10), *end = G2H(P32(A(0)) + P16(P32(A(0))));
	struct qrect q = rgn_box(A(0));
	if (empty(q)) return;
	q.top += dv; q.bottom += dv; q.left += dh; q.right += dh;
	wr(P32(A(0)) + 2, q);
	while (p < end && *p != STOP) {
		*p++ += dv;
		while (p < end && *p != STOP) *p++ += dh;
		p++;
	}
}
static int rgn_has(g32 h, int16_t y, int16_t x)
{
	static struct sweep s;
	static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
	pthread_mutex_lock(&lk);
	sweep_open(&s, h);
	while (s.next != STOP && s.next <= y) sweep_to(&s, s.next);
	int in = 0;
	for (int i = 0; i < s.n && s.xs[i] <= x; i++) in ^= 1;
	pthread_mutex_unlock(&lk);
	return in;
}
static void t_PtInRgn(uint32_t *args, struct hres *r) { RET(rgn_has(A(1), (int16_t)A(0), (int16_t)(A(0) >> 16))); }
static void t_RectInRgn(uint32_t *args, struct hres *r)
{
	g32 t = rgn_new();
	rgn_rect(t, rd(A(0)));
	rgn_op(t, A(1), t, OP_SECT);
	RET(!empty(rgn_box(t)));
	tb_disposehandle(t);
}
static void t_InsetRgn(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qrect q = rgn_box(A(0));
	int16_t dh = (int16_t)A(1), dv = (int16_t)A(2);
	q.left += dh; q.right -= dh; q.top += dv; q.bottom -= dv;
	rgn_rect(A(0), q);
}
static void t_HandleToRgn(uint32_t *args, struct hres *r) { (void)r; if (tb_handlesize(A(0)) >= 10) rgn_copy(A(0), A(1)); }
static void t_RgnToHandle(uint32_t *args, struct hres *r) { (void)r; rgn_copy(A(0), A(1)); }

// ---- pixel maps ---------------------------------------------------------------------------------
enum { PM_BASE = 0, PM_ROW = 4, PM_BOUNDS = 6, PM_VERSION = 14, PM_HRES = 22, PM_VRES = 26, PM_TYPE = 30, PM_SIZE = 32, PM_CMPN = 34,
       PM_CMPS = 36, PM_FORMAT = 38, PM_TABLE = 42, PM_EXT = 46, PM_LEN = 50 };
static g32 maindev, thedev;
static int qderr;
static uint32_t seed = 1024;

static int depth_of(uint32_t f)
{
	switch (f) {
	case 0: case 32: case 'BGRA': case 'ABGR': case 'RGBA': return 32;
	case 24: case '24BG': return 24;
	case 16: case 'L555': case '5551': case 'B565': case 'L565': case '2vuy': case 'yuvs': case 'yuvu': return 16;
	case 33: return 1;
	case 34: return 2;
	case 36: return 4;
	case 40: return 8;
	default: return f <= 8 ? (int)f : 32;
	}
}
static g32 ctab(int id)
{
	int depth = id & 31, gray = id > 32 && id <= 40, n = depth <= 8 && depth ? 1 << (gray ? id - 32 : depth) : 1;
	if (id == 40) n = 256;
	g32 h = tb_newhandle(8 + 8 * (uint32_t)n), d = P32(h);
	P32(d) = (uint32_t)id;			// ctSeed: the standard tables use their id
	P16(d + 6) = (uint16_t)(depth <= 8 || gray ? n - 1 : 0);
	for (int i = 0; i < n; i++) {
		uint16_t c[3];
		if (n == 256 && !gray && i < 215) { c[0] = (uint16_t)(0xffff - 0x3333 * (i / 36)); c[1] = (uint16_t)(0xffff - 0x3333 * (i / 6 % 6)); c[2] = (uint16_t)(0xffff - 0x3333 * (i % 6)); }
		else if (n == 256 && !gray && i < 255) {
			static const uint8_t ramp[10] = { 0xee, 0xdd, 0xbb, 0xaa, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11 };
			uint16_t v = (uint16_t)(ramp[(i - 215) % 10] * 0x101);
			int g = (i - 215) / 10;
			c[0] = g == 0 || g == 3 ? v : 0; c[1] = g == 1 || g == 3 ? v : 0; c[2] = g == 2 || g == 3 ? v : 0;
		} else c[0] = c[1] = c[2] = (uint16_t)(n > 1 ? 0xffff - 0xffff * i / (n - 1) : 0);
		P16(d + 8 + 8 * (g32)i) = (uint16_t)i;
		memcpy(G2H(d + 10 + 8 * (g32)i), c, 6);
	}
	return h;
}
static void pm_format(g32 pm, uint32_t f)
{
	int d = depth_of(f);
	P16(pm + PM_TYPE) = d > 8 ? 16 : 0;		// RGBDirect
	P16(pm + PM_SIZE) = (uint16_t)d;
	P16(pm + PM_CMPN) = d > 8 ? 3 : 1;
	P16(pm + PM_CMPS) = (uint16_t)(d == 16 ? 5 : d > 16 ? 8 : d);
	P32(pm + PM_FORMAT) = f ? f : 32;
	P32(pm + PM_HRES) = P32(pm + PM_VRES) = 72 << 16;
}
static g32 pm_new(void)
{
	g32 h = tb_newhandle(PM_LEN);
	pm_format(P32(h), 32);
	P16(P32(h) + PM_ROW) = 0x8000;
	P32(P32(h) + PM_TABLE) = ctab(32);
	return h;
}
static void t_NewPixMap(uint32_t *args, struct hres *r) { (void)args; RET(pm_new()); }
static void t_DisposePixMap(uint32_t *args, struct hres *r) { (void)r; if (A(0)) { tb_disposehandle(P32(P32(A(0)) + PM_TABLE)); tb_disposehandle(A(0)); } }
static void t_CopyPixMap(uint32_t *args, struct hres *r)
{
	(void)r;
	g32 s = P32(A(0)), d = P32(A(1)), tab = P32(d + PM_TABLE);
	memcpy(G2H(d), G2H(s), PM_LEN);
	P32(d + PM_TABLE) = tab;
	g32 st = P32(s + PM_TABLE);
	if (st && tab && !tb_sethandlesize(tab, tb_handlesize(st))) memcpy(G2H(P32(tab)), G2H(P32(st)), tb_handlesize(st));
}
static void t_GetCTable(uint32_t *args, struct hres *r) { RET(ctab((int16_t)A(0) > 64 ? (int16_t)A(0) - 64 : (int16_t)A(0))); }
static void t_DisposeCTable(uint32_t *args, struct hres *r) { (void)r; tb_disposehandle(A(0)); }
static void t_GetCTSeed(uint32_t *args, struct hres *r) { (void)args; RET(seed++); }

// ---- devices ------------------------------------------------------------------------------------
static g32 main_device(void)
{
	if (maindev) return maindev;
	CGRect b = CGDisplayBounds(CGMainDisplayID());
	struct qrect q = { 0, 0, (int16_t)b.size.height, (int16_t)b.size.width };
	g32 h = tb_newhandle(62), d = P32(h), pm = pm_new();
	pm_format(P32(pm), 'BGRA');
	P16(P32(pm) + PM_ROW) = (uint16_t)(0x8000 | ((q.right * 4) & 0x3fff));
	wr(P32(pm) + PM_BOUNDS, q);
	P16(d + 4) = 2;				// directType
	P16(d + 20) = 0xa801;			// active, main screen, screen device, colour
	P32(d + 22) = pm;
	wr(d + 34, q);
	thedev = maindev = h;
	return h;
}
static void t_GetMainDevice(uint32_t *args, struct hres *r) { (void)args; RET(main_device()); }
static void t_GetGDevice(uint32_t *args, struct hres *r) { (void)args; main_device(); RET(thedev); }
static void t_SetGDevice(uint32_t *args, struct hres *r) { main_device(); thedev = A(0) ? A(0) : maindev; RET(0); }
static void t_GetNextDevice(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static void t_TestDeviceAttribute(uint32_t *args, struct hres *r) { RET(A(0) ? P16(P32(A(0)) + 20) >> (A(1) & 15) & 1 : 0); }
static void t_HasDepth(uint32_t *args, struct hres *r) { RET((A(1) & 0xffff) >= 16); }
static void t_DMGetDisplayIDByGDevice(uint32_t *args, struct hres *r) { P32(A(1)) = CGMainDisplayID(); RET(0); }

// ---- ports --------------------------------------------------------------------------------------
// guest block, laid out like the front of a CGrafPort so that a port can be
// passed where a BitMap goes: +0 PixMapHandle, +4 version 0xC000 (the two top
// bits say "a port, not a bitmap"), +8 our magic and index.
enum { PORT_LEN = 128, PORT_MAGIC = 'qPRT' };
struct qport {
	g32 tok, pix, clip, vis, buf, dev, procs;
	struct qrect rect;			// portRect
	uint16_t fore[3], back[3], op[3], hil[3];
	int16_t penh, penv, penw, pent, penmode, font, face, mode, size;
	int world;				// a GWorld (else a window's)
	uint32_t gen;				// counts drawing, for the view that shows it
};
static struct qport *qports[4096];
static uint32_t nqport = 1;
static pthread_mutex_t plk = PTHREAD_MUTEX_INITIALIZER;
static __thread g32 curport;

static struct qport *port(g32 t)
{
	if (t < LOW_START || t >= LOW_END || (t & 3) || P32(t + 8) != PORT_MAGIC) return NULL;
	uint32_t i = P32(t + 12);
	return i < nqport && qports[i] && qports[i]->tok == t ? qports[i] : NULL;
}
static struct qport *port_new(void)
{
	pthread_mutex_lock(&plk);
	uint32_t i = 1;
	while (i < nqport && qports[i]) i++;
	struct qport *p = i < 4096 ? calloc(1, sizeof *p) : NULL;
	if (p) {
		qports[i] = p;
		if (i == nqport) nqport++;
		p->tok = gcalloc(1, PORT_LEN);
		p->pix = pm_new();
		p->clip = rgn_new();
		p->vis = rgn_new();
		p->back[0] = p->back[1] = p->back[2] = 0xffff;
		p->penw = p->pent = 1;
		p->penmode = 8;
		p->mode = 1;
		P32(p->tok) = p->pix;
		P16(p->tok + 4) = 0xc000;
		P32(p->tok + 8) = PORT_MAGIC;
		P32(p->tok + 12) = i;
		rgn_rect(p->clip, (struct qrect){ -32767, -32767, 32767, 32767 });
	}
	pthread_mutex_unlock(&plk);
	return p;
}
// An offscreen world's base address is a handle (version 2) until LockPixels
// turns it into a pointer. QuickTime looks for that form, then swaps in memory
// of its own, so the pixels belong to the map and not to the port.
extern g32 tb_recover(g32 p);
static g32 pm_base(g32 pm) { g32 b = P32(pm + PM_BASE); return b && P16(pm + PM_VERSION) == 2 ? P32(b) : b; }
static void pixels_free(g32 pm)
{
	g32 b = P32(pm + PM_BASE), v = P16(pm + PM_VERSION), h = v == 2 ? b : v == 4 ? tb_recover(b) : 0;
	if (h) tb_disposehandle(h);
	P32(pm + PM_BASE) = 0;
}
static void port_free(struct qport *p)
{
	if (!p) return;
	qports[P32(p->tok + 12)] = NULL;
	if (curport == p->tok) curport = 0;
	pixels_free(P32(p->pix));
	tb_disposehandle(P32(P32(p->pix) + PM_TABLE));
	tb_disposehandle(p->pix);
	tb_disposehandle(p->clip);
	tb_disposehandle(p->vis);
	P32(p->tok + 8) = 0;
	gfree(p->tok);
	free(p);
}
static void port_shape(struct qport *p, struct qrect q, uint32_t fmt, g32 base, int row)
{
	int w = MAX(q.right - q.left, 1), h = MAX(q.bottom - q.top, 1), d = depth_of(fmt);
	if (!row) row = ((w * d + 7) / 8 + 15) & ~15;
	g32 pm = P32(p->pix);
	int own = !base;
	if (own) {
		pixels_free(pm);
		base = tb_newhandle((uint32_t)(row * h) + 16);
		if (!p->world) base = P32(base);	// a window's pixels stay locked
	}
	P16(pm + PM_ROW) = (uint16_t)(0x8000 | (row & 0x3fff));
	wr(pm + PM_BOUNDS, q);
	pm_format(pm, fmt);
	P32(pm + PM_BASE) = base;
	P16(pm + PM_VERSION) = own ? p->world ? 2 : 4 : 0;	// 0: memory the caller keeps
	if (d <= 8) { tb_disposehandle(P32(pm + PM_TABLE)); P32(pm + PM_TABLE) = ctab(fmt == 40 ? 40 : d); }
	p->rect = q;
	rgn_rect(p->vis, q);
}
static struct qport *screen_port(void)		// what draws before any port is set
{
	static struct qport *s;
	if (!s) { s = port_new(); port_shape(s, (struct qrect){ 0, 0, 16, 16 }, 'BGRA', 0, 0); }
	return s;
}
static struct qport *cur(void)
{
	struct qport *p = port(curport);
	if (!p) { p = screen_port(); curport = p->tok; }
	return p;
}
// (GWorldPtr *, depth or format, bounds, CTable, GDevice, flags)
static void t_NewGWorld(uint32_t *args, struct hres *r)
{
	uint32_t f = A(1);
	if ((f & 0xffff0000) == 0) f = f & 0xffff;
	struct qrect q = rd(A(2));
	if (empty(q)) { P32(A(0)) = 0; RET(qderr = -50); return; }
	struct qport *p = port_new();
	if (!p) { P32(A(0)) = 0; RET(qderr = -108); return; }
	p->world = 1;
	port_shape(p, q, f, 0, 0);
	if (A(3) && depth_of(f) <= 8) {
		g32 t = P32(P32(p->pix) + PM_TABLE);
		if (!tb_sethandlesize(t, tb_handlesize(A(3)))) memcpy(G2H(P32(t)), G2H(P32(A(3))), tb_handlesize(A(3)));
	}
	P32(A(0)) = p->tok;
	RET(qderr = 0);
}
static void t_NewGWorldFromPtr(uint32_t *args, struct hres *r)
{
	// (GWorldPtr *, format, bounds, CTable, GDevice, flags, buffer, rowBytes)
	struct qport *p = port_new();
	if (!p) { P32(A(0)) = 0; RET(qderr = -108); return; }
	p->world = 1;
	port_shape(p, rd(A(2)), A(1), A(6), (int)A(7));
	P32(A(0)) = p->tok;
	RET(qderr = 0);
}
static void t_UpdateGWorld(uint32_t *args, struct hres *r)
{
	struct qport *p = port(P32(A(0)));
	if (!p) { t_NewGWorld(args, r); return; }
	port_shape(p, rd(A(2)), A(1), 0, 0);
	RET(1 << 16);				// the pixels moved
}
static void t_DisposeGWorld(uint32_t *args, struct hres *r) { (void)r; port_free(port(A(0))); }
static void t_GetGWorld(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	main_device();
	if (A(0)) P32(A(0)) = p->tok;
	if (A(1)) P32(A(1)) = thedev;
}
static void t_SetGWorld(uint32_t *args, struct hres *r) { (void)r; if (port(A(0))) curport = A(0); if (A(1)) thedev = A(1); }
static void t_GetPort(uint32_t *args, struct hres *r) { (void)r; P32(A(0)) = cur()->tok; }
static void t_SetPort(uint32_t *args, struct hres *r) { (void)r; if (port(A(0))) curport = A(0); }
static void t_QDSwapPort(uint32_t *args, struct hres *r)
{
	g32 old = cur()->tok;
	if (A(1)) P32(A(1)) = old;
	if (port(A(0))) curport = A(0);
	RET(old != curport);
}
static void t_GetGWorldPixMap(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? p->pix : 0); }
static void t_GetGWorldDevice(uint32_t *args, struct hres *r) { (void)args; RET(main_device()); }
static void t_CreateNewPort(uint32_t *args, struct hres *r)
{
	(void)args;
	struct qport *p = port_new();
	port_shape(p, (struct qrect){ 0, 0, 16, 16 }, 'BGRA', 0, 0);
	RET(p->tok);
}
static void t_IsValidPort(uint32_t *args, struct hres *r) { RET(port(A(0)) != NULL); }
static void t_GetPortBounds(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); wr(A(1), p ? p->rect : (struct qrect){0}); RET(A(1)); }
static void t_SetPortBounds(uint32_t *args, struct hres *r) { (void)r; struct qport *p = port(A(0)); if (p) p->rect = rd(A(1)); }
static void t_GetPortPixMap(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? p->pix : 0); }
static void t_SetPortPix(uint32_t *args, struct hres *r) { (void)r; struct qport *p = cur(); p->pix = A(0); P32(p->tok) = A(0); }
static void t_GetPixMap(uint32_t *args, struct hres *r) { RET(A(0)); }
static g32 pmap(g32 h) { return h ? P32(h) : 0; }
static void t_GetPixBaseAddr(uint32_t *args, struct hres *r) { g32 pm = pmap(A(0)); RET(pm ? pm_base(pm) : 0); }
static void t_LockPixels(uint32_t *args, struct hres *r)
{
	g32 pm = pmap(A(0)), b = pm ? pm_base(pm) : 0;
	if (b && P16(pm + PM_VERSION) == 2) { P32(pm + PM_BASE) = b; P16(pm + PM_VERSION) = 4; }
	RET(b != 0);
}
static void t_UnlockPixels(uint32_t *args, struct hres *r)
{
	(void)r;
	g32 pm = pmap(A(0)), h = pm && P16(pm + PM_VERSION) == 4 ? tb_recover(P32(pm + PM_BASE)) : 0;
	if (h) { P32(pm + PM_BASE) = h; P16(pm + PM_VERSION) = 2; }
}
static void t_GetPixRowBytes(uint32_t *args, struct hres *r) { g32 pm = pmap(A(0)); RET(pm ? P16(pm + PM_ROW) & 0x3fff : 0); }
static void t_GetPixDepth(uint32_t *args, struct hres *r) { g32 pm = pmap(A(0)); RET(pm ? P16(pm + PM_SIZE) : 0); }
static void t_GetPixBounds(uint32_t *args, struct hres *r) { g32 pm = pmap(A(0)); if (pm) wr(A(1), rd(pm + PM_BOUNDS)); RET(A(1)); }
static void t_yes(uint32_t *args, struct hres *r) { (void)args; RET(1); }
static void t_no(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static g32 copy_or_new(g32 src, g32 dst) { if (dst) rgn_copy(src, dst); return dst; }
static void t_GetPortVisibleRegion(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? copy_or_new(p->vis, A(1)) : 0); }
static void t_SetPortVisibleRegion(uint32_t *args, struct hres *r) { (void)r; struct qport *p = port(A(0)); if (p) rgn_copy(A(1), p->vis); }
static void t_GetPortClipRegion(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? copy_or_new(p->clip, A(1)) : 0); }
static void t_SetPortClipRegion(uint32_t *args, struct hres *r) { (void)r; struct qport *p = port(A(0)); if (p) rgn_copy(A(1), p->clip); }
static void t_GetClip(uint32_t *args, struct hres *r) { (void)r; rgn_copy(cur()->clip, A(0)); }
static void t_SetClip(uint32_t *args, struct hres *r) { (void)r; rgn_copy(A(0), cur()->clip); }
static void t_ClipRect(uint32_t *args, struct hres *r) { (void)r; rgn_rect(cur()->clip, rd(A(0))); }
static void t_SetOrigin(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	int16_t dh = (int16_t)A(0) - p->rect.left, dv = (int16_t)A(1) - p->rect.top;
	struct qrect b = rd(P32(p->pix) + PM_BOUNDS);
	b.left += dh; b.right += dh; b.top += dv; b.bottom += dv;
	wr(P32(p->pix) + PM_BOUNDS, b);
	p->rect.left += dh; p->rect.right += dh; p->rect.top += dv; p->rect.bottom += dv;
	rgn_rect(p->vis, p->rect);
}
static void t_GetPortGrafProcs(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? p->procs : 0); }
static void t_SetPortGrafProcs(uint32_t *args, struct hres *r) { (void)r; struct qport *p = port(A(0)); if (p) p->procs = A(1); }

// colours and pen
static void col_get(const uint16_t *c, g32 a) { if (a) memcpy(G2H(a), c, 6); }
static void t_RGBForeColor(uint32_t *args, struct hres *r) { (void)r; memcpy(cur()->fore, G2H(A(0)), 6); }
static void t_RGBBackColor(uint32_t *args, struct hres *r) { (void)r; memcpy(cur()->back, G2H(A(0)), 6); }
static void t_OpColor(uint32_t *args, struct hres *r) { (void)r; memcpy(cur()->op, G2H(A(0)), 6); }
static void old_colour(uint16_t *c, uint32_t v)
{
	static const struct { uint16_t v, r, g, b; } t[] = { { 33, 0, 0, 0 }, { 30, 65535, 65535, 65535 }, { 205, 0xdd6b, 0x08c2, 0x06a2 },
		{ 341, 0, 0x8000, 0x11b0 }, { 409, 0, 0, 0xd400 }, { 273, 0x0241, 0xab54, 0xeaff }, { 137, 0xf2d7, 0x0856, 0x84ec }, { 69, 0xfc00, 0xf37d, 0x052f } };
	for (int i = 0; i < 8; i++) if (t[i].v == v) { c[0] = t[i].r; c[1] = t[i].g; c[2] = t[i].b; }
}
static void t_ForeColor(uint32_t *args, struct hres *r) { (void)r; old_colour(cur()->fore, A(0)); }
static void t_BackColor(uint32_t *args, struct hres *r) { (void)r; old_colour(cur()->back, A(0)); }
static void t_GetForeColor(uint32_t *args, struct hres *r) { (void)r; col_get(cur()->fore, A(0)); }
static void t_GetBackColor(uint32_t *args, struct hres *r) { (void)r; col_get(cur()->back, A(0)); }
static void t_GetPortForeColor(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) col_get(p->fore, A(1)); RET(A(1)); }
static void t_GetPortBackColor(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) col_get(p->back, A(1)); RET(A(1)); }
static void t_GetPortOpColor(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) col_get(p->op, A(1)); RET(A(1)); }
static void t_GetPortHiliteColor(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) col_get(p->hil, A(1)); RET(A(1)); }
static void t_PenNormal(uint32_t *args, struct hres *r) { (void)args; (void)r; struct qport *p = cur(); p->penw = p->pent = 1; p->penmode = 8; }
static void t_PenSize(uint32_t *args, struct hres *r) { (void)r; struct qport *p = cur(); p->penw = (int16_t)A(0); p->pent = (int16_t)A(1); }
static void t_PenMode(uint32_t *args, struct hres *r) { (void)r; cur()->penmode = (int16_t)A(0); }
static void t_GetPenState(uint32_t *args, struct hres *r)	// {Point, Point size, mode, 8-byte pattern}
{
	(void)r;
	struct qport *p = cur();
	int16_t v[5] = { p->penv, p->penh, p->pent, p->penw, p->penmode };
	memcpy(G2H(A(0)), v, 10);
	memset((char *)G2H(A(0)) + 10, 0xff, 8);
}
static void t_SetPenState(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	int16_t v[5];
	memcpy(v, G2H(A(0)), 10);
	p->penv = v[0]; p->penh = v[1]; p->pent = v[2]; p->penw = v[3]; p->penmode = v[4];
}
static void t_MoveTo(uint32_t *args, struct hres *r) { (void)r; struct qport *p = cur(); p->penh = (int16_t)A(0); p->penv = (int16_t)A(1); }
static void t_Move(uint32_t *args, struct hres *r) { (void)r; struct qport *p = cur(); p->penh += (int16_t)A(0); p->penv += (int16_t)A(1); }
static void t_TextFont(uint32_t *args, struct hres *r) { (void)r; cur()->font = (int16_t)A(0); }
static void t_TextFace(uint32_t *args, struct hres *r) { (void)r; cur()->face = (int16_t)A(0); }
static void t_TextMode(uint32_t *args, struct hres *r) { (void)r; cur()->mode = (int16_t)A(0); }
static void t_TextSize(uint32_t *args, struct hres *r) { (void)r; cur()->size = (int16_t)A(0); }
#define PORTGET(fn, field) static void fn(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); RET(p ? p->field : 0); }
PORTGET(t_GetPortTextFont, font) PORTGET(t_GetPortTextFace, face) PORTGET(t_GetPortTextMode, mode) PORTGET(t_GetPortTextSize, size)

// ---- pixels -------------------------------------------------------------------------------------
struct bits { uint8_t *base; int row, depth; uint32_t fmt; struct qrect b; const uint8_t *tab; int ntab; };
static int bits_of(g32 bm, struct bits *o)
{
	if (!bm) return 0;
	if ((P16(bm + 4) & 0xc000) == 0xc000) bm = P32(P32(bm));		// a port: its pixel map
	memset(o, 0, sizeof *o);
	uint16_t rb = P16(bm + PM_ROW);
	g32 base = rb & 0x8000 ? pm_base(bm) : P32(bm);
	if (!base) return 0;
	o->base = G2H(base);
	o->row = rb & 0x3fff;
	o->b = rd(bm + PM_BOUNDS);
	o->depth = 1;
	o->fmt = 1;
	if (rb & 0x8000) {
		o->depth = P16(bm + PM_SIZE);
		o->fmt = P32(bm + PM_FORMAT);
		g32 t = P32(bm + PM_TABLE);
		if (o->depth <= 8 && t && P32(t)) { o->tab = G2H(P32(t)); o->ntab = P16(P32(t) + 6) + 1; }
	}
	return o->row > 0;
}
static uint32_t get(const struct bits *b, const uint8_t *row, int x)	// 0xAARRGGBB
{
	const uint8_t *p = row + x * b->depth / 8;
	switch (b->depth) {
	case 32:
		if (b->fmt == 'BGRA') return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0];
		if (b->fmt == 'RGBA') return (uint32_t)p[3] << 24 | (uint32_t)p[0] << 16 | (uint32_t)p[1] << 8 | p[2];
		if (b->fmt == 'ABGR') return (uint32_t)p[0] << 24 | (uint32_t)p[3] << 16 | (uint32_t)p[2] << 8 | p[1];
		return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
	case 24: return b->fmt == '24BG' ? 0xff000000u | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0] : 0xff000000u | (uint32_t)p[0] << 16 | (uint32_t)p[1] << 8 | p[2];
	case 16: {
		uint32_t v = b->fmt == 'L555' ? p[0] | (uint32_t)p[1] << 8 : (uint32_t)p[0] << 8 | p[1];
		return 0xff000000u | (v >> 10 & 31) * 255 / 31 << 16 | (v >> 5 & 31) * 255 / 31 << 8 | (v & 31) * 255 / 31;
	}
	default: {
		int i = *p >> (8 - b->depth - (x * b->depth & 7)) & ((1 << b->depth) - 1);
		if (!b->tab || i >= b->ntab) { uint32_t g = b->depth == 1 ? (i ? 0 : 255) : (uint32_t)(255 - i * 255 / ((1 << b->depth) - 1)); return 0xff000000u | g * 0x10101; }
		const uint16_t *c = (const uint16_t *)(b->tab + 10 + 8 * i);
		return 0xff000000u | (uint32_t)(c[0] >> 8) << 16 | (uint32_t)(c[1] >> 8) << 8 | c[2] >> 8;
	}
	}
}
static int nearest(const struct bits *b, uint32_t v)
{
	int n = b->tab ? b->ntab : 1 << b->depth, best = 0;
	int64_t bd = INT64_MAX;
	for (int i = 0; i < n; i++) {
		uint32_t c;
		if (b->tab) { const uint16_t *q = (const uint16_t *)(b->tab + 10 + 8 * i); c = (uint32_t)(q[0] >> 8) << 16 | (uint32_t)(q[1] >> 8) << 8 | q[2] >> 8; }
		else c = (uint32_t)(255 - i * 255 / (n - 1)) * 0x10101;
		int dr = (int)(c >> 16 & 255) - (int)(v >> 16 & 255), dg = (int)(c >> 8 & 255) - (int)(v >> 8 & 255), db = (int)(c & 255) - (int)(v & 255);
		int64_t d = dr * dr + dg * dg + db * db;
		if (d < bd) { bd = d; best = i; }
	}
	return best;
}
static void put(const struct bits *b, uint8_t *row, int x, uint32_t v)
{
	uint8_t *p = row + x * b->depth / 8, a = v >> 24, R = v >> 16 & 255, Gr = v >> 8 & 255, B = v & 255;
	switch (b->depth) {
	case 32:
		if (b->fmt == 'BGRA') { p[0] = B; p[1] = Gr; p[2] = R; p[3] = a; }
		else if (b->fmt == 'RGBA') { p[0] = R; p[1] = Gr; p[2] = B; p[3] = a; }
		else if (b->fmt == 'ABGR') { p[0] = a; p[1] = B; p[2] = Gr; p[3] = R; }
		else { p[0] = a; p[1] = R; p[2] = Gr; p[3] = B; }
		break;
	case 24: if (b->fmt == '24BG') { p[0] = B; p[1] = Gr; p[2] = R; } else { p[0] = R; p[1] = Gr; p[2] = B; } break;
	case 16: {
		uint32_t w = (uint32_t)(R >> 3) << 10 | (uint32_t)(Gr >> 3) << 5 | B >> 3;
		if (b->fmt == 'L555') { p[0] = (uint8_t)w; p[1] = (uint8_t)(w >> 8); } else { p[0] = (uint8_t)(w >> 8); p[1] = (uint8_t)w; }
		break;
	}
	default: {
		int sh = 8 - b->depth - (x * b->depth & 7), m = (1 << b->depth) - 1;
		*p = (uint8_t)((*p & ~(m << sh)) | nearest(b, v) << sh);
	}
	}
}
static uint32_t rgb8(const uint16_t *c) { return 0xff000000u | (uint32_t)(c[0] >> 8) << 16 | (uint32_t)(c[1] >> 8) << 8 | c[2] >> 8; }

// where the current port may be drawn: visible and clip regions, plus mask
static void touched(g32 bm) { struct qport *p = port(bm); if (p) p->gen++; }
static void copy_bits(g32 sbm, g32 dbm, struct qrect sr, struct qrect dr, int mode, g32 mask)
{
	struct bits s, d;
	if (!bits_of(sbm, &s) || !bits_of(dbm, &d)) return;
	int sw = sr.right - sr.left, sh = sr.bottom - sr.top, dw = dr.right - dr.left, dh = dr.bottom - dr.top;
	if (sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0) return;
	struct qrect c = sect(dr, d.b);
	struct qport *p = port(curport);
	g32 clip[3] = { mask, 0, 0 };
	if (p && (dbm == p->tok || dbm == P32(p->pix))) { clip[1] = p->clip; clip[2] = p->vis; }
	int complex = 0;
	for (int i = 0; i < 3; i++) if (clip[i]) { c = sect(c, rgn_box(clip[i])); complex |= !rgn_is_rect(clip[i]); }
	if (empty(c)) return;
	int same = s.depth == d.depth && s.fmt == d.fmt && s.depth >= 16 && sw == dw && sh == dh && !complex && (mode & 63) == 0;
	uint32_t key = p ? rgb8(p->back) & 0xffffff : 0xffffff;
	int trans = (mode & 63) == 36;
	uint32_t *line = same ? NULL : malloc((size_t)(c.right - c.left) * 4);
	int up = s.base == d.base && dr.top > sr.top;		// an overlapping scroll down
	for (int k = 0; k < c.bottom - c.top; k++) {
		int y = up ? c.bottom - 1 - k : c.top + k;
		int sy = sr.top + (int)((int64_t)(y - dr.top) * sh / dh);
		if (sy < s.b.top || sy >= s.b.bottom) continue;
		uint8_t *drow = d.base + (size_t)(y - d.b.top) * d.row;
		const uint8_t *srow = s.base + (size_t)(sy - s.b.top) * s.row;
		if (same) {
			int x0 = c.left, x1 = c.right, sx = sr.left + (x0 - dr.left);
			if (sx < s.b.left) { x0 += s.b.left - sx; sx = s.b.left; }
			if (sx + x1 - x0 > s.b.right) x1 = x0 + s.b.right - sx;
			if (x1 > x0) memmove(drow + (x0 - d.b.left) * d.depth / 8, srow + (sx - s.b.left) * s.depth / 8, (size_t)(x1 - x0) * d.depth / 8);
			continue;
		}
		for (int x = c.left; x < c.right; x++) {
			int sx = sr.left + (int)((int64_t)(x - dr.left) * sw / dw);
			line[x - c.left] = sx >= s.b.left && sx < s.b.right ? get(&s, srow, sx - s.b.left) : 0;
		}
		for (int x = c.left; x < c.right; x++) {
			uint32_t v = line[x - c.left];
			if (trans && (v & 0xffffff) == key) continue;
			if (complex) {
				int out = 0;
				for (int i = 0; i < 3 && !out; i++) out = clip[i] && !rgn_is_rect(clip[i]) && !rgn_has(clip[i], (int16_t)y, (int16_t)x);
				if (out) continue;
			}
			put(&d, drow, x - d.b.left, v);
		}
	}
	free(line);
	touched(dbm);
}
static void t_CopyBits(uint32_t *args, struct hres *r) { (void)r; copy_bits(A(0), A(1), rd(A(2)), rd(A(3)), (int)(A(4) & 0xffff), A(5)); }
// (src, srcRect, dstRect, mode, mask): onto the current port
static void t_StdBits(uint32_t *args, struct hres *r) { (void)r; copy_bits(A(0), cur()->tok, rd(A(1)), rd(A(2)), (int)(A(3) & 0xffff), A(4)); }

static void fill(struct qrect q, g32 rgn, const uint16_t *colour)
{
	struct qport *p = cur();
	struct bits d;
	if (!bits_of(p->tok, &d)) return;
	q = sect(sect(sect(q, d.b), rgn_box(p->clip)), rgn_box(p->vis));
	if (rgn) q = sect(q, rgn_box(rgn));
	if (empty(q)) return;
	int complex = (rgn && !rgn_is_rect(rgn)) || !rgn_is_rect(p->clip) || !rgn_is_rect(p->vis);
	uint32_t v = rgb8(colour);
	for (int y = q.top; y < q.bottom; y++) {
		uint8_t *row = d.base + (size_t)(y - d.b.top) * d.row;
		for (int x = q.left; x < q.right; x++) {
			if (complex && ((rgn && !rgn_has(rgn, (int16_t)y, (int16_t)x)) || !rgn_has(p->clip, (int16_t)y, (int16_t)x) || !rgn_has(p->vis, (int16_t)y, (int16_t)x))) continue;
			put(&d, row, x - d.b.left, v);
		}
	}
	p->gen++;
}
static void t_PaintRect(uint32_t *args, struct hres *r) { (void)r; fill(rd(A(0)), 0, cur()->fore); }
static void t_EraseRect(uint32_t *args, struct hres *r) { (void)r; fill(rd(A(0)), 0, cur()->back); }
static void t_PaintRgn(uint32_t *args, struct hres *r) { (void)r; fill(rgn_box(A(0)), A(0), cur()->fore); }
static void t_EraseRgn(uint32_t *args, struct hres *r) { (void)r; fill(rgn_box(A(0)), A(0), cur()->back); }
static void t_FrameRect(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qrect q = rd(A(0));
	struct qport *p = cur();
	fill((struct qrect){ q.top, q.left, (int16_t)(q.top + p->pent), q.right }, 0, p->fore);
	fill((struct qrect){ (int16_t)(q.bottom - p->pent), q.left, q.bottom, q.right }, 0, p->fore);
	fill((struct qrect){ q.top, q.left, q.bottom, (int16_t)(q.left + p->penw) }, 0, p->fore);
	fill((struct qrect){ q.top, (int16_t)(q.right - p->penw), q.bottom, q.right }, 0, p->fore);
}
static void t_LineTo(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	int x0 = p->penh, y0 = p->penv, x1 = (int16_t)A(0), y1 = (int16_t)A(1), n = MAX(abs(x1 - x0), abs(y1 - y0));
	for (int i = 0; i <= n; i++) {
		int16_t x = (int16_t)(x0 + (n ? (x1 - x0) * i / n : 0)), y = (int16_t)(y0 + (n ? (y1 - y0) * i / n : 0));
		fill((struct qrect){ y, x, (int16_t)(y + p->pent), (int16_t)(x + p->penw) }, 0, p->fore);
	}
	p->penh = (int16_t)x1;
	p->penv = (int16_t)y1;
}
// Text: (bytes, first, count), Mac Roman, in the port's font, size and face
static CTLineRef text_line(uint32_t *args)
{
	struct qport *p = cur();
	NSString *t = [[NSString alloc] initWithBytes:(char *)G2H(A(0)) + (int16_t)A(1) length:(NSUInteger)MAX((int16_t)A(2), 0) encoding:NSMacOSRomanStringEncoding];
	NSString *name = p->font == 0 ? @"Lucida Grande" : p->font == 4 ? @"Monaco" : p->font == 20 ? @"Times" : p->font == 21 ? @"Helvetica" : p->font == 22 ? @"Courier" : @"Geneva";
	CTFontRef f = CTFontCreateWithName((CFStringRef)name, p->size > 0 ? p->size : 12, NULL);
	CTFontSymbolicTraits tr = (p->face & 1 ? kCTFontBoldTrait : 0) | (p->face & 2 ? kCTFontItalicTrait : 0);
	CTFontRef g = tr ? CTFontCreateCopyWithSymbolicTraits(f, 0, NULL, tr, tr) : NULL;
	NSAttributedString *a = [[NSAttributedString alloc] initWithString:t attributes:@{ (id)kCTFontAttributeName: (id)(g ? g : f), (id)kCTForegroundColorFromContextAttributeName: @YES }];
	CTLineRef l = CTLineCreateWithAttributedString((CFAttributedStringRef)a);
	[a release];
	[t release];
	if (g) CFRelease(g);
	CFRelease(f);
	return l;
}
static void t_TextWidth(uint32_t *args, struct hres *r)
{
	CTLineRef l = text_line(args);
	int w = (int)lround(CTLineGetTypographicBounds(l, NULL, NULL, NULL));
	CFRelease(l);
	RET(w);
}
static void t_DrawText(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	CTLineRef l = text_line(args);
	CGFloat up, down;
	int adv = (int)lround(CTLineGetTypographicBounds(l, &up, &down, NULL)), pad = 4;
	int w = adv + 2 * pad, asc = (int)ceil(up) + pad, h = asc + (int)ceil(down) + pad;
	struct bits d;
	struct qrect q = { (int16_t)(p->penv - asc), (int16_t)(p->penh - pad), (int16_t)(p->penv - asc + h), (int16_t)(p->penh - pad + w) }, in;
	uint8_t *m = calloc((size_t)w, (size_t)h);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
	CGContextRef c = CGBitmapContextCreate(m, (size_t)w, (size_t)h, 8, (size_t)w, cs, (CGBitmapInfo)kCGImageAlphaNone);
	CGColorSpaceRelease(cs);
	if (c && bits_of(p->tok, &d)) {
		CGContextSetGrayFillColor(c, 1, 1);
		CGContextSetTextPosition(c, pad, h - asc);
		CTLineDraw(l, c);
		CGContextFlush(c);
		in = sect(sect(sect(q, d.b), rgn_box(p->clip)), rgn_box(p->vis));
		uint32_t f = rgb8(p->fore);
		for (int y = in.top; y < in.bottom; y++) {
			uint8_t *row = d.base + (size_t)(y - d.b.top) * d.row;
			for (int x = in.left; x < in.right; x++) {
				uint32_t k = m[(size_t)(y - q.top) * w + (x - q.left)], o, v = 0xff000000u;
				if (!k || !rgn_has(p->clip, (int16_t)y, (int16_t)x) || !rgn_has(p->vis, (int16_t)y, (int16_t)x)) continue;
				o = get(&d, row, x - d.b.left);
				for (int s = 0; s < 24; s += 8) v |= ((f >> s & 255) * k + (o >> s & 255) * (255 - k)) / 255 << s;
				put(&d, row, x - d.b.left, v);
			}
		}
		p->gen++;
	}
	if (c) CGContextRelease(c);
	free(m);
	CFRelease(l);
	p->penh += (int16_t)adv;
}
static void t_Color2Index(uint32_t *args, struct hres *r) { uint16_t c[3]; memcpy(c, G2H(A(0)), 6); RET(rgb8(c) & 0xffffff); }
static void t_Index2Color(uint32_t *args, struct hres *r)
{
	(void)r;
	uint16_t c[3] = { (uint16_t)((A(0) >> 16 & 255) * 257), (uint16_t)((A(0) >> 8 & 255) * 257), (uint16_t)((A(0) & 255) * 257) };
	memcpy(G2H(A(1)), c, 6);
}
static void t_QDError(uint32_t *args, struct hres *r) { (void)args; RET(qderr); qderr = 0; }
static void t_SetQDError(uint32_t *args, struct hres *r) { (void)r; qderr = (int16_t)A(0); }
static void t_point(uint32_t *args, struct hres *r) { (void)args; (void)r; }	// a port's local and global points are the same

// the pixels of a port, for the view that shows it (movieview.m)
uint32_t tb_port_make(int w, int h)
{
	struct qport *p = port_new();
	port_shape(p, (struct qrect){ 0, 0, (int16_t)h, (int16_t)w }, 'BGRA', 0, 0);
	return p->tok;
}
void tb_port_resize(g32 tok, int w, int h)
{
	struct qport *p = port(tok);
	if (p && (p->rect.right != w || p->rect.bottom != h)) port_shape(p, (struct qrect){ 0, 0, (int16_t)h, (int16_t)w }, 'BGRA', 0, 0);
}
uint32_t tb_port_gen(g32 tok) { struct qport *p = port(tok); return p ? p->gen : 0; }
void tb_port_region(g32 tok, g32 rgn) { struct qport *p = port(tok); if (p) rgn_rect(rgn, p->rect); }
void tb_port_free(g32 tok) { port_free(port(tok)); }
void tb_set_port(g32 tok) { if (port(tok)) curport = tok; }

// the mouse, for controls that follow it themselves while a view waits
static NSView *mouse_view;
void tb_mouse_in(NSView *v, g32 tok) { mouse_view = v; if (v) tb_set_port(tok); }
static int button(void) { return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft); }
static void t_GetMouse(uint32_t *args, struct hres *r)
{
	(void)r;
	NSPoint p = { 0, 0 };
	if (mouse_view) {
		p = [mouse_view convertPoint:[mouse_view.window convertPointFromScreen:NSEvent.mouseLocation] fromView:nil];
		p.y = NSHeight(mouse_view.bounds) - p.y;
	}
	P16(A(0)) = (uint16_t)(int16_t)p.y;
	P16(A(0) + 2) = (uint16_t)(int16_t)p.x;
}
static void t_StillDown(uint32_t *args, struct hres *r)
{
	(void)args;
	[mouse_view displayIfNeeded];
	usleep(4000);				// the callers spin on this
	RET(button());
}

CGImageRef tb_port_image(g32 tok)
{
	struct qport *p = port(tok);
	struct bits b;
	if (!p || !bits_of(tok, &b)) return NULL;
	int w = b.b.right - b.b.left, h = b.b.bottom - b.b.top;
	CFDataRef d = CFDataCreate(NULL, b.base, (CFIndex)b.row * h);
	CGDataProviderRef dp = CGDataProviderCreateWithCFData(d);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGImageRef im = CGImageCreate((size_t)w, (size_t)h, 8, 32, (size_t)b.row, cs, kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst, dp, NULL, false, kCGRenderingIntentDefault);
	CGColorSpaceRelease(cs);
	CGDataProviderRelease(dp);
	CFRelease(d);
	return im;
}

static void t_NewPixPat(uint32_t *args, struct hres *r) { (void)args; g32 h = tb_newhandle(28); P32(P32(h) + 2) = pm_new(); P32(P32(h) + 6) = tb_newhandle(0); memset(G2H(P32(h) + 20), 0xff, 8); RET(h); }
static void t_DisposePixPat(uint32_t *args, struct hres *r)
{
	(void)r;
	if (!A(0) || !P32(A(0))) return;
	tb_disposehandle(P32(P32(P32(A(0)) + 2)) ? P32(P32(P32(P32(A(0)) + 2)) + PM_TABLE) : 0);
	tb_disposehandle(P32(P32(A(0)) + 2));
	tb_disposehandle(P32(P32(A(0)) + 6));
	tb_disposehandle(A(0));
}
static void t_GetPortPixPat(uint32_t *args, struct hres *r) { RET(A(1)); }
static void t_GetPortPenLocation(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) { P16(A(1)) = (uint16_t)p->penv; P16(A(1) + 2) = (uint16_t)p->penh; } RET(A(1)); }
static void t_GetPortPenSize(uint32_t *args, struct hres *r) { struct qport *p = port(A(0)); if (p) { P16(A(1)) = (uint16_t)p->pent; P16(A(1) + 2) = (uint16_t)p->penw; } RET(A(1)); }
static void t_CopyDeepMask(uint32_t *args, struct hres *r) { (void)r; copy_bits(A(0), A(2), rd(A(3)), rd(A(5)), (int)(A(6) & 0xffff), A(7)); }
static void t_ScreenBits(uint32_t *args, struct hres *r) { P32(A(0)) = 0; P16(A(0) + 4) = 0; wr(A(0) + 6, rd(P32(main_device()) + 34)); RET(A(0)); }
static void t_GetGrayRgn(uint32_t *args, struct hres *r) { (void)args; static g32 g; if (!g) { g = rgn_new(); rgn_rect(g, rd(P32(main_device()) + 34)); } RET(g); }

static void t_TrimRect(uint32_t *args, struct hres *r)	// the box of what the region leaves of the rectangle; true if nothing
{
	g32 t = rgn_new();
	rgn_rect(t, rd(A(0)));
	rgn_op(t, A(1), t, OP_DIFF);
	struct qrect q = rgn_box(t);
	wr(A(0), q);
	tb_disposehandle(t);
	RET(empty(q));
}

static void t_PortSize(uint32_t *args, struct hres *r)
{
	(void)r;
	struct qport *p = cur();
	p->rect.right = (int16_t)(p->rect.left + (int16_t)A(0));
	p->rect.bottom = (int16_t)(p->rect.top + (int16_t)A(1));
}
static void t_GetKeys(uint32_t *args, struct hres *r)	// a bit for each key held down
{
	(void)r;
	memset(G2H(A(0)), 0, 16);
	for (int k = 0; k < 128; k++)
		if (CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, (CGKeyCode)k)) P8(A(0) + (uint32_t)k / 8) |= (uint8_t)(1 << (k & 7));
}
// ---- pictures ----------------------------------------------------------------------------------
// A PICT is a list of drawing steps, big-endian even on Intel. The ones in
// QuickTime's resources hold pixel images, so only those steps draw; the reader
// skips the simple ones and stops at a step it does not know.
struct pict { const uint8_t *p, *end; };
static uint32_t be(struct pict *s, int n)
{
	uint32_t v = 0;
	while (n--) v = v << 8 | (s->p < s->end ? *s->p++ : 0);
	return v;
}
static struct qrect be_rect(struct pict *s)
{
	struct qrect q;
	q.top = (int16_t)be(s, 2); q.left = (int16_t)be(s, 2); q.bottom = (int16_t)be(s, 2); q.right = (int16_t)be(s, 2);
	return q;
}
static void unpack(struct pict *s, uint8_t *out, int want, int count, int unit)	// PackBits; count bytes of input
{
	const uint8_t *stop = MIN(s->p + count, s->end);
	uint8_t *o = out, *oe = out + want;
	while (s->p < stop) {
		int c = (int8_t)*s->p++;
		if (c == -128) continue;
		if (c >= 0) {
			int n = (c + 1) * unit;
			if (n > stop - s->p) n = (int)(stop - s->p);
			memcpy(o, s->p, (size_t)MIN(n, (int)(oe - o)));
			s->p += n;
			o += MIN(n, (int)(oe - o));
		} else {
			for (int i = 0; i < 1 - c; i++)
				for (int k = 0; k < unit && o < oe && s->p + k < stop; k++) *o++ = s->p[k];
			s->p = MIN(s->p + unit, stop);
		}
	}
	s->p = stop;
}
static int map1(int v, int a, int b, int c, int d) { return b == a ? c : c + (int)((int64_t)(v - a) * (d - c) / (b - a)); }
static int pict_bits(struct pict *s, int op, struct qrect frame, struct qrect to)
{
	int direct = op == 0x9a || op == 0x9b;
	if (direct) be(s, 4);
	uint32_t row = be(s, 2);
	int pixmap = row >> 15;
	row &= 0x3fff;
	struct qrect b = be_rect(s);
	int pack = 0, depth = 1, cmp = 1;
	uint32_t pal[256] = { 0xffffffff, 0xff000000 };
	if (pixmap) {
		be(s, 2);
		pack = (int)be(s, 2);
		be(s, 4); be(s, 4); be(s, 4); be(s, 2);
		depth = (int)be(s, 2);
		cmp = (int)be(s, 2);
		be(s, 2); be(s, 4); be(s, 4); be(s, 4);
		if (!direct) {
			be(s, 4);
			int flags = (int)be(s, 2), n = (int)be(s, 2) + 1;
			for (int i = 0; i < n && i < 65536 && s->p < s->end; i++) {
				uint32_t v = be(s, 2), rr = be(s, 2) >> 8, g = be(s, 2) >> 8, bb = be(s, 2) >> 8;
				pal[(flags & 0x8000 ? (uint32_t)i : v) & 255] = 0xff000000 | rr << 16 | g << 8 | bb;
			}
		}
	}
	struct qrect sr = be_rect(s), dr = be_rect(s);
	int mode = (int)be(s, 2), w = b.right - b.left, h = b.bottom - b.top;
	if (op & 1) { uint32_t n = be(s, 2); s->p += MIN((ptrdiff_t)(n >= 2 ? n - 2 : 0), s->end - s->p); }
	if (w <= 0 || h <= 0 || (direct ? depth != 16 && depth != 32 : depth > 8) || !row) return 0;
	g32 buf = gcalloc((uint32_t)w * (uint32_t)h, 4);
	uint8_t *line = calloc(1, row + (size_t)w * 4 + 16);
	for (int y = 0; y < h && s->p < s->end; y++) {
		uint32_t *out = (uint32_t *)G2H(buf) + y * w;
		int planes = direct && depth == 32 && (pack == 0 || pack == 4), want = planes ? w * cmp : (int)row;
		int raw = row < 8 || op == 0x90 || op == 0x91 || pack == 1 || pack == 2;
		if (pack == 2 && depth == 32) want = w * 3;
		if (raw) { int n = MIN(want, (int)(s->end - s->p)); memcpy(line, s->p, (size_t)n); s->p += n; planes = 0; }
		else unpack(s, line, want, (int)be(s, row > 250 ? 2 : 1), direct && depth == 16 ? 2 : 1);
		for (int x = 0; x < w; x++) {
			if (!direct) out[x] = pal[line[x * depth / 8] >> (8 - depth - x * depth % 8) & ((1 << depth) - 1)];
			else if (depth == 16) {
				uint32_t v = (uint32_t)(line[x * 2] << 8 | line[x * 2 + 1]), rr = v >> 10 & 31, g = v >> 5 & 31, bb = v & 31;
				out[x] = 0xff000000 | (rr << 3 | rr >> 2) << 16 | (g << 3 | g >> 2) << 8 | (bb << 3 | bb >> 2);
			} else if (planes) {
				uint8_t *c = line + (cmp == 4 ? w : 0);
				out[x] = (cmp == 4 ? (uint32_t)line[x] : 255u) << 24 | (uint32_t)c[x] << 16 | (uint32_t)c[x + w] << 8 | c[x + 2 * w];
			} else {
				uint8_t *c = pack == 2 ? line + x * 3 : line + x * 4 + 1;
				out[x] = 0xff000000 | (uint32_t)c[0] << 16 | (uint32_t)c[1] << 8 | c[2];
			}
		}
	}
	free(line);
	g32 pm = pm_new(), m = P32(pm);
	pm_format(m, 'BGRA');
	P32(m) = buf;
	P16(m + PM_ROW) = (uint16_t)(0x8000 | w * 4);
	wr(m + PM_BOUNDS, b);
	struct qrect d = { (int16_t)map1(dr.top, frame.top, frame.bottom, to.top, to.bottom), (int16_t)map1(dr.left, frame.left, frame.right, to.left, to.right),
		(int16_t)map1(dr.bottom, frame.top, frame.bottom, to.top, to.bottom), (int16_t)map1(dr.right, frame.left, frame.right, to.left, to.right) };
	copy_bits(m, cur()->tok, sr, d, mode & 63, 0);
	gfree(buf);
	P32(m) = 0;
	tb_disposehandle(P32(m + PM_TABLE));
	tb_disposehandle(pm);
	return 1;
}
static void t_DrawPicture(uint32_t *args, struct hres *r)
{
	(void)r;
	uint32_t n = tb_handlesize(A(0));
	if (n < 12) return;
	const uint8_t *base = G2H(P32(A(0)));
	struct pict s = { base + 2, base + n };
	struct qrect frame = be_rect(&s), to = rd(A(1));
	while (s.p < s.end) {
		if ((s.p - base) & 1) s.p++;
		int op = (int)be(&s, 2);
		uint32_t skip = 0;
		switch (op) {
		case 0x90: case 0x91: case 0x98: case 0x99: case 0x9a: case 0x9b:
			if (!pict_bits(&s, op, frame, to)) return;
			break;
		case 0x00: case 0x1c: case 0x1e: case 0x17: case 0x18: case 0x19: break;
		case 0x01: skip = be(&s, 2); skip = skip >= 2 ? skip - 2 : 0; break;
		case 0x03: case 0x04: case 0x05: case 0x08: case 0x0d: case 0x11: case 0x15: case 0x16: case 0xa0: skip = 2; break;
		case 0x06: case 0x07: case 0x0b: case 0x0c: case 0x0e: case 0x0f: case 0x21: skip = 4; break;
		case 0x1a: case 0x1b: case 0x1d: case 0x1f: skip = 6; break;
		case 0x02: case 0x09: case 0x0a: case 0x10: case 0x20: skip = 8; break;
		case 0x30: case 0x31: case 0x32: case 0x33: case 0x34: skip = 8; break;
		case 0xa1: be(&s, 2); skip = be(&s, 2); break;
		case 0xc00: skip = 24; break;
		case 0xff: return;
		default: LOG("a picture's step %#x is not drawn\n", op); return;
		}
		s.p += MIN((ptrdiff_t)skip, s.end - s.p);
	}
}
static void t_KillPicture(uint32_t *args, struct hres *r) { (void)r; tb_disposehandle(A(0)); }
static void t_GetPicture(uint32_t *args, struct hres *r) { RET(tb_get_resource('PICT', (int16_t)A(0))); }

static struct hfn qd[] = {
	R("_DrawPicture", t_DrawPicture), R("_KillPicture", t_KillPicture), R("_GetPicture", t_GetPicture), R("_GetCIcon", t_no),
	R("_PortSize", t_PortSize), R("_GetKeys", t_GetKeys),
	R("_SetRect", t_SetRect), R("_OffsetRect", t_OffsetRect), R("_InsetRect", t_InsetRect), R("_SectRect", t_SectRect), R("_UnionRect", t_UnionRect),
	R("_EmptyRect", t_EmptyRect), R("_EqualRect", t_EqualRect), R("_PtInRect", t_PtInRect), R("_MapRect", t_MapRect),
	R("_MacSetRect", t_SetRect), R("_MacOffsetRect", t_OffsetRect), R("_MacInsetRect", t_InsetRect), R("_MacUnionRect", t_UnionRect),
	R("_NewRgn", t_NewRgn), R("_DisposeRgn", t_DisposeRgn), R("_SetEmptyRgn", t_SetEmptyRgn), R("_SetRectRgn", t_SetRectRgn), R("_MacSetRectRgn", t_SetRectRgn),
	R("_RectRgn", t_RectRgn), R("_CopyRgn", t_CopyRgn), R("_MacCopyRgn", t_CopyRgn), R("_UnionRgn", t_UnionRgn), R("_MacUnionRgn", t_UnionRgn),
	R("_SectRgn", t_SectRgn), R("_DiffRgn", t_DiffRgn), R("_XorRgn", t_XorRgn), R("_MacXorRgn", t_XorRgn), R("_EmptyRgn", t_EmptyRgn), R("_EqualRgn", t_EqualRgn),
	R("_IsRegionRectangular", t_IsRegionRectangular), R("_GetRegionBounds", t_GetRegionBounds), R("_OffsetRgn", t_OffsetRgn), R("_MacOffsetRgn", t_OffsetRgn),
	R("_InsetRgn", t_InsetRgn), R("_PtInRgn", t_PtInRgn), R("_RectInRgn", t_RectInRgn), R("_HandleToRgn", t_HandleToRgn), R("_RgnToHandle", t_RgnToHandle),
	R("_NewPixMap", t_NewPixMap), R("_DisposePixMap", t_DisposePixMap), R("_CopyPixMap", t_CopyPixMap), R("_GetCTable", t_GetCTable),
	R("_DisposeCTable", t_DisposeCTable), R("_GetCTSeed", t_GetCTSeed),
	R("_GetMainDevice", t_GetMainDevice), R("_LMGetMainDevice", t_GetMainDevice), R("_GetDeviceList", t_GetMainDevice), R("_LMGetDeviceList", t_GetMainDevice),
	R("_GetMaxDevice", t_GetMainDevice),
	R("_GetGDevice", t_GetGDevice), R("_LMGetTheGDevice", t_GetGDevice), R("_SetGDevice", t_SetGDevice), R("_LMSetTheGDevice", t_SetGDevice),
	R("_GetNextDevice", t_GetNextDevice), R("_TestDeviceAttribute", t_TestDeviceAttribute), R("_HasDepth", t_HasDepth),
	R("_DMGetDisplayIDByGDevice", t_DMGetDisplayIDByGDevice), R("_GDeviceChanged", t_no),
	R("_NewGWorld", t_NewGWorld), R("_NewGWorldFromPtr", t_NewGWorldFromPtr), R("_UpdateGWorld", t_UpdateGWorld), R("_DisposeGWorld", t_DisposeGWorld),
	R("_GetGWorld", t_GetGWorld), R("_SetGWorld", t_SetGWorld), R("_GetPort", t_GetPort), R("_SetPort", t_SetPort), R("_MacSetPort", t_SetPort),
	R("_QDSwapPort", t_QDSwapPort), R("_GetGWorldPixMap", t_GetGWorldPixMap), R("_GetGWorldDevice", t_GetGWorldDevice),
	R("_CreateNewPort", t_CreateNewPort), R("_DisposePort", t_DisposeGWorld), R("_IsValidPort", t_IsValidPort),
	R("_GetMouse", t_GetMouse), R("_StillDown", t_StillDown), R("_WaitMouseUp", t_StillDown), R("_WaitMouseMoved", t_StillDown), R("_Button", t_StillDown),
	R("_GetPortBounds", t_GetPortBounds), R("_SetPortBounds", t_SetPortBounds), R("_GetPortPixMap", t_GetPortPixMap), R("_SetPortPix", t_SetPortPix),
	R("_GetPortBitMapForCopyBits", t_GetPixMap), R("_GetPixBaseAddr", t_GetPixBaseAddr), R("_GetPixRowBytes", t_GetPixRowBytes), R("_GetPixDepth", t_GetPixDepth),
	R("_GetPixBounds", t_GetPixBounds), R("_LockPixels", t_LockPixels), R("_UnlockPixels", t_UnlockPixels), R("_NoPurgePixels", t_no), R("_AllowPurgePixels", t_no),
	R("_GetPixelsState", t_no), R("_SetPixelsState", t_no), R("_LockPortBits", t_no), R("_UnlockPortBits", t_no), R("_PixMap32Bit", t_yes),
	R("_IsPortOffscreen", t_yes), R("_QDIsPortBuffered", t_no), R("_QDIsPortBufferDirty", t_no), R("_QDFlushPortBuffer", t_no), R("_QDDone", t_yes),
	R("_QDGetDirtyRegion", t_no), R("_QDSetDirtyRegion", t_no), R("_PortChanged", t_no), R("_IsPortPictureBeingDefined", t_no),
	R("_IsPortRegionBeingDefined", t_no), R("_IsPortPolyBeingDefined", t_no), R("_CheckPictureRecording", t_no), R("_IsPortColor", t_yes),
	R("_QDGetNativeWindowFromPort", t_no),
	R("_GetPortVisibleRegion", t_GetPortVisibleRegion), R("_SetPortVisibleRegion", t_SetPortVisibleRegion),
	R("_GetPortClipRegion", t_GetPortClipRegion), R("_SetPortClipRegion", t_SetPortClipRegion),
	R("_GetClip", t_GetClip), R("_SetClip", t_SetClip), R("_ClipRect", t_ClipRect), R("_SetOrigin", t_SetOrigin),
	R("_GetPortGrafProcs", t_GetPortGrafProcs), R("_SetPortGrafProcs", t_SetPortGrafProcs), R("_SetStdCProcs", t_no),
	R("_RGBForeColor", t_RGBForeColor), R("_RGBBackColor", t_RGBBackColor), R("_OpColor", t_OpColor), R("_ForeColor", t_ForeColor), R("_BackColor", t_BackColor),
	R("_GetForeColor", t_GetForeColor), R("_GetBackColor", t_GetBackColor), R("_GetPortForeColor", t_GetPortForeColor), R("_GetPortBackColor", t_GetPortBackColor),
	R("_GetPortOpColor", t_GetPortOpColor), R("_GetPortHiliteColor", t_GetPortHiliteColor),
	R("_PenNormal", t_PenNormal), R("_PenSize", t_PenSize), R("_PenMode", t_PenMode), R("_GetPenState", t_GetPenState), R("_SetPenState", t_SetPenState),
	R("_PenPat", t_no), R("_BackPat", t_no), R("_PenPixPat", t_no), R("_MoveTo", t_MoveTo), R("_Move", t_Move), R("_LineTo", t_LineTo), R("_MacLineTo", t_LineTo),
	R("_DrawText", t_DrawText), R("_TextWidth", t_TextWidth), R("_TextFont", t_TextFont), R("_TextFace", t_TextFace), R("_TextMode", t_TextMode), R("_TextSize", t_TextSize),
	R("_GetPortTextFont", t_GetPortTextFont), R("_GetPortTextFace", t_GetPortTextFace), R("_GetPortTextMode", t_GetPortTextMode), R("_GetPortTextSize", t_GetPortTextSize),
	R("_CopyBits", t_CopyBits), R("_StdBits", t_StdBits), R("_PaintRect", t_PaintRect), R("_EraseRect", t_EraseRect), R("_FrameRect", t_FrameRect),
	R("_PaintRgn", t_PaintRgn), R("_MacPaintRgn", t_PaintRgn), R("_EraseRgn", t_EraseRgn),
	R("_Color2Index", t_Color2Index), R("_Index2Color", t_Index2Color), R("_QDError", t_QDError), R("_LMGetQDErr", t_QDError),
	R("_LMSetQDErr", t_SetQDError), R("_SetQDError", t_SetQDError), R("_GlobalToLocal", t_point), R("_LocalToGlobal", t_point),
	R("_NewPixPat", t_NewPixPat), R("_DisposePixPat", t_DisposePixPat), R("_GetPortBackPixPat", t_GetPortPixPat), R("_GetPortPenPixPat", t_GetPortPixPat),
	R("_SetPortBackPixPat", t_no), R("_GetPortPenLocation", t_GetPortPenLocation), R("_GetPortPenSize", t_GetPortPenSize), R("_GetPortPenVisibility", t_no),
	R("_CopyMask", t_no), R("_CopyDeepMask", t_CopyDeepMask), R("_GetGray", t_no), R("_GetQDGlobalsScreenBits", t_ScreenBits), R("_GetGrayRgn", t_GetGrayRgn),
	R("_InitCursor", t_no), R("_SetCursor", t_no), R("_ShieldCursor", t_no), R("_ProtectCursor", t_no), R("_UnprotectCursor", t_no), R("_ObscureCursor", t_no),
	R("_CallDrawingNotifications", t_no), R("_RegisterDrawingNotification", t_no), R("_UnregisterDrawingNotification", t_no), R("_SetDrawingNotificationRect", t_no),
	R("_TrimRect", t_TrimRect),
};

void thunks_tbquickdraw_init(void) { if (macho_quicktime_root()) OVERRIDE(qd); }
