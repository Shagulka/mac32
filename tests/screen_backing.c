// -[NSScreen convertRectToBacking:] through objc_msgSend_stret: an NSRect
// argument (four floats on i386) and an NSRect result through a hidden
// pointer. Deus Ex: Human Revolution asks this when it scales the mouse
// position and when it switches to fullscreen.
typedef struct { float x, y, w, h; } NSRect;

extern void *NSApplicationLoad(void);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern void objc_msgSend_stret(void);
extern void *CFStringCreateWithCString(void *, const char *, unsigned);
extern long CFArrayGetCount(void *);
extern void *CFArrayGetValueAtIndex(void *, long);
typedef NSRect (*RectToRect)(void *, void *, NSRect);	// hidden result pointer, popped by the callee
typedef float (*ScaleFn)(void *, void *);

int main(void)
{
	NSApplicationLoad();
	void *screens = objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, "NSScreen", 0x08000100)),
				     sel_registerName("screens"));
	if (!screens || CFArrayGetCount(screens) < 1) return 1;
	void *screen = CFArrayGetValueAtIndex(screens, 0);
	float scale = ((ScaleFn)objc_msgSend)(screen, sel_registerName("backingScaleFactor"));
	if (scale < 1.0f) return 2;
	NSRect in = { 10, 20, 300, 200 }, out = { 0, 0, 0, 0 };
	out = ((RectToRect)objc_msgSend_stret)(screen, sel_registerName("convertRectToBacking:"), in);
	if (out.w != in.w * scale || out.h != in.h * scale || out.x != in.x * scale) return 3;
	return 0;
}
