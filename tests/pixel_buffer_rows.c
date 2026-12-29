// Rows of a pixel buffer as an i386-era movie reader expects them: 720 pixels
// of 2vuy (2 bytes each) in rows of 1440 bytes, so that bytes per row x height
// fits a buffer of width x 2 x height. The host pads these rows to 64 bytes
// (1472); the guest must see packed rows, and what it writes must reach the
// right pixel of the host buffer and come back.
extern int CVPixelBufferCreate(const void *, unsigned long w, unsigned long h, unsigned format, const void *attributes, void **out);
extern int CVPixelBufferLockBaseAddress(void *, unsigned long long flags), CVPixelBufferUnlockBaseAddress(void *, unsigned long long flags);
extern void *CVPixelBufferGetBaseAddress(void *);
extern unsigned long CVPixelBufferGetBytesPerRow(void *), CVPixelBufferGetHeight(void *);
extern const void *kCFTypeDictionaryKeyCallBacks, *kCFTypeDictionaryValueCallBacks;
extern void *CFDictionaryCreateMutable(const void *, long, const void *, const void *);
extern void CFDictionarySetValue(void *, const void *, const void *);
extern void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *CFNumberCreate(const void *, long type, const void *value);

enum { yuv = '2vuy', bgra = 'BGRA', read_only = 1, w = 720, h = 480, int_type = 9, utf8 = 0x08000100 };

int main(void)
{
	// rows padded to 64 bytes, as a decoder gives them
	int align = 64;
	void *attrs = CFDictionaryCreateMutable(0, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(attrs, CFStringCreateWithCString(0, "BytesPerRowAlignment", utf8), CFNumberCreate(0, int_type, &align));
	void *pb = 0;
	if (CVPixelBufferCreate(0, w, h, yuv, attrs, &pb) || !pb) return 1;
	unsigned long row = CVPixelBufferGetBytesPerRow(pb);
	if (CVPixelBufferGetHeight(pb) != h) return 2;
	if (row < w * 2 || row * h > w * 2 * h) return 3;		// the movie reader's own check
	if (CVPixelBufferLockBaseAddress(pb, 0)) return 4;
	if (CVPixelBufferGetBytesPerRow(pb) != row) return 5;		// the same stride while locked
	unsigned char *p = CVPixelBufferGetBaseAddress(pb);
	if (!p) return 6;
	p[row * (h - 1) + w * 2 - 1] = 0x5a;				// the last byte of the last pixel
	p[row * 1] = 0xa5;						// the first byte of row 1
	if (CVPixelBufferUnlockBaseAddress(pb, 0) || CVPixelBufferLockBaseAddress(pb, read_only)) return 7;
	p = CVPixelBufferGetBaseAddress(pb);
	if (!p || p[row * (h - 1) + w * 2 - 1] != 0x5a || p[row] != 0xa5) return 8;
	if (CVPixelBufferUnlockBaseAddress(pb, read_only)) return 9;

	// BGRA rows of 16 pixels are 64 bytes on both sides: no change
	void *small = 0;
	if (CVPixelBufferCreate(0, 16, 8, bgra, 0, &small) || !small) return 10;
	if (CVPixelBufferGetBytesPerRow(small) != 64) return 11;
	return 0;
}
