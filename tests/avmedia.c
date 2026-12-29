// CoreMedia and CoreVideo as a movie reader uses them: CMTime by value
// (arguments and hidden-pointer results), kCMTimeZero, and a pixel buffer
// whose base address the program reads and writes between lock and unlock.
typedef struct { long long value; int timescale; unsigned flags; long long epoch; } CMTime;
typedef struct { CMTime start, duration; } CMTimeRange;
extern CMTimeRange CMTimeRangeMake(CMTime start, CMTime duration);
extern int CMTimeCompare(CMTime, CMTime);
extern double CMTimeGetSeconds(CMTime);
extern const CMTime kCMTimeZero;
extern int CVPixelBufferCreate(const void *, unsigned long w, unsigned long h, unsigned format, const void *attributes, void **out);
extern int CVPixelBufferLockBaseAddress(void *, unsigned long long flags), CVPixelBufferUnlockBaseAddress(void *, unsigned long long flags);
extern void *CVPixelBufferGetBaseAddress(void *);
extern unsigned long CVPixelBufferGetBytesPerRow(void *), CVPixelBufferGetHeight(void *), CVPixelBufferGetTypeID(void);
extern unsigned long CFGetTypeID(const void *);

enum { valid = 1, bgra = 'BGRA', read_only = 1 };

int main(void)
{
	CMTime three = { 30, 10, valid, 0 }, two = { 20, 10, valid, 0 };
	CMTimeRange range = CMTimeRangeMake(three, two);
	if (range.start.value != 30 || range.duration.value != 20 || range.duration.timescale != 10) return 1;
	if (CMTimeCompare(three, two) != 1 || CMTimeCompare(two, three) != -1 || CMTimeCompare(two, two)) return 2;
	if (CMTimeGetSeconds(three) != 3.0) return 3;
	if (kCMTimeZero.value || kCMTimeZero.timescale != 1 || !(kCMTimeZero.flags & valid)) return 4;

	void *pb = 0;
	if (CVPixelBufferCreate(0, 16, 8, bgra, 0, &pb) || !pb || CFGetTypeID(pb) != CVPixelBufferGetTypeID()) return 5;
	if (CVPixelBufferGetHeight(pb) != 8 || CVPixelBufferGetBytesPerRow(pb) < 64) return 6;
	if (CVPixelBufferGetBaseAddress(pb)) return 7;			// not locked
	if (CVPixelBufferLockBaseAddress(pb, 0)) return 8;
	unsigned char *p = CVPixelBufferGetBaseAddress(pb);
	if (!p) return 9;
	p[CVPixelBufferGetBytesPerRow(pb) * 7 + 63] = 0x5a;		// the last byte of the last pixel
	if (CVPixelBufferUnlockBaseAddress(pb, 0) || CVPixelBufferLockBaseAddress(pb, read_only)) return 10;
	p = CVPixelBufferGetBaseAddress(pb);
	if (!p || p[CVPixelBufferGetBytesPerRow(pb) * 7 + 63] != 0x5a) return 11;
	if (CVPixelBufferUnlockBaseAddress(pb, read_only)) return 12;
	return 0;
}
