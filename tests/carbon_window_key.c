// A Carbon window without a title bar can be the active window: SelectWindow
// activates it, and keys go to it. (A borderless Cocoa window refuses key
// status unless it says otherwise.)
typedef void *WindowRef;
extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, WindowRef *);
extern int ChangeWindowAttributes(WindowRef, unsigned on, unsigned off);
extern void DisposeWindow(WindowRef);
extern void *sel_registerName(const char *);
extern signed char objc_msgSend_bool(void *, void *) __asm__("_objc_msgSend");

int main(void)
{
	NSApplicationLoad();
	short rect[4] = { 100, 100, 300, 400 };
	WindowRef plain, titled;
	if (CreateNewWindow(6, 1u << 9, rect, &plain) || !plain) return 1;	// kWindowNoTitleBarAttribute
	if (!objc_msgSend_bool(plain, sel_registerName("canBecomeKeyWindow"))) return 2;
	if (!objc_msgSend_bool(plain, sel_registerName("canBecomeMainWindow"))) return 3;
	// a window that loses its title bar later (the game does this for fullscreen)
	if (CreateNewWindow(6, 0, rect, &titled) || !titled) return 4;
	if (ChangeWindowAttributes(titled, 1u << 9, 0)) return 5;
	if (!objc_msgSend_bool(titled, sel_registerName("canBecomeKeyWindow"))) return 6;
	DisposeWindow(plain);
	DisposeWindow(titled);
	return 0;
}
