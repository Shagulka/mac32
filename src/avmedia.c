// CoreMedia and CoreVideo for programs that read movies with AVAssetReader
// (DXHR's intro movies): CMTime by value, sample buffers, and pixel buffers.
//
// CMTime is 24 bytes on both sides ({int64 value; int32 timescale; uint32 flags;
// int64 epoch}, 4-byte aligned on i386) and CMTimeRange two of them; i386
// passes them on the stack and returns them through a hidden pointer.
// Memory the host hands out (pixels, the audio format, its magic cookie, packet
// descriptions) is not guest memory, so the guest gets copies: pixels between
// lock and unlock (copied back unless the lock was read-only), the rest in a
// ring of guest blocks that stay valid for a while, like the sample buffer.
//
// Rows of a pixel buffer: the guest sees a single-plane buffer with rows of
// width x bytes per pixel rounded up to 16, the layout CoreVideo gave i386
// programs. Today's decoders pad rows to 64 bytes (720 pixels of 2vuy: 1472
// bytes, not 1440), and programs of that era compare bytes per row x height
// with a buffer sized for 16-byte rows and drop the frame when it is larger.
// The guest copy is repacked row by row at lock and unlock.
#include "thunks.h"
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <pthread.h>
#include <string.h>

#define U32(a) (*(uint32_t *)G2H(a))

_Static_assert(sizeof(CMTime) == 24, "CMTime is 24 bytes");
_Static_assert(sizeof(AudioStreamBasicDescription) == 40, "ASBD is 40 bytes");
_Static_assert(sizeof(AudioStreamPacketDescription) == 16, "packet descriptions are 16 bytes");

static CMTime guest_time(const uint32_t *a) { CMTime t; memcpy(&t, a, sizeof t); return t; }

// ---- guest copies of host memory -------------------------------------------------------
#define RING 32
static struct { g32 g; uint32_t cap; } ring[RING];
static uint32_t ring_next;
static pthread_mutex_t ring_lock = PTHREAD_MUTEX_INITIALIZER;
static g32 guest_copy(const void *p, size_t n)
{
	if (!p) return 0;
	pthread_mutex_lock(&ring_lock);
	uint32_t i = ring_next++ % RING;
	if (ring[i].cap < n || !ring[i].g) {
		if (ring[i].g) gfree(ring[i].g);
		ring[i].cap = n < 64 ? 64 : (uint32_t)n;
		ring[i].g = gmalloc(ring[i].cap);
	}
	g32 g = ring[i].g;
	pthread_mutex_unlock(&ring_lock);
	memcpy(G2H(g), p, n);
	return g;
}

// ---- CMTime ----------------------------------------------------------------------------
static void t_CMTimeRangeMake(uint32_t *args, struct hres *r)
{
	// hidden result pointer, then start and duration by value
	CMTimeRange range = CMTimeRangeMake(guest_time(args + 1), guest_time(args + 7));
	memcpy(G2H(A(0)), &range, sizeof range);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void t_CMTimeCompare(uint32_t *args, struct hres *r) { RET((uint32_t)CMTimeCompare(guest_time(args), guest_time(args + 6))); }
static void t_CMTimeGetSeconds(uint32_t *args, struct hres *r)
{
	r->st0 = CMTimeGetSeconds(guest_time(args));
	r->flags |= F_ST0;
}
static void t_CMSampleBufferGetPresentationTimeStamp(uint32_t *args, struct hres *r)
{
	CMTime t = CMSampleBufferGetPresentationTimeStamp(hobj_unwrap(A(1)));
	memcpy(G2H(A(0)), &t, sizeof t);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void init_time_zero(g32 a) { memcpy(G2H(a), &kCMTimeZero, sizeof kCMTimeZero); }

// ---- sample buffers and audio formats --------------------------------------------------
static void t_CMSampleBufferGetAudioStreamPacketDescriptionsPtr(uint32_t *args, struct hres *r)
{
	// buffer, const AudioStreamPacketDescription **out, size_t *size
	const AudioStreamPacketDescription *descs = NULL;
	size_t size = 0;
	OSStatus rc = CMSampleBufferGetAudioStreamPacketDescriptionsPtr(hobj_unwrap(A(0)), A(1) ? &descs : NULL, &size);
	if (A(1)) U32(A(1)) = rc ? 0 : guest_copy(descs, size);
	if (A(2)) U32(A(2)) = (uint32_t)size;
	RET(rc);
}
static void t_CMAudioFormatDescriptionGetStreamBasicDescription(uint32_t *args, struct hres *r)
{
	const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription(hobj_unwrap(A(0)));
	RET(guest_copy(d, sizeof *d));
}
static void t_CMAudioFormatDescriptionGetMagicCookie(uint32_t *args, struct hres *r)
{
	size_t size = 0;
	const void *cookie = CMAudioFormatDescriptionGetMagicCookie(hobj_unwrap(A(0)), &size);
	if (A(1)) U32(A(1)) = (uint32_t)size;
	RET(guest_copy(cookie, size));
}
static OSStatus w_CMBlockBufferCopyDataBytes(CMBlockBufferRef b, uint32_t offset, uint32_t length, void *dest)
{
	return CMBlockBufferCopyDataBytes(b, offset, length, dest);
}
static uint32_t w_CMBlockBufferGetDataLength(CMBlockBufferRef b) { return (uint32_t)CMBlockBufferGetDataLength(b); }
static int32_t w_CMSampleBufferGetNumSamples(CMSampleBufferRef b) { return (int32_t)CMSampleBufferGetNumSamples(b); }

// ---- pixel buffers ---------------------------------------------------------------------
enum { LOCKS = 16 };
static struct { CVPixelBufferRef pb; g32 g; size_t n, rows, row_bytes; int read_only; } locks[LOCKS];
static pthread_mutex_t locks_lock = PTHREAD_MUTEX_INITIALIZER;

// The guest's bytes per row (see the top of the file); the host's for planar
// buffers and formats without a block size.
static size_t guest_row_bytes(CVPixelBufferRef pb)
{
	size_t host = CVPixelBufferGetBytesPerRow(pb);
	if (CVPixelBufferIsPlanar(pb)) return host;
	CFDictionaryRef d = CVPixelFormatDescriptionCreateWithPixelFormatType(NULL, CVPixelBufferGetPixelFormatType(pb));
	if (!d) return host;
	int bits = 0, block = 1;
	CFNumberRef num = CFDictionaryGetValue(d, kCVPixelFormatBitsPerBlock);
	if (num) CFNumberGetValue(num, kCFNumberIntType, &bits);
	num = CFDictionaryGetValue(d, kCVPixelFormatBlockWidth);
	if (num) CFNumberGetValue(num, kCFNumberIntType, &block);
	CFRelease(d);
	if (bits <= 0 || block <= 0) return host;
	size_t blocks = (CVPixelBufferGetWidth(pb) + (size_t)block - 1) / (size_t)block;
	size_t packed = (blocks * (size_t)bits / 8 + 15) & ~(size_t)15;
	return packed && packed < host ? packed : host;
}

// Copies rows between two strides (one copy when they agree).
static void copy_rows(void *dst, size_t dst_row, const void *src, size_t src_row, size_t rows, size_t n)
{
	if (dst_row == src_row) { memcpy(dst, src, n); return; }
	size_t w = dst_row < src_row ? dst_row : src_row;
	for (size_t y = 0; y < rows; y++) memcpy((char *)dst + y * dst_row, (const char *)src + y * src_row, w);
}
static void t_CVPixelBufferLockBaseAddress(uint32_t *args, struct hres *r)
{
	// buffer, CVOptionFlags (64 bits)
	CVPixelBufferRef pb = hobj_unwrap(A(0));
	uint64_t flags = A(1) | (uint64_t)A(2) << 32;
	CVReturn rc = CVPixelBufferLockBaseAddress(pb, flags);
	if (rc) { RET(rc); return; }
	size_t host_row = CVPixelBufferGetBytesPerRow(pb), row = guest_row_bytes(pb), rows = CVPixelBufferGetHeight(pb);
	size_t n = row * rows;
	if (row == host_row) {
		size_t size = CVPixelBufferGetDataSize(pb);
		if (size) n = size;
	}
	g32 g = gmalloc((uint32_t)(n ? n : 1));
	void *base = CVPixelBufferGetBaseAddress(pb);
	if (base) copy_rows(G2H(g), row, base, host_row, rows, n);
	pthread_mutex_lock(&locks_lock);
	int i = 0;
	while (i < LOCKS && locks[i].pb) i++;
	if (i < LOCKS) { locks[i].pb = pb; locks[i].g = g; locks[i].n = n; locks[i].rows = rows; locks[i].row_bytes = row; locks[i].read_only = (flags & kCVPixelBufferLock_ReadOnly) != 0; }
	pthread_mutex_unlock(&locks_lock);
	if (i == LOCKS) { gfree(g); CVPixelBufferUnlockBaseAddress(pb, flags); RET(kCVReturnError); return; }
	RET(kCVReturnSuccess);
}
static void t_CVPixelBufferGetBaseAddress(uint32_t *args, struct hres *r)
{
	CVPixelBufferRef pb = hobj_unwrap(A(0));
	g32 g = 0;
	pthread_mutex_lock(&locks_lock);
	for (int i = 0; i < LOCKS && !g; i++) if (locks[i].pb == pb) g = locks[i].g;
	pthread_mutex_unlock(&locks_lock);
	RET(g);		// NULL unless locked, as on the host
}
static void t_CVPixelBufferUnlockBaseAddress(uint32_t *args, struct hres *r)
{
	CVPixelBufferRef pb = hobj_unwrap(A(0));
	uint64_t flags = A(1) | (uint64_t)A(2) << 32;
	g32 g = 0;
	size_t n = 0, rows = 0, row = 0;
	int read_only = 1;
	pthread_mutex_lock(&locks_lock);
	for (int i = 0; i < LOCKS; i++)
		if (locks[i].pb == pb) {
			g = locks[i].g; n = locks[i].n; rows = locks[i].rows; row = locks[i].row_bytes;
			read_only = locks[i].read_only; locks[i].pb = NULL; break;
		}
	pthread_mutex_unlock(&locks_lock);
	if (g) {
		void *base = CVPixelBufferGetBaseAddress(pb);
		if (!read_only && base) copy_rows(base, CVPixelBufferGetBytesPerRow(pb), G2H(g), row, rows, n);
		gfree(g);
	}
	RET(CVPixelBufferUnlockBaseAddress(pb, flags));
}
static uint32_t w_CVPixelBufferGetBytesPerRow(CVPixelBufferRef pb) { return (uint32_t)guest_row_bytes(pb); }
static uint32_t w_CVPixelBufferGetHeight(CVPixelBufferRef pb) { return (uint32_t)CVPixelBufferGetHeight(pb); }
static uint32_t w_CVPixelBufferGetWidth(CVPixelBufferRef pb) { return (uint32_t)CVPixelBufferGetWidth(pb); }
static uint32_t w_CVPixelBufferGetTypeID(void) { return (uint32_t)CVPixelBufferGetTypeID(); }
static CVReturn w_CVPixelBufferCreate(CFAllocatorRef allocator, uint32_t w, uint32_t h, uint32_t format,
				      CFDictionaryRef attributes, CVPixelBufferRef *out)
{
	return CVPixelBufferCreate(allocator, w, h, format, attributes, out);
}
static void init_pixel_format_key(g32 a) { U32(a) = hobj_wrap((void *)kCVPixelBufferPixelFormatTypeKey); }

static struct hfn avmedia_fns[] = {
	R("_CMTimeRangeMake", t_CMTimeRangeMake), R("_CMTimeCompare", t_CMTimeCompare),
	R("_CMTimeGetSeconds", t_CMTimeGetSeconds), D("_kCMTimeZero", 24, init_time_zero),
	R("_CMSampleBufferGetPresentationTimeStamp", t_CMSampleBufferGetPresentationTimeStamp),
	G("_CMSampleBufferGetDataBuffer", CMSampleBufferGetDataBuffer, "o:o"),
	G("_CMSampleBufferGetImageBuffer", CMSampleBufferGetImageBuffer, "o:o"),
	G("_CMSampleBufferGetNumSamples", w_CMSampleBufferGetNumSamples, "i:o"),
	R("_CMSampleBufferGetAudioStreamPacketDescriptionsPtr", t_CMSampleBufferGetAudioStreamPacketDescriptionsPtr),
	R("_CMAudioFormatDescriptionGetStreamBasicDescription", t_CMAudioFormatDescriptionGetStreamBasicDescription),
	R("_CMAudioFormatDescriptionGetMagicCookie", t_CMAudioFormatDescriptionGetMagicCookie),
	G("_CMBlockBufferCopyDataBytes", w_CMBlockBufferCopyDataBytes, "i:ouup"),
	G("_CMBlockBufferGetDataLength", w_CMBlockBufferGetDataLength, "u:o"),
	R("_CVPixelBufferLockBaseAddress", t_CVPixelBufferLockBaseAddress),
	R("_CVPixelBufferUnlockBaseAddress", t_CVPixelBufferUnlockBaseAddress),
	R("_CVPixelBufferGetBaseAddress", t_CVPixelBufferGetBaseAddress),
	G("_CVPixelBufferGetBytesPerRow", w_CVPixelBufferGetBytesPerRow, "u:o"),
	G("_CVPixelBufferGetHeight", w_CVPixelBufferGetHeight, "u:o"),
	G("_CVPixelBufferGetWidth", w_CVPixelBufferGetWidth, "u:o"),
	G("_CVPixelBufferGetTypeID", w_CVPixelBufferGetTypeID, "u:"),
	G("_CVPixelBufferCreate", w_CVPixelBufferCreate, "i:ouuuoO"),
	D("_kCVPixelBufferPixelFormatTypeKey", 4, init_pixel_format_key),
};

void thunks_avmedia_init(void) { REGISTER(avmedia_fns); }
