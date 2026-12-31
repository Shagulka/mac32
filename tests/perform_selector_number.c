// performSelector:withObject: with a method that takes a number: SDL 2 sets a
// window's style this way. The number must arrive as it is, and an object still
// as an object.
extern int printf(const char *, ...);
extern void *NSClassFromString(const void *);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
#define SEL_(s) sel_registerName(s)
#define MSG(o, s, ...) objc_msgSend(o, SEL_(s), ##__VA_ARGS__)
static const void *str(const char *s) { return CFStringCreateWithCString(0, s, 0x600); }

int main(void)
{
	int fail = 0;
	MSG(NSClassFromString(str("NSApplication")), "sharedApplication");
	void *win = MSG(MSG(NSClassFromString(str("NSWindow")), "alloc"), "init");
	static const unsigned styles[] = { 0, 1, 15, 0 };
	for (int i = 0; i < 4; i++) {
		MSG(win, "performSelector:withObject:", SEL_("setStyleMask:"), (void *)styles[i]);
		unsigned got = (unsigned)MSG(win, "styleMask");
		if (got != styles[i]) fail = 1, printf("style %u became %u\n", styles[i], got);
	}
	const void *title = str("A title");
	MSG(win, "performSelector:withObject:", SEL_("setTitle:"), title);
	if (!((unsigned)MSG(MSG(win, "title"), "isEqualToString:", title) & 0xff)) fail = 1, printf("the title is wrong\n");
	return fail;
}
