// A program with a Cocoa window and no Carbon window sets a cursor and holds
// the pointer still, as SDL does. The cursor code for Carbon windows looks for
// the key window among its own, and there are none.
typedef struct { float x, y, w, h; } NSRect;
extern void *NSApplicationLoad(void);
extern int CGAssociateMouseAndMouseCursorPosition(int);
extern long ReceiveNextEvent(unsigned long, const void *, double, unsigned char, void **);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *CFStringCreateWithCString(void *, const char *, unsigned);
extern void *objc_msgSend(void *, void *, ...);
#define send(o,s) objc_msgSend(o, sel_registerName(s))

static void *cls(const char *name) { return NSClassFromString(CFStringCreateWithCString(0, name, 0x08000100)); }

static void pump(void)
{
	void *e;
	for (int i = 0; i < 20; i++) ReceiveNextEvent(0, 0, 0.005, 1, &e);
}

int main(void)
{
	NSApplicationLoad();
	void *app = send(cls("NSApplication"), "sharedApplication");
	const NSRect r = { 200, 200, 300, 200 };
	void *w = ((void *(*)(void *, void *, NSRect, unsigned, unsigned, unsigned char))objc_msgSend)(
		send(cls("NSWindow"), "alloc"), sel_registerName("initWithContentRect:styleMask:backing:defer:"), r, 1, 2, 0);
	if (!w) return 1;
	for (int i = 0; i < 30 && send(app, "keyWindow") != w; i++) {
		objc_msgSend(app, sel_registerName("activateIgnoringOtherApps:"), 1);
		objc_msgSend(w, sel_registerName("makeKeyAndOrderFront:"), 0);
		pump();
	}
	if (send(app, "keyWindow") != w) return 2;
	send(send(cls("NSCursor"), "crosshairCursor"), "set");
	CGAssociateMouseAndMouseCursorPosition(0);
	pump();
	CGAssociateMouseAndMouseCursorPosition(1);
	pump();
	return 0;
}
