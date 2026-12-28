// More of the old Toolbox for programs that run on Apple's 32-bit QuickTime 7
// (see toolbox.c): Multiprocessing Services tasks and queues, the Sound
// Manager's converter on top of AudioToolbox, vecLib's old names, small calls.
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Accelerate/Accelerate.h>
#include "toolbox.h"
#include <arpa/inet.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>
#include <sys/sysctl.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void t_no(uint32_t *args, struct hres *r) { (void)args; RET(0); }

// ---- queues and tasks ---------------------------------------------------------------------------
enum { mpTimeout = -29296, mpBadID = -29299 };
struct note { struct note *next; uint32_t p[3]; };
struct queue { pthread_mutex_t m; pthread_cond_t c; struct note *head, **tail; };
static struct queue *queues[1024];
static uint32_t nqueue = 1;
static pthread_mutex_t qlk = PTHREAD_MUTEX_INITIALIZER;
static struct queue *queue_of(uint32_t id) { return id > 0x5100 && id < 0x5100 + nqueue ? queues[id - 0x5100] : NULL; }

static void t_MPCreateQueue(uint32_t *args, struct hres *r)
{
	struct queue *q = calloc(1, sizeof *q);
	pthread_mutex_init(&q->m, NULL);
	pthread_cond_init(&q->c, NULL);
	q->tail = &q->head;
	pthread_mutex_lock(&qlk);
	uint32_t i = 1;
	while (i < nqueue && queues[i]) i++;
	if (i < 1024) { queues[i] = q; if (i == nqueue) nqueue++; P32(A(0)) = 0x5100 + i; }
	pthread_mutex_unlock(&qlk);
	RET(i < 1024 ? 0 : -29298);
}
static void t_MPDeleteQueue(uint32_t *args, struct hres *r)
{
	struct queue *q = queue_of(A(0));
	if (!q) { RET(mpBadID); return; }
	queues[A(0) - 0x5100] = NULL;		// the record stays: a task may still be on its way out of it
	RET(0);
}
static int notify(uint32_t id, uint32_t a, uint32_t b, uint32_t c)
{
	struct queue *q = queue_of(id);
	if (!q) return mpBadID;
	struct note *n = calloc(1, sizeof *n);
	n->p[0] = a, n->p[1] = b, n->p[2] = c;
	pthread_mutex_lock(&q->m);
	*q->tail = n;
	q->tail = &n->next;
	pthread_cond_signal(&q->c);
	pthread_mutex_unlock(&q->m);
	return 0;
}
static void t_MPNotifyQueue(uint32_t *args, struct hres *r) { RET(notify(A(0), A(1), A(2), A(3))); }
static void t_MPWaitOnQueue(uint32_t *args, struct hres *r)
{
	// (queue, void **, void **, void **, duration: ms, or minus microseconds)
	struct queue *q = queue_of(A(0));
	if (!q) { RET(mpBadID); return; }
	int32_t d = (int32_t)A(4);
	int64_t ns = d < 0 ? -(int64_t)d * 1000 : (int64_t)d * 1000000;
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	ns += ts.tv_nsec;
	ts.tv_sec += ns / 1000000000;
	ts.tv_nsec = ns % 1000000000;
	pthread_mutex_lock(&q->m);
	int late = 0;
	while (!q->head && !late) late = d == 0x7fffffff ? pthread_cond_wait(&q->c, &q->m) : d ? pthread_cond_timedwait(&q->c, &q->m, &ts) : 1;
	struct note *n = q->head;
	if (n && !(q->head = n->next)) q->tail = &q->head;
	pthread_mutex_unlock(&q->m);
	if (!n) { RET(mpTimeout); return; }
	for (int i = 0; i < 3; i++) if (A(1 + i)) P32(A(1 + i)) = n->p[i];
	free(n);
	RET(0);
}

struct task { g32 entry, param; uint32_t queue, t1, t2; };
static __thread struct task *me;
static void task_done(uint32_t status)
{
	struct task *t = me;
	me = NULL;
	if (!t) return;
	if (t->queue) notify(t->queue, t->t1, t->t2, status);
	free(t);
}
static void t_task_main(uint32_t *args, struct hres *r)
{
	me = *(struct task **)G2H(A(0));
	gfree(A(0));
	task_done(gcall(me->entry, 1, me->param));
	RET(0);
}
static struct hfn task_main = { .name = "MPTask", .kind = 'R', .fn = t_task_main };
extern void thunk_pthread_create(uint32_t *args, struct hres *r);
extern void thunk_pthread_exit(uint32_t *args, struct hres *r);
static void t_MPCreateTask(uint32_t *args, struct hres *r)
{
	// (entry, parameter, stack size, queue, termination 1, termination 2, options, task *)
	struct task *t = calloc(1, sizeof *t);
	*t = (struct task){ A(0), A(1), A(3), A(4), A(5) };
	g32 box = gmalloc(8), id = gcalloc(1, 4);
	*(struct task **)G2H(box) = t;
	uint32_t a[4] = { id, 0, hfn_stub(&task_main), box };
	thunk_pthread_create(a, r);
	int bad = (int)r->rax;
	if (A(7)) P32(A(7)) = P32(id);
	gfree(id);
	RET(bad ? -29298 : 0);
}
static void t_MPExit(uint32_t *args, struct hres *r) { task_done(A(0)); thunk_pthread_exit(args, r); }
static void t_MPYield(uint32_t *args, struct hres *r) { (void)args; sched_yield(); RET(0); }
static void t_MPProcessors(uint32_t *args, struct hres *r)
{
	(void)args;
	int n = 1;
	size_t s = sizeof n;
	sysctlbyname("hw.activecpu", &n, &s, NULL, 0);
	RET(MIN(n, 8));				// their codecs keep fixed tables of tasks
}

// ---- the Sound Manager's converter ----------------------------------------------------------------
// SoundComponentData, 28 bytes: flags, format, channels.w, bits.w, rate 16.16,
// sample count, buffer, reserved. The extended record (flags bit 14) adds its
// size, its own flags, the buffer's size in bytes and the frame count.
enum { SD_FORMAT = 4, SD_CH = 8, SD_BITS = 10, SD_RATE = 12, SD_COUNT = 16, SD_BUF = 20, SD_XFLAGS = 32, SD_XBYTES = 36, SD_XFRAMES = 40 };
struct conv {
	AudioConverterRef c;
	AudioStreamBasicDescription in, out;
	g32 proc, ref, cell;			// while filling
	int ended, vbr, flush;
	AudioStreamPacketDescription pd;
};
static struct conv *convs[256];
static struct conv *conv_of(uint32_t id) { return id >= 0x5c00 && id < 0x5d00 ? convs[id - 0x5c00] : NULL; }

static int describe(g32 d, AudioStreamBasicDescription *a)
{
	uint32_t f = P32(d + SD_FORMAT);
	int bits = P16(d + SD_BITS);
	memset(a, 0, sizeof *a);
	a->mSampleRate = P32(d + SD_RATE) / 65536.0;
	a->mChannelsPerFrame = P16(d + SD_CH);
	a->mFormatID = kAudioFormatLinearPCM;
	a->mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger;
	switch (f) {
	case 'raw ': bits = 8; a->mFormatFlags = kAudioFormatFlagIsPacked; break;
	case 'twos': a->mFormatFlags |= kAudioFormatFlagIsBigEndian; break;
	case 'NONE': case 0: if (bits == 8) a->mFormatFlags = kAudioFormatFlagIsPacked; else a->mFormatFlags |= kAudioFormatFlagIsBigEndian; break;
	case 'sowt': break;
	case 'in24': bits = 24; a->mFormatFlags |= kAudioFormatFlagIsBigEndian; break;
	case 'in32': bits = 32; a->mFormatFlags |= kAudioFormatFlagIsBigEndian; break;
	case 'fl32': bits = 32; a->mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat; break;
	default: {
		a->mFormatID = f == 'mp4a' ? kAudioFormatMPEG4AAC : f;
		a->mFormatFlags = 0;
		UInt32 s = sizeof *a;
		return AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, NULL, &s, a) ? badFormat : 0;
	}
	}
	a->mBitsPerChannel = (UInt32)bits;
	a->mBytesPerFrame = a->mBytesPerPacket = (UInt32)bits / 8 * a->mChannelsPerFrame;
	a->mFramesPerPacket = 1;
	return a->mBytesPerFrame ? 0 : badFormat;
}
static void t_SoundConverterOpen(uint32_t *args, struct hres *r)
{
	struct conv *v = calloc(1, sizeof *v);
	int i = 0;
	while (i < 256 && convs[i]) i++;
	int e = i == 256 ? -108 : describe(A(0), &v->in);
	if (!e) e = describe(A(1), &v->out);
	if (!e) e = AudioConverterNew(&v->in, &v->out, &v->c);
	LOG("SoundConverterOpen %.4s %g Hz to %.4s %g Hz: %d\n", (char *)&(uint32_t){ htonl(P32(A(0) + SD_FORMAT)) }, v->in.mSampleRate, (char *)&(uint32_t){ htonl(P32(A(1) + SD_FORMAT)) }, v->out.mSampleRate, e);
	if (e) { free(v); if (A(2)) P32(A(2)) = 0; RET(badFormat); return; }
	convs[i] = v;
	P32(A(2)) = 0x5c00 + (uint32_t)i;
	RET(0);
}
static void t_SoundConverterClose(uint32_t *args, struct hres *r)
{
	struct conv *v = conv_of(A(0));
	if (v) { AudioConverterDispose(v->c); convs[A(0) - 0x5c00] = NULL; free(v); }
	RET(v ? 0 : badFormat);
}
static uint32_t max_packet(struct conv *v)
{
	UInt32 n = v->out.mBytesPerPacket, s = sizeof n;
	if (!n) AudioConverterGetProperty(v->c, kAudioConverterPropertyMaximumOutputPacketSize, &s, &n);
	return n ? n : 8192;
}
// CompressionInfo: packet sizes count one channel, a frame counts them all
static void put_cmfa(g32 p, const AudioStreamBasicDescription *d)
{
	int pcm = d->mFormatID == kAudioFormatLinearPCM;
	uint32_t one = d->mChannelsPerFrame ? d->mBytesPerPacket / d->mChannelsPerFrame : 0;
	P32(p) = 20;
	P32(p + 4) = d->mFormatID == kAudioFormatMPEG4AAC ? 'mp4a' : d->mFormatID;
	P16(p + 8) = (uint16_t)(pcm ? 0 : d->mBytesPerPacket ? -1 : -2);
	P16(p + 10) = (uint16_t)d->mFramesPerPacket;
	P16(p + 12) = (uint16_t)one;
	P16(p + 14) = (uint16_t)d->mBytesPerPacket;
	P16(p + 16) = (uint16_t)(d->mBitsPerChannel ? d->mBitsPerChannel / 8 : 2);
	P16(p + 18) = 0;
}
static void t_GetCompressionInfo(uint32_t *args, struct hres *r)
{
	// (compression ID, format, channels.w, bits.w, CompressionInfo *); 3 and 4 are MACE
	uint32_t f = (int16_t)A(0) == 3 ? 'MAC3' : (int16_t)A(0) == 4 ? 'MAC6' : A(1);
	g32 d = gcalloc(1, 28);
	P32(d + SD_FORMAT) = f;
	P16(d + SD_CH) = (uint16_t)A(2);
	P16(d + SD_BITS) = (uint16_t)A(3);
	P32(d + SD_RATE) = 44100u << 16;
	AudioStreamBasicDescription a;
	int e = describe(d, &a);
	gfree(d);
	if (!e) {
		put_cmfa(A(4), &a);
		P32(A(4) + 4) = f;
	}
	LOG("GetCompressionInfo(%d, %.4s, %d, %d): %d\n", (int16_t)A(0), (char *)&(uint32_t){ htonl(f) }, (int16_t)A(2), (int16_t)A(3), e);
	RET(e);
}
// Compression parameters are a list of atoms: size, type, data, big-endian,
// closed by one of type 0. AAC's setup is in 'esds', with the bit rate at 34.
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static void put_be32(uint8_t *p, uint32_t x) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(x >> (24 - 8 * i)); }
static const uint8_t *atom_find(const uint8_t *p, uint32_t type, uint32_t *n)
{
	for (uint32_t at = 0; at < 1 << 16; ) {
		uint32_t z = be32(p + at), t = be32(p + at + 4);
		if (z < 8 || !t) break;
		if (t == type) { *n = z; return p + at; }
		at += z;
	}
	return NULL;
}
static g32 aac_params(struct conv *v)
{
	uint8_t b[600] = { 0 };
	UInt32 n = 512;
	if (AudioConverterGetProperty(v->c, kAudioConverterCompressionMagicCookie, &n, b + 36)) return 0;
	put_be32(b, 12), put_be32(b + 4, 'frma'), put_be32(b + 8, 'mp4a');
	put_be32(b + 12, 12), put_be32(b + 16, 'mp4a');
	put_be32(b + 24, 12 + n), put_be32(b + 28, 'esds');
	put_be32(b + 36 + n, 8);
	return tb_handle_from(b, 36 + n + 8);
}
static void aac_set(struct conv *v, const uint8_t *p)
{
	uint32_t n;
	const uint8_t *e = atom_find(p, 'esds', &n);
	if (!e || n < 38) return;
	UInt32 want = be32(e + 34), s = 0;
	Boolean w;
	if (!want || AudioConverterGetPropertyInfo(v->c, kAudioConverterApplicableEncodeBitRates, &s, &w) || !s) return;
	AudioValueRange *a = malloc(s);
	UInt32 best = 0;
	if (!AudioConverterGetProperty(v->c, kAudioConverterApplicableEncodeBitRates, &s, a))
		for (UInt32 i = 0; i < s / sizeof *a; i++) {
			UInt32 x = (UInt32)MAX(a[i].mMinimum, MIN(a[i].mMaximum, want));
			if (!best || abs((int)(x - want)) < abs((int)(best - want))) best = x;
		}
	free(a);
	OSStatus rc = best ? AudioConverterSetProperty(v->c, kAudioConverterEncodeBitRate, sizeof best, &best) : -1;
	LOG("AAC bit rate %u asked, %u set: %d\n", want, best, rc);
}
static void t_SoundConverterGetInfo(uint32_t *args, struct hres *r)
{
	struct conv *v = conv_of(A(0));
	if (!v) { RET(badFormat); return; }
	switch (A(1)) {
	case 'cmfa':				// CompressionInfo
		put_cmfa(A(2), &v->out);
		RET(0);
		return;
	case 'evaw':				// the parameters, a handle the caller owns
		if (v->out.mFormatID != kAudioFormatMPEG4AAC || !(P32(A(2)) = aac_params(v))) break;
		RET(0);
		return;
	}
	RET(siUnknownInfoType);
}
static void t_SoundConverterSetInfo(uint32_t *args, struct hres *r)
{
	struct conv *v = conv_of(A(0));
	if (!v) { RET(badFormat); return; }
	switch (A(1)) {
	case 'cvbr': v->vbr = A(2) != 0; RET(0); return;
	case 'evaw':
		if (A(2) && v->out.mFormatID == kAudioFormatMPEG4AAC) aac_set(v, G2H(A(2)));
		RET(0);
		return;
	case 'wave': {					// the setup of the sound to be decoded
		uint32_t n;
		const uint8_t *e = A(2) ? atom_find(G2H(A(2)), 'esds', &n) : NULL;
		if (e && n > 12) AudioConverterSetProperty(v->c, kAudioConverterDecompressionMagicCookie, n - 12, e + 12);
		RET(0);
		return;
	}
	}
	RET(siUnknownInfoType);
}
static void t_SoundConverterBeginConversion(uint32_t *args, struct hres *r)
{
	struct conv *v = conv_of(A(0));
	if (v) { AudioConverterReset(v->c); v->ended = 0; }
	RET(v ? 0 : badFormat);
}
enum { moreLater = 'late' };
static OSStatus conv_in(AudioConverterRef c, UInt32 *n, AudioBufferList *io, AudioStreamPacketDescription **desc, void *ud)
{
	(void)c;
	struct conv *v = ud;
	uint32_t unit = v->in.mBytesPerPacket;
	if (!v->ended) {
		P32(v->cell) = 0;
		int more = (uint8_t)gcall(v->proc, 2, v->cell, v->ref);
		g32 d = P32(v->cell);
		if (!more || !d) v->ended = 1;		// "no more" can still name the old data
		else if (P32(d + SD_BUF)) {
			int x = P32(d) >> 14 & 1;
			uint32_t bytes = x && P32(d + SD_XFLAGS) & 1 ? P32(d + SD_XBYTES) : unit ? P32(d + SD_COUNT) / v->in.mFramesPerPacket * unit : 0;
			if (bytes) {
				uint32_t np = unit ? bytes / unit : 1;
				io->mBuffers[0].mData = G2H(P32(d + SD_BUF));
				io->mBuffers[0].mDataByteSize = unit ? np * unit : bytes;
				io->mBuffers[0].mNumberChannels = v->in.mChannelsPerFrame;
				v->pd = (AudioStreamPacketDescription){ 0, 0, bytes };
				if (desc) *desc = unit ? NULL : &v->pd;
				*n = np;
				return 0;
			}
		}
	}
	io->mBuffers[0].mDataByteSize = 0;
	*n = 0;
	return v->flush ? 0 : moreLater;	// 0 would end the stream; the next call brings more
}
static int conv_fill(struct conv *v, g32 out, uint32_t size, g32 bytes, g32 frames, UInt32 *got)
{
	UInt32 np = size / max_packet(v);
	if (v->vbr && !v->out.mBytesPerPacket) np = MIN(np, 1);		// a client that takes varying packets gets one at a time
	if (!np) return notEnoughBufferSpace;
	UInt32 want = np;
	AudioBufferList b = { 1, { { v->out.mChannelsPerFrame, size, G2H(out) } } };
	AudioStreamPacketDescription *pd = calloc(np, sizeof *pd);
	OSStatus e = AudioConverterFillComplexBuffer(v->c, conv_in, v, &np, &b, pd);
	free(pd);
	P32(bytes) = np ? b.mBuffers[0].mDataByteSize : 0;
	P32(frames) = np;				// a packet counts as one frame
	*got = want - np;
	return e && e != moreLater ? badFormat : 0;
}
static void t_SoundConverterFillBuffer(uint32_t *args, struct hres *r)
{
	// (converter, proc, refcon, out, out size, bytes *, frames *, flags *)
	struct conv *v = conv_of(A(0));
	if (!v) { RET(badFormat); return; }
	v->proc = A(1);
	v->ref = A(2);
	v->ended = 0;
	v->cell = gcalloc(1, 4);
	UInt32 lack = 0;
	int e = conv_fill(v, A(3), A(4), A(5), A(6), &lack);
	gfree(v->cell);
	P32(A(7)) = lack ? 1 : 2;			// did not fill the buffer, or has data left over
	RET(e);
}
static void t_SoundConverterEndConversion(uint32_t *args, struct hres *r)
{
	// (converter, out, frames *, bytes *): what the encoder still holds
	struct conv *v = conv_of(A(0));
	P32(A(2)) = P32(A(3)) = 0;
	if (!v) { RET(badFormat); return; }
	UInt32 lack;
	if (A(1) && !v->out.mBytesPerPacket) {
		v->ended = v->flush = 1;
		conv_fill(v, A(1), max_packet(v), A(3), A(2), &lack);
		v->flush = 0;
	}
	RET(0);
}
static void t_SoundConverterGetBufferSizes(uint32_t *args, struct hres *r)
{
	// (converter, wanted bytes, frames *, in bytes *, out bytes *)
	struct conv *v = conv_of(A(0));
	if (!v) { RET(badFormat); return; }
	uint32_t f = v->in.mBytesPerPacket ? A(1) / v->in.mBytesPerPacket * v->in.mFramesPerPacket : A(1);
	if (A(2)) P32(A(2)) = f;
	if (A(3)) P32(A(3)) = A(1);
	if (A(4)) P32(A(4)) = (uint32_t)((uint64_t)f / MAX(v->out.mFramesPerPacket, 1u) + 1) * max_packet(v);
	RET(0);
}
static void t_nosound(uint32_t *args, struct hres *r) { (void)args; RET(siUnknownInfoType); }

// ---- vecLib by its first names ----------------------------------------------------------------------
static FFTSetup setups[64];
static void t_create_fftsetup(uint32_t *args, struct hres *r)
{
	uint32_t i = 1;
	while (i < 64 && setups[i]) i++;
	if (i < 64) setups[i] = vDSP_create_fftsetup(A(0), (FFTRadix)A(1));
	RET(i < 64 && setups[i] ? i : 0);
}
static void t_destroy_fftsetup(uint32_t *args, struct hres *r) { (void)r; if (A(0) && A(0) < 64) { vDSP_destroy_fftsetup(setups[A(0)]); setups[A(0)] = NULL; } }
static DSPSplitComplex split(g32 a) { return (DSPSplitComplex){ G2H(P32(a)), G2H(P32(a + 4)) }; }
static void t_ctoz(uint32_t *args, struct hres *r) { (void)r; DSPSplitComplex z = split(A(2)); vDSP_ctoz(G2H(A(0)), (int32_t)A(1), &z, (int32_t)A(3), A(4)); }
static void t_ztoc(uint32_t *args, struct hres *r) { (void)r; DSPSplitComplex z = split(A(0)); vDSP_ztoc(&z, (int32_t)A(1), G2H(A(2)), (int32_t)A(3), A(4)); }
static void t_fft_zip(uint32_t *args, struct hres *r) { (void)r; DSPSplitComplex z = split(A(1)); if (A(0) < 64 && setups[A(0)]) vDSP_fft_zip(setups[A(0)], &z, (int32_t)A(2), A(3), (FFTDirection)(int32_t)A(4)); }
static void t_fft_zrip(uint32_t *args, struct hres *r) { (void)r; DSPSplitComplex z = split(A(1)); if (A(0) < 64 && setups[A(0)]) vDSP_fft_zrip(setups[A(0)], &z, (int32_t)A(2), A(3), (FFTDirection)(int32_t)A(4)); }
static void t_fft_zop(uint32_t *args, struct hres *r)
{
	(void)r;
	DSPSplitComplex z = split(A(1)), o = split(A(3));
	if (A(0) < 64 && setups[A(0)]) vDSP_fft_zop(setups[A(0)], &z, (int32_t)A(2), &o, (int32_t)A(4), A(5), (FFTDirection)(int32_t)A(6));
}
static void t_dotpr(uint32_t *args, struct hres *r) { (void)r; vDSP_dotpr(G2H(A(0)), (int32_t)A(1), G2H(A(2)), (int32_t)A(3), G2H(A(4)), A(5)); }
static void t_vadd(uint32_t *args, struct hres *r) { (void)r; vDSP_vadd(G2H(A(0)), (int32_t)A(1), G2H(A(2)), (int32_t)A(3), G2H(A(4)), (int32_t)A(5), A(6)); }
static void t_vsmul(uint32_t *args, struct hres *r) { (void)r; vDSP_vsmul(G2H(A(0)), (int32_t)A(1), G2H(A(2)), G2H(A(3)), (int32_t)A(4), A(5)); }

// ---- small calls --------------------------------------------------------------------------------------
extern FILE *gfile_host(g32 g);
static void t_fgetpos(uint32_t *args, struct hres *r)
{
	off_t o = ftello(gfile_host(A(0)));
	if (o >= 0) memcpy(G2H(A(1)), &o, 8);
	RET(o < 0 ? -1 : 0);
}
static void t_fsetpos(uint32_t *args, struct hres *r) { off_t o; memcpy(&o, G2H(A(1)), 8); RET(fseeko(gfile_host(A(0)), o, SEEK_SET)); }
static void t_roundtol(uint32_t *args, struct hres *r) { double d; memcpy(&d, &A(0), 8); RET((int32_t)lround(d)); }
static void t_inet_aton(uint32_t *args, struct hres *r) { RET(inet_aton(G2H(A(0)), G2H(A(1)))); }
static void t_strptime(uint32_t *args, struct hres *r)
{
	// i386 struct tm: nine ints, then a long and a pointer
	struct tm tm = { 0 };
	memcpy(&tm, G2H(A(2)), 36);
	char *e = strptime(G2H(A(0)), G2H(A(1)), &tm);
	if (e) memcpy(G2H(A(2)), &tm, 36);
	RET(e ? A(0) + (uint32_t)(e - (char *)G2H(A(0))) : 0);
}
static void t_tempnam(uint32_t *args, struct hres *r)
{
	char *p = tempnam(A(0) ? G2H(A(0)) : NULL, A(1) ? G2H(A(1)) : NULL);
	g32 g = p ? gmalloc((uint32_t)strlen(p) + 1) : 0;
	if (g) strcpy(G2H(g), p);
	free(p);
	RET(g);
}
static void t_ExitToShell(uint32_t *args, struct hres *r) { (void)args; (void)r; exit(0); }
static void t_self(uint32_t *args, struct hres *r) { RET(A(0)); }		// a UPP is the function itself
static void t_GetCompressionName(uint32_t *args, struct hres *r)
{
	NSString *s = nil;
	AudioStreamBasicDescription a = { .mFormatID = A(0) == 'mp4a' ? kAudioFormatMPEG4AAC : A(0) };
	UInt32 n = sizeof s;
	if (AudioFormatGetProperty(kAudioFormatProperty_FormatName, sizeof a, &a, &n, &s)) s = nil;
	uint8_t *p = G2H(A(1));
	p[0] = 0;
	if (s && CFStringGetPascalString((CFStringRef)s, p, 256, kCFStringEncodingMacRoman)) { RET(0); return; }
	RET(siUnknownInfoType);
}
static id w_FileTypeForType(uint32_t t) { return NSFileTypeForHFSTypeCode(t); }
static void t_LSOpenFromURLSpec(uint32_t *args, struct hres *r)
{
	// LSLaunchURLSpec: application, item URLs, event parameters, flags, refcon
	g32 s = A(0);
	NSURL *app = P32(s) ? hobj_unwrap(P32(s)) : nil;
	NSArray *items = P32(s + 4) ? hobj_unwrap(P32(s + 4)) : nil;
	BOOL ok = [NSWorkspace.sharedWorkspace openURLs:items ?: @[] withApplicationAtURL:app options:NSWorkspaceLaunchDefault configuration:@{} error:NULL] != nil;
	if (A(1)) P32(A(1)) = 0;
	RET(ok ? 0 : -10810);
}

// A deferred task ran once interrupts were back on. Nothing here runs with them
// off, so it runs at once. {link 4, type 2, flags 2, procedure 4, parameter 4}
static void t_DTInstall(uint32_t *args, struct hres *r)
{
	if (!A(0) || !P32(A(0) + 8)) { RET((uint32_t)-1); return; }
	gcall(P32(A(0) + 8), 1, P32(A(0) + 12));
	RET(0);
}
static void t_DTUninstall(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static void t_thread_switch(uint32_t *args, struct hres *r)	// (thread, option, milliseconds)
{
	if (A(1) && A(2)) usleep(A(2) * 1000); else sched_yield();
	RET(0);
}
static struct hfn tbapp[] = {
	R("_DTInstall", t_DTInstall), R("_DTUninstall", t_DTUninstall), R("_thread_switch", t_thread_switch),
	G("_AudioDeviceTranslateTime", AudioDeviceTranslateTime, "i:upp"),
	R("_MPProcessors", t_MPProcessors), R("_MPProcessorsScheduled", t_MPProcessors), R("_MPYield", t_MPYield),
	R("_MPCreateQueue", t_MPCreateQueue), R("_MPDeleteQueue", t_MPDeleteQueue), R("_MPNotifyQueue", t_MPNotifyQueue), R("_MPWaitOnQueue", t_MPWaitOnQueue),
	R("_MPCreateTask", t_MPCreateTask), R("_MPExit", t_MPExit),
	R("_GetCompressionInfo", t_GetCompressionInfo),
	R("_SoundConverterOpen", t_SoundConverterOpen), R("_SoundConverterClose", t_SoundConverterClose),
	R("_SoundConverterGetInfo", t_SoundConverterGetInfo), R("_SoundConverterSetInfo", t_SoundConverterSetInfo),
	R("_SoundConverterBeginConversion", t_SoundConverterBeginConversion), R("_SoundConverterFillBuffer", t_SoundConverterFillBuffer),
	R("_SoundConverterEndConversion", t_SoundConverterEndConversion), R("_SoundConverterGetBufferSizes", t_SoundConverterGetBufferSizes),
	R("_NewSoundConverterFillBufferDataUPP", t_self), R("_NewComponentRoutineUPP", t_self),
	R("_SoundComponentGetInfo", t_nosound), R("_SoundComponentSetInfo", t_nosound), R("_SoundComponentGetSourceData", t_nosound), R("_SoundComponentStopSource", t_nosound),
	R("_create_fftsetup", t_create_fftsetup), R("_destroy_fftsetup", t_destroy_fftsetup), R("_ctoz", t_ctoz), R("_ztoc", t_ztoc),
	R("_fft_zip", t_fft_zip), R("_fft_zrip", t_fft_zrip), R("_fft_zop", t_fft_zop), R("_dotpr", t_dotpr), R("_vadd", t_vadd), R("_vsmul", t_vsmul),
	R("_fgetpos", t_fgetpos), R("_fsetpos", t_fsetpos), R("_roundtol", t_roundtol), R("_inet_aton", t_inet_aton), R("_strptime", t_strptime), R("_tempnam", t_tempnam),
	R("_ExitToShell", t_ExitToShell), R("_GetCompressionName", t_GetCompressionName), R("_LSOpenFromURLSpec", t_LSOpenFromURLSpec),
	G("_NSIntersectionRect", CGRectIntersection, "R:RR"), G("_NSFileTypeForHFSTypeCode", w_FileTypeForType, "o:u"),
	R("_HideFloatingWindows", t_no), R("_MoveWindow", t_no), R("_SizeWindow", t_no), R("_FSpCreateResFile", t_no),
};
void thunks_tbapp_init(void)
{
	if (macho_quicktime_root()) OVERRIDE(tbapp);
}
