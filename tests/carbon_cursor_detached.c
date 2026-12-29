// A game in mouse-look holds the pointer still
// (CGAssociateMouseAndMouseCursorPosition(false)). Its cursor must stay, also
// when the held pointer is outside its window, as after an app switch in
// windowed mode; when the pointer is free again, outside the window is the
// arrow.
extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned, unsigned, const short *, void **);
extern void SelectWindow(void *), DisposeWindow(void *);
extern int MoveWindowStructure(void *, short, short);
extern int HIGetMousePosition(unsigned, void *, float *);
extern int CGAssociateMouseAndMouseCursorPosition(int);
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

// Moves the window so that the pointer is inside it or beside it, then waits
// for the cursor.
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
	void *w;
	void *cursor = cls("NSCursor"), *cross = send(cursor, "crosshairCursor"), *arrow = send(cursor, "arrowCursor");
	if (CreateNewWindow(6, 1u << 9, rect, &w)) return 2;
	SelectWindow(w);
	send(cross, "set");
	if (!check(app, w, cross, 1)) return 3;
	// held still, outside the window: the game's cursor
	CGAssociateMouseAndMouseCursorPosition(0);
	int held = check(app, w, cross, 0);
	CGAssociateMouseAndMouseCursorPosition(1);		// always give the pointer back
	if (!held) return 4;
	// free again, outside the window: the arrow
	if (!check(app, w, arrow, 0)) return 5;
	DisposeWindow(w);
	return 0;
}
