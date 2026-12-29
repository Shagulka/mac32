// An NSOpenGLContext attached to a window's view, made current and updated
// from another thread, as DXHR's render thread does: AppKit traps unless
// update runs on the main thread.
typedef struct { float x, y, w, h; } HIRect;
extern int HIWindowCreate(unsigned cls, const int *attributes, const void *def, unsigned space, const HIRect *, void **);
extern void *HIViewGetRoot(void *);
extern void DisposeWindow(void *);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern int pthread_create(void **thread, const void *attr, void *(*start)(void *), void *arg);
extern int pthread_join(void *thread, void **result);

#define SEL(s) sel_registerName(s)
static void *new_object(const char *cls) { return objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, cls, 0x08000100)), SEL("alloc")); }

static void *on_thread(void *context)
{
	objc_msgSend(context, SEL("makeCurrentContext"));
	objc_msgSend(context, SEL("update"));
	objc_msgSend(context, SEL("flushBuffer"));
	return (void *)1;
}

static const HIRect bounds = { 100, 100, 320, 200 };

int main(void)
{
	void *window = 0;
	int none[] = { 0 };
	if (HIWindowCreate(2, none, 0, 2, &bounds, &window) || !window) return 1;	// plain window
	static const unsigned attributes[] = { 8, 24, 11, 8, 73, 0 };		// color 24, alpha 8, accelerated
	void *format = objc_msgSend(new_object("NSOpenGLPixelFormat"), SEL("initWithAttributes:"), attributes);
	if (!format) return 2;
	void *context = objc_msgSend(new_object("NSOpenGLContext"), SEL("initWithFormat:shareContext:"), format, (void *)0);
	if (!context) return 3;
	objc_msgSend(context, SEL("setView:"), HIViewGetRoot(window));
	void *thread = 0, *result = 0;
	if (pthread_create(&thread, 0, on_thread, context) || pthread_join(thread, &result) || result != (void *)1) return 4;
	objc_msgSend(context, SEL("clearDrawable"));
	DisposeWindow(window);
	return 0;
}
