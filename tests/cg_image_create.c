// CoreGraphics with CGFloat arrays and transforms (floats on i386):
// CGImageCreate with a decode array, paths through a transform, line dashes,
// and ImageIO's property names.
typedef struct { float x, y, w, h; } CGRect;
typedef struct { float a, b, c, d, tx, ty; } CGAffineTransform;
extern void *CGColorSpaceCreateDeviceRGB(void);
extern void *CGDataProviderCreateWithData(void *info, const void *data, unsigned long size, void *release);
extern void *CGImageCreate(unsigned long w, unsigned long h, unsigned long bpc, unsigned long bpp, unsigned long row,
			   void *space, unsigned info, void *provider, const float *decode, unsigned char interpolate, int intent);
extern void *CGBitmapContextCreate(void *data, unsigned long w, unsigned long h, unsigned long bpc, unsigned long row, void *space, unsigned info);
extern void CGContextDrawImage(void *, CGRect, void *);
extern void CGContextSetLineDash(void *, float phase, const float *lengths, unsigned long count);
extern void *CGPathCreateMutable(void);
extern void CGPathMoveToPoint(void *, const CGAffineTransform *, float, float);
extern void CGPathAddLineToPoint(void *, const CGAffineTransform *, float, float);
extern void CGPathAddArcToPoint(void *, const CGAffineTransform *, float, float, float, float, float);
extern CGRect CGPathGetBoundingBox(void *);
extern const void *kCGImagePropertyTIFFDictionary, *kCGImageDestinationLossyCompressionQuality;
extern long CFStringGetLength(const void *);

enum { premultiplied_last = 1 };

int main(void)
{
	// one opaque pixel, red, drawn through an inverting decode array: cyan
	static const unsigned char pixel[4] = { 255, 0, 0, 255 };
	static const float invert[8] = { 1, 0, 1, 0, 1, 0, 0, 1 };
	void *space = CGColorSpaceCreateDeviceRGB();
	void *provider = CGDataProviderCreateWithData(0, pixel, sizeof pixel, 0);
	void *image = CGImageCreate(1, 1, 8, 32, 4, space, premultiplied_last, provider, invert, 0, 0);
	if (!image) return 1;
	unsigned char out[4] = { 0 };
	void *context = CGBitmapContextCreate(out, 1, 1, 8, 4, space, premultiplied_last);
	CGRect all = { 0, 0, 1, 1 };
	CGContextDrawImage(context, all, image);
	if (out[0] > 8 || out[1] < 247 || out[2] < 247) return 2;

	static const float dash[2] = { 3, 1 };
	CGContextSetLineDash(context, 0.5f, dash, 2);

	static const CGAffineTransform shift = { 1, 0, 0, 1, 10, 20 };
	void *path = CGPathCreateMutable();
	CGPathMoveToPoint(path, &shift, 0, 0);
	CGPathAddLineToPoint(path, &shift, 5, 5);
	CGPathAddArcToPoint(path, 0, 15, 25, 15, 35, 2);
	CGRect box = CGPathGetBoundingBox(path);
	if (box.x != 10 || box.y != 20 || box.w < 4.9f || box.h < 4.9f) return 3;

	if (CFStringGetLength(kCGImagePropertyTIFFDictionary) < 4 || CFStringGetLength(kCGImageDestinationLossyCompressionQuality) < 4) return 4;
	return 0;
}
