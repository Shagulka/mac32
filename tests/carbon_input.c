// Cocoa input reaches Carbon handlers: a program that waits in
// ReceiveNextEvent gets mouse and key events on its window's event target, as
// 32-bit AppKit delivered them, with the parameters in their i386 sizes
// (HIPoint as two floats, WindowRef as 4 bytes).
typedef void *WindowRef;
typedef struct { unsigned cls, kind; } EventTypeSpec;
typedef struct { float x, y; } NSPoint;

extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, WindowRef *);
extern void ShowWindow(WindowRef), DisposeWindow(WindowRef);
extern void *GetWindowEventTarget(WindowRef);
extern int InstallEventHandler(void *target, void *handler, unsigned long n, const EventTypeSpec *, void *ud, void **ref);
extern unsigned GetEventClass(void *), GetEventKind(void *);
extern int GetEventParameter(void *, unsigned name, unsigned type, unsigned *actual, unsigned long size,
	unsigned long *outSize, void *data);
extern long ReceiveNextEvent(unsigned long count, const void *types, double timeout, unsigned char pull, void **event);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern long objc_msgSend_long(void *, void *) __asm__("_objc_msgSend");
extern void *CFStringCreateWithCString(void *, const char *, unsigned);

typedef void *(*MouseEventFn)(void *, void *, unsigned long type, NSPoint, unsigned long flags, double time,
	long window, void *context, long number, long clicks, float pressure);
typedef void *(*KeyEventFn)(void *, void *, unsigned long type, NSPoint, unsigned long flags, double time,
	long window, void *context, void *chars, void *raw, unsigned char repeat, unsigned short code);

static struct { int mouse, key; float x, y; unsigned short button; WindowRef window; unsigned code; char ch; } got;

static int on_event(void *call, void *event, void *ud)
{
	(void)call; (void)ud;
	unsigned long n = 0;
	if (GetEventClass(event) == 'mous' && GetEventKind(event) == 1) {
		float p[2];
		if (GetEventParameter(event, 'mloc', 'hipt', 0, sizeof p, &n, p) || n != 8) return -1;
		got.x = p[0]; got.y = p[1];
		if (GetEventParameter(event, 'mbtn', 'mbtn', 0, 2, 0, &got.button)) return -1;
		if (GetEventParameter(event, 'wind', 'wind', 0, 4, &n, &got.window) || n != 4) return -1;
		got.mouse++;
		return 0;
	}
	if (GetEventClass(event) == 'keyb' && GetEventKind(event) == 1) {
		if (GetEventParameter(event, 'kcod', 'magn', 0, 4, 0, &got.code)) return -1;
		if (GetEventParameter(event, 'kchr', 'TEXT', 0, 1, 0, &got.ch)) return -1;
		got.key++;
		return 0;
	}
	return -9874;	// eventNotHandledErr
}

static void *cls(const char *name) { return NSClassFromString(CFStringCreateWithCString(0, name, 0x08000100)); }

static int pump(int *counter)
{
	void *e;
	for (int i = 0; i < 50 && !*counter; i++) ReceiveNextEvent(0, 0, 0.02, 1, &e);
	return *counter;
}

int main(void)
{
	NSApplicationLoad();
	void *app = objc_msgSend(cls("NSApplication"), sel_registerName("sharedApplication"));
	short rect[4] = { 100, 100, 300, 400 };
	WindowRef w;
	if (CreateNewWindow(6, 0, rect, &w) || !w) return 1;
	ShowWindow(w);
	EventTypeSpec types[2] = { { 'mous', 1 }, { 'keyb', 1 } };
	if (InstallEventHandler(GetWindowEventTarget(w), on_event, 2, types, 0, 0)) return 2;
	long number = objc_msgSend_long(w, sel_registerName("windowNumber"));

	NSPoint at = { 50, 60 };
	void *down = ((MouseEventFn)objc_msgSend)(cls("NSEvent"),
		sel_registerName("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
		1 /* left mouse down */, at, 0, 0.0, number, 0, 0, 1, 1.0f);
	if (!down) return 3;
	objc_msgSend(app, sel_registerName("postEvent:atStart:"), down, 0);
	if (!pump(&got.mouse)) return 4;
	if (got.button != 1 || got.window != w || got.x != got.x || got.y != got.y) return 5;

	void *a = CFStringCreateWithCString(0, "a", 0x08000100);
	void *key = ((KeyEventFn)objc_msgSend)(cls("NSEvent"),
		sel_registerName("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
		10 /* key down */, at, 0, 0.0, number, 0, a, a, 0, 0 /* kVK_ANSI_A */);
	if (!key) return 6;
	objc_msgSend(app, sel_registerName("postEvent:atStart:"), key, 0);
	if (!pump(&got.key)) return 7;
	if (got.code != 0 || got.ch != 'a') return 8;
	DisposeWindow(w);
	return 0;
}
