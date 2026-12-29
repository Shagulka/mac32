// A Carbon game sets a custom cursor before its final window becomes key.
// Exercise both orders, then move the window instead of warping the user's mouse.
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

extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);
static void *set_cursor(void *cursor)
{
	send(cursor, "set");
	return 0;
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
	void *a, *b;
	if (CreateNewWindow(6, 1u << 9, rect, &a) || CreateNewWindow(6, 1u << 9, rect, &b)) return 2;
	void *cursor = cls("NSCursor"), *cross = send(cursor, "crosshairCursor"), *arrow = send(cursor, "arrowCursor");
	SelectWindow(a);
	pump();
	if (!check(app, a, arrow, 1)) return 3;
	void *thread, *result;
	if (pthread_create(&thread, 0, set_cursor, cross) || pthread_join(thread, &result)) return 9;
	for (int i = 0; i < 3; i++) {
		SelectWindow(b);
		if (!check(app, b, cross, 1)) return 4;
		SelectWindow(a);
		send(cross, "set");
		if (!check(app, a, cross, 1)) return 5;
	}
	DisposeWindow(b);
	MoveWindowStructure(a, x + 400, y);
	send(cross, "set");
	if (!check(app, a, arrow, 0)) return 6;
	if (!check(app, a, cross, 1)) return 7;
	// A queued worker update must not override the newer main-thread request.
	if (pthread_create(&thread, 0, set_cursor, cross) || pthread_join(thread, &result)) return 10;
	send(arrow, "set");
	pump();
	if (send(cursor, "currentCursor") != arrow) return 8;
	DisposeWindow(a);
	return 0;
}
