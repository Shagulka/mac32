// Sound and picture buffers for Apple's 32-bit QuickTime 7 (see toolbox.c):
// the parts of AudioToolbox and CoreVideo whose records hold pointers, so that
// the i386 and x86_64 layouts differ, and pixel buffers in guest memory.
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreVideo/CoreVideo.h>
#include "toolbox.h"
#include <pthread.h>
#include <string.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void t_ok(uint32_t *args, struct hres *r) { (void)args; RET(0); }

// ---- buffer lists: count, then {channels, size, data} of 12 bytes here and 16 there ---------------
static AudioBufferList *abl_host(g32 l)
{
	uint32_t n = l ? P32(l) : 0;
	AudioBufferList *h = calloc(1, sizeof *h + sizeof(AudioBuffer) * n);
	h->mNumberBuffers = n;
	for (uint32_t i = 0; i < n; i++) {
		h->mBuffers[i].mNumberChannels = P32(l + 4 + 12 * i);
		h->mBuffers[i].mDataByteSize = P32(l + 8 + 12 * i);
		h->mBuffers[i].mData = P32(l + 12 + 12 * i) ? G2H(P32(l + 12 + 12 * i)) : NULL;
	}
	return h;
}
static int low(const void *p) { return (uintptr_t)p >= LOW_START && (uintptr_t)p < LOW_END; }
static void abl_back(const AudioBufferList *h, g32 l)	// after a call that filled the buffers
{
	for (uint32_t i = 0; l && i < h->mNumberBuffers && i < P32(l); i++) {
		const AudioBuffer *b = &h->mBuffers[i];
		P32(l + 8 + 12 * i) = b->mDataByteSize;
		if (low(b->mData)) P32(l + 12 + 12 * i) = H2G(b->mData);
		else if (b->mData) {
			// the unit answered with memory of its own: give the guest a copy
			g32 c = gmalloc(b->mDataByteSize + 16);
			memcpy(G2H(c), b->mData, b->mDataByteSize);
			static g32 ring[256];
			static uint32_t at;
			uint32_t k = __atomic_fetch_add(&at, 1, __ATOMIC_RELAXED) % 256;
			if (ring[k]) gfree(ring[k]);
			ring[k] = c;
			P32(l + 12 + 12 * i) = c;
		}
	}
}

// ---- converters -----------------------------------------------------------------------------------
struct fill { g32 conv, proc, data, n, abl, desc; };
static OSStatus fill_in(AudioConverterRef c, UInt32 *n, AudioBufferList *io, AudioStreamPacketDescription **desc, void *ud)
{
	(void)c;
	struct fill *f = ud;
	uint32_t nb = io->mNumberBuffers > 32 ? 32 : io->mNumberBuffers;
	P32(f->n) = *n;
	P32(f->abl) = nb;
	for (uint32_t i = 0; i < nb; i++) {
		P32(f->abl + 4 + 12 * i) = io->mBuffers[i].mNumberChannels;
		P32(f->abl + 8 + 12 * i) = 0;
		P32(f->abl + 12 + 12 * i) = 0;
	}
	P32(f->desc) = 0;
	OSStatus e = (OSStatus)gcall(f->proc, 5, f->conv, f->n, f->abl, desc ? f->desc : 0, f->data);
	*n = P32(f->n);
	for (uint32_t i = 0; i < nb; i++) {
		io->mBuffers[i].mNumberChannels = P32(f->abl + 4 + 12 * i);
		io->mBuffers[i].mDataByteSize = P32(f->abl + 8 + 12 * i);
		io->mBuffers[i].mData = P32(f->abl + 12 + 12 * i) ? G2H(P32(f->abl + 12 + 12 * i)) : NULL;
	}
	if (desc) *desc = P32(f->desc) ? G2H(P32(f->desc)) : NULL;	// 16 bytes each on both sides
	return e;
}
static void t_FillComplexBuffer(uint32_t *args, struct hres *r)
{
	// (converter, input proc, data, UInt32 *packets, AudioBufferList *, packet descriptions *)
	g32 m = gcalloc(1, 8 + 4 + 12 * 32 + 4);
	struct fill f = { A(0), A(1), A(2), m, m + 8, m + 4 };
	AudioBufferList *h = abl_host(A(4));
	OSStatus e = AudioConverterFillComplexBuffer(hobj_unwrap(A(0)), fill_in, &f, G2H(A(3)), h, A(5) ? G2H(A(5)) : NULL);
	abl_back(h, A(4));
	free(h);
	gfree(m);
	RET(e);
}
static OSStatus w_ConverterGetPropertyInfo(AudioConverterRef c, uint32_t id, uint32_t *n, uint8_t *w)
{
	Boolean b = 0;
	UInt32 s = 0;
	OSStatus e = AudioConverterGetPropertyInfo(c, id, &s, &b);
	if (n) *n = s;
	if (w) *w = b;
	return e;
}
static void t_ConverterNewSpecific(uint32_t *args, struct hres *r)
{
	AudioConverterRef c = NULL;
	OSStatus e = AudioConverterNewSpecific(G2H(A(0)), G2H(A(1)), A(2), G2H(A(3)), &c);
	P32(A(4)) = e ? 0 : hobj_wrap(c);
	RET(e);
}

// ---- AudioFormat ----------------------------------------------------------------------------------
static int is_name(uint32_t id) { return id == kAudioFormatProperty_FormatName || id == kAudioFormatProperty_ChannelLayoutName || id == kAudioFormatProperty_ChannelLayoutSimpleName || id == kAudioFormatProperty_ChannelName || id == kAudioFormatProperty_ChannelShortName; }
// Some queries name channel layouts by pointer, 4 bytes there and 8 here:
// two layouts for the mix tables, or numbers followed by one layout.
static const void *format_spec(uint32_t id, g32 spec, uint32_t *n, uint64_t buf[4])
{
	if (!spec) return NULL;
	const uint8_t *g = G2H(spec);
	uint32_t numbers = 0;
	switch (id) {
	case kAudioFormatProperty_MatrixMixMap: case kAudioFormatProperty_ChannelMap:
	case kAudioFormatProperty_AreChannelLayoutsEquivalent:
		if (*n != 8) return g;
		for (int i = 0; i < 2; i++) buf[i] = P32(spec + 4 * i) ? (uintptr_t)G2H(P32(spec + 4 * i)) : 0;
		*n = 16;
		return buf;
	case kAudioFormatProperty_BalanceFade: numbers = 12; break;
	case kAudioFormatProperty_PanningMatrix: numbers = 16; break;
	default: return g;
	}
	if (*n != numbers + 4) return g;
	memset(buf, 0, 32);
	memcpy(buf, g, numbers);
	buf[2] = P32(spec + numbers) ? (uintptr_t)G2H(P32(spec + numbers)) : 0;
	*n = 24;
	return buf;
}
static void t_AudioFormatGetPropertyInfo(uint32_t *args, struct hres *r)
{
	UInt32 n = 0;
	uint64_t buf[4];
	uint32_t sn = A(1);
	const void *spec = format_spec(A(0), A(2), &sn, buf);
	OSStatus e = AudioFormatGetPropertyInfo(A(0), sn, spec, &n);
	if (is_name(A(0))) n = 4;
	if (A(0) == kAudioFormatProperty_FormatList) n = n / sizeof(AudioFormatListItem) * 44;
	if (A(3)) P32(A(3)) = n;
	RET(e);
}
static void t_AudioFormatGetProperty(uint32_t *args, struct hres *r)
{
	// (id, spec size, spec, UInt32 *size, data)
	uint32_t id = A(0);
	const void *spec = A(2) ? G2H(A(2)) : NULL;
	if (is_name(id)) {
		CFStringRef s = NULL;
		UInt32 n = sizeof s;
		OSStatus e = AudioFormatGetProperty(id, A(1), spec, &n, &s);
		P32(A(4)) = e ? 0 : hobj_wrap((void *)s);
		P32(A(3)) = 4;
		RET(e);
		return;
	}
	if (id == kAudioFormatProperty_FormatList) {
		// {stream description, layout tag}: 44 bytes on i386, 48 here; the spec is {description, cookie, size}
		struct { AudioStreamBasicDescription d; const void *c; UInt32 n; } in = {0};
		if (A(1) >= 48) { memcpy(&in.d, spec, 40); in.c = P32(A(2) + 40) ? G2H(P32(A(2) + 40)) : NULL; in.n = P32(A(2) + 44); }
		AudioFormatListItem it[16];
		UInt32 n = sizeof it;
		OSStatus e = AudioFormatGetProperty(id, sizeof in, &in, &n, it);
		uint32_t k = e ? 0 : MIN(n / (uint32_t)sizeof it[0], P32(A(3)) / 44);
		for (uint32_t i = 0; i < k; i++) memcpy((char *)G2H(A(4)) + 44 * i, &it[i], 44);
		P32(A(3)) = k * 44;
		RET(e);
		return;
	}
	uint64_t buf[4];
	uint32_t sn = A(1);
	spec = format_spec(id, A(2), &sn, buf);
	OSStatus e = AudioFormatGetProperty(id, sn, spec, A(3) ? G2H(A(3)) : NULL, A(4) ? G2H(A(4)) : NULL);
	if (e) LOG("AudioFormatGetProperty %.4s: %d\n", (char *)&(uint32_t){ htonl(id) }, e);
	RET(e);
}

// ---- units ----------------------------------------------------------------------------------------
struct watch { AudioUnit u; g32 gu, proc, data; uint32_t id; int notify; g32 m; struct watch *next; };
static struct watch *watches;
static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
static void watch_cb(void *ud, AudioUnit u, AudioUnitPropertyID id, AudioUnitScope s, AudioUnitElement e)
{
	(void)u;
	struct watch *w = ud;
	if (w->proc) gcall(w->proc, 5, w->data, w->gu, id, s, e);
}
static void t_AddListener(uint32_t *args, struct hres *r)
{
	struct watch *w = calloc(1, sizeof *w);
	*w = (struct watch){ .u = hobj_unwrap(A(0)), .gu = A(0), .id = A(1), .proc = A(2), .data = A(3) };
	pthread_mutex_lock(&lk);
	w->next = watches;
	watches = w;
	pthread_mutex_unlock(&lk);
	RET(AudioUnitAddPropertyListener(w->u, w->id, watch_cb, w));
}
static void t_RemoveListener(uint32_t *args, struct hres *r)
{
	// the record stays: a late notice may still name it. Its proc is cleared.
	AudioUnit u = hobj_unwrap(A(0));
	OSStatus e = 0;
	pthread_mutex_lock(&lk);
	for (struct watch *w = watches; w; w = w->next)
		if (w->u == u && !w->notify && w->id == A(1) && w->proc == A(2)) {
			w->proc = 0;
			e = AudioUnitRemovePropertyListenerWithUserData(u, A(1), watch_cb, w);
		}
	pthread_mutex_unlock(&lk);
	RET(e);
}
static OSStatus notify_cb(void *ud, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io)
{
	(void)io;		// the guest gets no samples here: QuickTime uses this for timing
	struct watch *w = ud;
	if (!w->proc) return 0;
	P32(w->m) = flags ? *flags : 0;
	P32(w->m + 72) = 0;
	if (ts) memcpy(G2H(w->m + 8), ts, 64);
	return (OSStatus)gcall(w->proc, 6, w->data, w->m, w->m + 8, bus, frames, w->m + 72);
}
static void t_AddRenderNotify(uint32_t *args, struct hres *r)
{
	struct watch *w = calloc(1, sizeof *w);
	*w = (struct watch){ .u = hobj_unwrap(A(0)), .gu = A(0), .proc = A(1), .data = A(2), .notify = 1, .m = gcalloc(1, 80) };
	pthread_mutex_lock(&lk);
	w->next = watches;
	watches = w;
	pthread_mutex_unlock(&lk);
	RET(AudioUnitAddRenderNotify(w->u, notify_cb, w));
}
static void t_RemoveRenderNotify(uint32_t *args, struct hres *r)
{
	AudioUnit u = hobj_unwrap(A(0));
	OSStatus e = 0;
	pthread_mutex_lock(&lk);
	for (struct watch *w = watches; w; w = w->next)
		if (w->u == u && w->notify && w->proc == A(1) && w->data == A(2)) { w->proc = 0; e = AudioUnitRemoveRenderNotify(u, notify_cb, w); }
	pthread_mutex_unlock(&lk);
	RET(e);
}
static void t_AudioUnitRender(uint32_t *args, struct hres *r)
{
	// (unit, UInt32 *flags, time stamp, bus, frames, AudioBufferList *)
	AudioBufferList *h = abl_host(A(5));
	OSStatus e = AudioUnitRender(hobj_unwrap(A(0)), A(1) ? G2H(A(1)) : NULL, G2H(A(2)), A(3), A(4), h);
	abl_back(h, A(5));
	free(h);
	RET(e);
}
static uint64_t w_hosttime(void) { return AudioGetCurrentHostTime(); }
static double w_hostfreq(void) { return AudioGetHostClockFrequency(); }
static uint64_t w_tonanos(uint64_t t) { return AudioConvertHostTimeToNanos(t); }
static uint64_t w_fromnanos(uint64_t t) { return AudioConvertNanosToHostTime(t); }
static OSStatus w_StreamGetProperty(uint32_t s, uint32_t ch, uint32_t id, uint32_t *n, void *d) { return AudioStreamGetProperty(s, ch, id, n, d); }
static OSStatus w_StreamGetPropertyInfo(uint32_t s, uint32_t ch, uint32_t id, uint32_t *n, uint8_t *w)
{
	Boolean b = 0;
	OSStatus e = AudioStreamGetPropertyInfo(s, ch, id, n, &b);
	if (w) *w = b;
	return e;
}

// ---- pixel buffers --------------------------------------------------------------------------------
static int bits(uint32_t f)
{
	switch (f) {
	case 16: case 'L555': case '2vuy': case 'yuvs': case 'yuvu': case 'yuvf': case 'B565': case 'L565': case 'b16g': case '5551': return 16;
	case 24: case '24BG': case 'v308': return 24;
	case 'b48r': return 48;
	case 'b64a': case 'r4fh': return 64;
	case 'r4fl': return 128;
	default: return f <= 8 || (f > 32 && f <= 40) ? (int)(f & 31 ? f & 31 : 32) : 32;
	}
}
static void pix_free(void *ud, const void *base) { (void)ud; gfree(H2G(base)); }
static void planes_free(void *ud, const void *data, size_t n, size_t np, const void *pl[]) { (void)ud; (void)n; (void)np; (void)data; gfree(H2G(pl[0])); }
// Encoders ask for spare pixels past the right and bottom edges, to round the
// picture up to whole blocks. The buffer carries how many it has.
static const CFStringRef ext_key = CFSTR("mac32 spare pixels");
static CVPixelBufferRef spare(CVPixelBufferRef p, size_t r, size_t b)
{
	if (p && (r || b)) CVBufferSetAttachment(p, ext_key, (CFArrayRef)@[@(r), @(b)], kCVAttachmentMode_ShouldNotPropagate);
	return p;
}
static CVPixelBufferRef pix_new(size_t w, size_t h, uint32_t f, CFDictionaryRef attrs, CVReturn *e)
{
	CVPixelBufferRef p = NULL;
	size_t xr = [((NSDictionary *)attrs)[(id)kCVPixelBufferExtendedPixelsRightKey] unsignedIntValue], xb = [((NSDictionary *)attrs)[(id)kCVPixelBufferExtendedPixelsBottomKey] unsignedIntValue];
	if (f == 'y420' || f == '420v' || f == '420f') {
		size_t rb = (w + xr + 31) & ~(size_t)31, hh = h + xb, ch = (hh + 1) / 2;
		int bi = f != 'y420';
		size_t crb = bi ? rb : rb / 2, total = rb * hh + crb * ch * (bi ? 1 : 2);
		g32 m = gcalloc(1, (uint32_t)total + 64);
		void *pl[3] = { G2H(m), (char *)G2H(m) + rb * hh, (char *)G2H(m) + rb * hh + crb * ch };
		size_t pw[3] = { w, (w + 1) / 2, (w + 1) / 2 }, ph[3] = { h, (h + 1) / 2, (h + 1) / 2 }, pr[3] = { rb, crb, crb };
		*e = CVPixelBufferCreateWithPlanarBytes(NULL, w, h, f, NULL, 0, bi ? 2 : 3, pl, pw, ph, pr, planes_free, NULL, attrs, &p);
		if (*e) gfree(m);
		return spare(p, xr, xb);
	}
	size_t rb = (((f == 'v210' ? (w + xr + 47) / 48 * 128 : (w + xr) * (size_t)bits(f) / 8) + 15) & ~(size_t)15);
	g32 m = gcalloc(1, (uint32_t)(rb * (h + xb)) + 64);
	*e = CVPixelBufferCreateWithBytes(NULL, w, h, f, G2H(m), rb, pix_free, NULL, attrs, &p);
	if (*e) gfree(m);
	return spare(p, xr, xb);
}
static void t_PixCreate(uint32_t *args, struct hres *r)
{
	CVReturn e;
	CVPixelBufferRef p = pix_new(A(1), A(2), A(3), A(4) ? hobj_unwrap(A(4)) : NULL, &e);
	P32(A(5)) = p ? hobj_wrap(p) : 0;
	RET(e);
}
struct userpix { g32 cb, ud, base; };
static void userpix_free(void *ud, const void *base) { (void)base; struct userpix *u = ud; if (u->cb) gcall(u->cb, 2, u->ud, u->base); free(u); }
static void t_PixCreateWithBytes(uint32_t *args, struct hres *r)
{
	// (allocator, w, h, format, base, row bytes, release proc, data, attributes, out *)
	struct userpix *u = malloc(sizeof *u);
	*u = (struct userpix){ A(6), A(7), A(4) };
	CVPixelBufferRef p = NULL;
	CVReturn e = CVPixelBufferCreateWithBytes(NULL, A(1), A(2), A(3), G2H(A(4)), A(5), userpix_free, u, A(8) ? hobj_unwrap(A(8)) : NULL, &p);
	P32(A(9)) = p ? hobj_wrap(p) : 0;
	RET(e);
}
static void t_PixGetExtended(uint32_t *args, struct hres *r)	// (buffer, left *, right *, top *, bottom *)
{
	(void)r;
	CVPixelBufferRef p = hobj_unwrap(A(0));
	NSArray *x = p ? [(id)CVBufferCopyAttachment(p, ext_key, NULL) autorelease] : nil;
	if (A(1)) P32(A(1)) = 0;
	if (A(2)) P32(A(2)) = [x[0] unsignedIntValue];
	if (A(3)) P32(A(3)) = 0;
	if (A(4)) P32(A(4)) = [x[1] unsignedIntValue];
}
static void t_PixResolve(uint32_t *args, struct hres *r)	// one description that meets all of several
{
	CFDictionaryRef d = NULL;
	CVReturn e = CVPixelBufferCreateResolvedAttributesDictionary(NULL, A(1) ? hobj_unwrap(A(1)) : NULL, &d);
	P32(A(2)) = d ? hobj_wrap((void *)d) : 0;
	RET(e);
}
static uint32_t w_pw(CVPixelBufferRef p, uint32_t i) { return (uint32_t)CVPixelBufferGetWidthOfPlane(p, i); }
static uint32_t w_ph(CVPixelBufferRef p, uint32_t i) { return (uint32_t)CVPixelBufferGetHeightOfPlane(p, i); }
static uint32_t w_base(CVPixelBufferRef p) { void *b = p ? CVPixelBufferGetBaseAddress(p) : NULL; if (!b && p && CVPixelBufferIsPlanar(p)) b = CVPixelBufferGetBaseAddressOfPlane(p, 0); return low(b) ? H2G(b) : 0; }
static uint32_t w_planebase(CVPixelBufferRef p, uint32_t i) { void *b = CVPixelBufferGetBaseAddressOfPlane(p, i); return low(b) ? H2G(b) : 0; }
static uint32_t w_rb(CVPixelBufferRef p) { return (uint32_t)CVPixelBufferGetBytesPerRow(p); }
static uint32_t w_prb(CVPixelBufferRef p, uint32_t i) { return (uint32_t)CVPixelBufferGetBytesPerRowOfPlane(p, i); }
static uint32_t w_size(CVPixelBufferRef p) { return (uint32_t)CVPixelBufferGetDataSize(p); }
static uint32_t w_w(CVPixelBufferRef p) { return (uint32_t)CVPixelBufferGetWidth(p); }
static uint32_t w_h(CVPixelBufferRef p) { return (uint32_t)CVPixelBufferGetHeight(p); }
static int w_lock(CVPixelBufferRef p, uint64_t f) { return CVPixelBufferLockBaseAddress(p, (uint32_t)f); }
static int w_unlock(CVPixelBufferRef p, uint64_t f) { return CVPixelBufferUnlockBaseAddress(p, (uint32_t)f); }
static void *w_getatt(CVBufferRef b, CFStringRef k, uint32_t *mode) { CVAttachmentMode m = 0; const void *v = CVBufferGetAttachment(b, k, &m); if (mode) *mode = m; return (void *)v; }
static void *w_getatts(CVBufferRef b, uint32_t m) { return (void *)CVBufferGetAttachments(b, m); }

@interface M32PixPool : NSObject { @public NSDictionary *a; }
@end
@implementation M32PixPool
- (void)dealloc { [a release]; [super dealloc]; }
@end
static void t_PoolCreate(uint32_t *args, struct hres *r)
{
	M32PixPool *p = [M32PixPool new];
	p->a = [(id)hobj_unwrap(A(2)) copy];
	P32(A(3)) = hobj_wrap(p);
	RET(0);
}
static void t_PoolCreateBuffer(uint32_t *args, struct hres *r)
{
	M32PixPool *p = hobj_unwrap(A(1));
	id f = p->a[(id)kCVPixelBufferPixelFormatTypeKey];
	if ([f isKindOfClass:[NSArray class]]) f = [f firstObject];
	CVReturn e;
	CVPixelBufferRef b = pix_new([p->a[(id)kCVPixelBufferWidthKey] unsignedIntValue], [p->a[(id)kCVPixelBufferHeightKey] unsignedIntValue], [f unsignedIntValue], (CFDictionaryRef)p->a, &e);
	P32(A(2)) = b ? hobj_wrap(b) : 0;
	RET(e);
}
static void t_PoolAttrs(uint32_t *args, struct hres *r) { M32PixPool *p = hobj_unwrap(A(0)); RET(hobj_wrap(p->a)); }
static id w_retain(id o) { return [o retain]; }
static void w_release(id o) { [o release]; }

static struct hfn media[] = {
	R("_AudioConverterFillComplexBuffer", t_FillComplexBuffer), G("_AudioConverterGetPropertyInfo", w_ConverterGetPropertyInfo, "i:oupp"),
	R("_AudioConverterNewSpecific", t_ConverterNewSpecific),
	R("_AudioFormatGetPropertyInfo", t_AudioFormatGetPropertyInfo), R("_AudioFormatGetProperty", t_AudioFormatGetProperty),
	R("_AudioUnitAddPropertyListener", t_AddListener), R("_AudioUnitRemovePropertyListener", t_RemoveListener),
	R("_AudioUnitAddRenderNotify", t_AddRenderNotify), R("_AudioUnitRemoveRenderNotify", t_RemoveRenderNotify), R("_AudioUnitRender", t_AudioUnitRender),
	R("_AudioDeviceAddPropertyListener", t_ok), R("_AudioDeviceRemovePropertyListener", t_ok), R("_AudioHardwareRemovePropertyListener", t_ok),
	G("_AudioStreamGetProperty", w_StreamGetProperty, "i:uuupp"), G("_AudioStreamGetPropertyInfo", w_StreamGetPropertyInfo, "i:uuupp"),
	G("_AudioGetCurrentHostTime", w_hosttime, "l:"), G("_AudioGetHostClockFrequency", w_hostfreq, "d:"),
	G("_AudioConvertHostTimeToNanos", w_tonanos, "l:l"), G("_AudioConvertNanosToHostTime", w_fromnanos, "l:l"),
	G("_CVGetCurrentHostTime", CVGetCurrentHostTime, "l:"), G("_CVGetHostClockFrequency", CVGetHostClockFrequency, "d:"),
	G("_CVBufferSetAttachments", CVBufferSetAttachments, "v:oou"),
	R("_CVPixelBufferGetExtendedPixels", t_PixGetExtended), R("_CVPixelBufferCreateResolvedAttributesDictionary", t_PixResolve),
	G("_CVPixelBufferGetWidthOfPlane", w_pw, "u:ou"), G("_CVPixelBufferGetHeightOfPlane", w_ph, "u:ou"),
	R("_CVPixelBufferCreate", t_PixCreate), R("_CVPixelBufferCreateWithBytes", t_PixCreateWithBytes),
	G("_CVPixelBufferGetBaseAddress", w_base, "u:o"), G("_CVPixelBufferGetBaseAddressOfPlane", w_planebase, "u:ou"),
	G("_CVPixelBufferGetBytesPerRow", w_rb, "u:o"), G("_CVPixelBufferGetBytesPerRowOfPlane", w_prb, "u:ou"), G("_CVPixelBufferGetDataSize", w_size, "u:o"),
	G("_CVPixelBufferGetWidth", w_w, "u:o"), G("_CVPixelBufferGetHeight", w_h, "u:o"), G("_CVPixelBufferGetPixelFormatType", CVPixelBufferGetPixelFormatType, "u:o"),
	G("_CVPixelBufferLockBaseAddress", w_lock, "i:ol"), G("_CVPixelBufferUnlockBaseAddress", w_unlock, "i:ol"),
	G("_CVPixelBufferGetTypeID", CVPixelBufferGetTypeID, "u:"), G("_CVPixelBufferIsCompatibleWithAttributes", CVPixelBufferIsCompatibleWithAttributes, "i:oo"),
	G("_CVPixelBufferRetain", w_retain, "o:o"), G("_CVPixelBufferRelease", w_release, "v:o"), G("_CVBufferRetain", w_retain, "o:o"), G("_CVBufferRelease", w_release, "v:o"),
	G("_CVBufferSetAttachment", CVBufferSetAttachment, "v:ooou"), G("_CVBufferGetAttachment", w_getatt, "o:oop"), G("_CVBufferGetAttachments", w_getatts, "o:ou"),
	G("_CVBufferRemoveAttachment", CVBufferRemoveAttachment, "v:oo"), G("_CVBufferRemoveAllAttachments", CVBufferRemoveAllAttachments, "v:o"),
	G("_CVBufferPropagateAttachments", CVBufferPropagateAttachments, "v:oo"), G("_CVImageBufferGetColorSpace", CVImageBufferGetColorSpace, "o:o"),
	R("_CVPixelBufferPoolCreate", t_PoolCreate), R("_CVPixelBufferPoolCreatePixelBuffer", t_PoolCreateBuffer), R("_CVPixelBufferPoolGetPixelBufferAttributes", t_PoolAttrs),
	G("_CVPixelBufferPoolRetain", w_retain, "o:o"), G("_CVPixelBufferPoolRelease", w_release, "v:o"),
	G("_CVPixelFormatDescriptionCreateWithPixelFormatType", CVPixelFormatDescriptionCreateWithPixelFormatType, "o:ou"),
	G("_CVPixelFormatDescriptionGetDescriptionWithPixelFormatType", CVPixelFormatDescriptionCreateWithPixelFormatType, "o:ou"),
};
void thunks_tbmedia_init(void) { if (macho_quicktime_root()) OVERRIDE(media); }
