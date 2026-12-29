// Text Input Sources from a thread that is not the main thread: macOS 26
// stops a process that asks there, so the bridge asks on the main thread
// (which waits in ReceiveNextEvent here, as a game's does).
extern void *TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void);
extern void *TISCopyCurrentKeyboardLayoutInputSource(void);
extern void *TISGetInputSourceProperty(void *, const void *);
extern const void *kTISPropertyInputSourceID;
extern void *NSApplicationLoad(void);
extern long ReceiveNextEvent(unsigned long count, const void *types, double timeout, unsigned char pull, void **event);
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern void CFRelease(const void *);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, void **);
extern void ShowWindow(void *);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern void *CFStringCreateWithCString(void *, const char *, unsigned);

static volatile int done, ok;

static void *ask(void *arg)
{
	(void)arg;
	void *a = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
	void *b = TISCopyCurrentKeyboardLayoutInputSource();
	ok = a && b && TISGetInputSourceProperty(a, kTISPropertyInputSourceID);
	if (a) CFRelease(a);
	if (b) CFRelease(b);
	done = 1;
	return 0;
}

int main(void)
{
	NSApplicationLoad();
	void *app = objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, "NSApplication", 0x08000100)), sel_registerName("sharedApplication"));
	short rect[4] = { 100, 100, 300, 400 };
	void *w, *t, *e;
	if (CreateNewWindow(6, 0, rect, &w)) return 4;
	ShowWindow(w);
	objc_msgSend(w, sel_registerName("makeKeyAndOrderFront:"), 0);
	objc_msgSend(app, sel_registerName("activateIgnoringOtherApps:"), 1);
	for (int i = 0; i < 20; i++) ReceiveNextEvent(0, 0, 0.01, 1, &e);
	if (pthread_create(&t, 0, ask, 0)) return 1;
	for (int i = 0; i < 500 && !done; i++) ReceiveNextEvent(0, 0, 0.01, 1, &e);
	return !done ? 2 : ok ? 0 : 3;
}
