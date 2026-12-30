// A Carbon game makes a new window for each display mode and does not set
// its cursor again. The cursor it asked for must be there in the new window,
// whether the old window goes after the new one is made or before.
extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned, unsigned, const short *, void **);
extern void SelectWindow(void *), DisposeWindow(void *);
extern int MoveWindowStructure(void *, short, short);
extern int HIGetMousePosition(unsigned, void *, float *);
extern long ReceiveNextEvent(unsigned long, const void *, double, unsigned char, void **);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern void *CFStringCreateWithCString(void *, const char *, unsigned);
#define send(o,s) objc_msgSend(o, sel_registerName(s))

static void *cls(const char *name) { return NSClassFromString(CFStringCreateWithCString(0, name, 0x08000100)); }
static void pump(void)
{
	void *e;
	for (int i = 0; i < 20; i++) ReceiveNextEvent(0, 0, 0.005, 1, &e);
}

// A fullscreen Space transition may still be moving focus and the pointer.
// Wait for the test window at the pointer before checking the cursor.
static int check(void *app, void *window, void *wanted, int inside)
{
	for (int i = 0; i < 15; i++) {
		pump();
		float p[2];
		if (send(app, "keyWindow") != window) {
			objc_msgSend(app, sel_registerName("activateIgnoringOtherApps:"), 1);
			SelectWindow(window);
			continue;
		}
		if (HIGetMousePosition(1, 0, p)) return 0;
		MoveWindowStructure(window, p[0] + (inside ? -150 : 250), p[1] - 100);
		pump();
		if (send(app, "keyWindow") == window && send(cls("NSCursor"), "currentCursor") == wanted) return 1;
	}
	return 0;
}

int main(void)
{
	NSApplicationLoad();
	void *app = send(cls("NSApplication"), "sharedApplication");
	objc_msgSend(app, sel_registerName("activateIgnoringOtherApps:"), 1);
	pump();
	float p[2];
	if (HIGetMousePosition(1, 0, p)) return 1;
	short x = p[0] - 150, y = p[1] - 100;
	short rect[] = { y, x, y + 200, x + 300 };
	void *a, *b, *c, *d;
	void *cursor = cls("NSCursor"), *cross = send(cursor, "crosshairCursor"), *arrow = send(cursor, "arrowCursor");
	if (CreateNewWindow(6, 1u << 9, rect, &a)) return 2;
	SelectWindow(a);
	send(cross, "set");
	if (!check(app, a, cross, 1)) return 3;
	// the new window first, then the old one goes
	if (CreateNewWindow(6, 1u << 9, rect, &b)) return 2;
	DisposeWindow(a);
	SelectWindow(b);
	if (!check(app, b, cross, 1)) return 4;
	// the only window goes, then the new one is made
	DisposeWindow(b);
	pump();
	if (CreateNewWindow(6, 1u << 9, rect, &c)) return 2;
	SelectWindow(c);
	if (!check(app, c, cross, 1)) return 5;
	// a request made while there is no window is the one that counts
	DisposeWindow(c);
	pump();
	send(arrow, "set");
	if (CreateNewWindow(6, 1u << 9, rect, &d)) return 2;
	SelectWindow(d);
	if (!check(app, d, arrow, 1)) return 6;
	if (send(cursor, "currentCursor") != arrow) return 7;
	DisposeWindow(d);
	return 0;
}
