// Objective-C messages with a float argument and float results, as Feral's
// performance overlay sends them to measure its font (Deus Ex: Human
// Revolution, 0xc6c0d0): [NSFont fontWithName:size:] with the size as a 4-byte
// float, then xHeight, ascender, descender and leading through
// objc_msgSend_fpret (the result in st0). The host's CGFloat is a double;
// a real double argument (numberWithDouble:) stays 8 bytes.
extern void *dlopen(const char *, int);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern void *msg_font(void *, void *, const void *, float) __asm__("_objc_msgSend");
extern float msg_float(void *, void *) __asm__("_objc_msgSend_fpret");
extern void *msg_double(void *, void *, double) __asm__("_objc_msgSend");
extern double msg_dbl(void *, void *) __asm__("_objc_msgSend_fpret");
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);

#define SEL(s) sel_registerName(s)
#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

int main(void)
{
	if (!dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", 1)) return 1;
	void *NSFont = NSClassFromString(STR("NSFont"));
	void *font = msg_font(NSFont, SEL("fontWithName:size:"), STR("Monaco"), 12.0f);
	if (!font) return 2;
	float size = msg_float(font, SEL("pointSize"));
	if (size < 11.9f || size > 12.1f) return 3;
	float x = msg_float(font, SEL("xHeight"));
	float ascender = msg_float(font, SEL("ascender"));
	float descender = msg_float(font, SEL("descender"));
	float leading = msg_float(font, SEL("leading"));
	if (x <= 0 || x >= 12) return 4;
	if (ascender <= 0 || ascender > 24) return 5;
	if (descender >= 0 || descender < -12) return 6;
	if (leading < 0 || leading > 12) return 7;
	// The overlay's line height: 0 makes it skip every line.
	if (ascender - descender + leading < 12) return 8;

	// A real double (NSTimeInterval, numberWithDouble:) is still 8 bytes.
	void *number = msg_double(NSClassFromString(STR("NSNumber")), SEL("numberWithDouble:"), 1234.5678);
	if (!number || msg_dbl(number, SEL("doubleValue")) != 1234.5678) return 9;
	return 0;
}
