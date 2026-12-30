// An NSWindow made and shown from another thread: AppKit makes windows on
// the main thread only, so the messages go there; the main thread runs its
// run loop meanwhile, as a program in its event loop does.
typedef struct { float x, y, w, h; } NSRect;
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern int pthread_create(void **thread, const void *attr, void *(*start)(void *), void *arg);
extern int pthread_join(void *thread, void **result);
extern int CFRunLoopRunInMode(const void *mode, double seconds, unsigned char once);
extern const void *kCFRunLoopDefaultMode;

static volatile int done;

#define SEL(s) sel_registerName(s)

static void *on_thread(void *unused)
{
	NSRect frame = { 100, 100, 200, 100 };
	void *cls = NSClassFromString(CFStringCreateWithCString(0, "NSWindow", 0x08000100));
	void *window = objc_msgSend(objc_msgSend(cls, SEL("alloc")), SEL("initWithContentRect:styleMask:backing:defer:"),
				    frame, 0u, 2u, (unsigned char)0);
	if (!window) return 0;
	objc_msgSend(window, SEL("orderFront:"), (void *)0);
	objc_msgSend(window, SEL("close"));
	done = 1;
	return (void *)1;
}

int main(void)
{
	void *thread = 0, *result = 0;
	if (pthread_create(&thread, 0, on_thread, 0)) return 1;
	for (int i = 0; i < 200 && !done; i++) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, 1);
	if (!done || pthread_join(thread, &result)) return 3;
	return result == (void *)1 ? 0 : 2;
}
