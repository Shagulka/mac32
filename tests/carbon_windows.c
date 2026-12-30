// Carbon windows made as Cocoa windows: HIWindowCreate and CreateNewWindow,
// bounds in global coordinates (top left origin), attributes, title,
// properties, visibility, and -[NSWindow initWithWindowRef:] handing back
// the same window. Input rectangles are in read-only memory, as in programs.
// Cocoa views join as HIViews: wrapped, framed, bound, named, found.
typedef struct { float x, y, w, h; } HIRect;
typedef void *WindowRef;
extern int HIWindowCreate(unsigned cls, const int *attributes, const void *def, unsigned space, const HIRect *, WindowRef *);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, WindowRef *);
extern int HIWindowGetBounds(WindowRef, unsigned region, unsigned space, HIRect *);
extern int HIWindowSetBounds(WindowRef, unsigned region, unsigned space, const HIRect *);
extern unsigned char HIWindowTestAttribute(WindowRef, int bit);
extern int SetWindowTitleWithCFString(WindowRef, const void *);
extern int SetWindowProperty(WindowRef, unsigned creator, unsigned tag, unsigned size, const void *);
extern int GetWindowProperty(WindowRef, unsigned creator, unsigned tag, unsigned capacity, unsigned *size, void *);
extern int GetWindowPropertySize(WindowRef, unsigned creator, unsigned tag, unsigned *size);
extern int RemoveWindowProperty(WindowRef, unsigned creator, unsigned tag);
extern int GetWindowClass(WindowRef, unsigned *);
extern void ShowWindow(WindowRef), HideWindow(WindowRef), DisposeWindow(WindowRef);
extern unsigned char IsWindowVisible(WindowRef);
extern int SetWindowContentColor(WindowRef, const unsigned short *rgb);
extern void SetPortWindowPort(WindowRef);
extern int ChangeWindowAttributes(WindowRef, unsigned set, unsigned clear), GetWindowAttributes(WindowRef, unsigned *);
extern void *HIViewGetRoot(WindowRef), *HIViewGetWindow(void *);
extern void BringToFront(WindowRef), SendBehind(WindowRef, WindowRef);
extern int CreateWindowGroup(unsigned, void **), SetWindowGroup(WindowRef, void *), SetWindowGroupLevel(void *, int);
extern void *GetWindowGroup(WindowRef);
extern int HIGetMousePosition(unsigned space, void *object, float *point);
extern int HICocoaViewCreate(void *nsview, unsigned options, void **view);
extern void *HICocoaViewGetView(void *);
extern int HIViewSetFrame(void *, const HIRect *), HIViewAddSubview(void *parent, void *child);
extern int HIViewSetID(void *, unsigned signature, int id), HIViewFindByID(void *start, unsigned signature, int id, void **);
#pragma pack(push, 2)
typedef struct { unsigned version; struct { void *to; unsigned short kind; float offset; } side[4]; char rest[40]; } HILayoutInfo;
#pragma pack(pop)
extern int HIViewGetLayoutInfo(void *, HILayoutInfo *), HIViewSetLayoutInfo(void *, const HILayoutInfo *);
extern const struct { unsigned signature; int id; } kHIViewWindowContentID;
extern int HIWindowFindAtLocation(const float *point, unsigned space, WindowRef start, unsigned options,
				  WindowRef *, short *part, float *local);
extern int CGWindowLevelForKey(int);
extern long objc_msgSend_level(void *, void *) __asm__("_objc_msgSend");
extern int HIViewGetBounds(void *, HIRect *), HIViewGetFrame(void *, HIRect *), HIViewSetNeedsDisplay(void *, unsigned char);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);

enum { document_class = 6, plain_class = 2, content_rgn = 33, screen_pixel = 2, close_box_bit = 1 };

static const HIRect b = { 100, 120, 320, 200 }, moved = { 150, 160, 400, 300 };

int main(void)
{
	int bits[] = { close_box_bit, 0 };
	HIRect got;
	WindowRef w = 0;
	if (HIWindowCreate(document_class, bits, 0, screen_pixel, &b, &w) || !w) return 1;
	if (HIWindowGetBounds(w, content_rgn, screen_pixel, &got)) return 2;
	if (got.x != 100 || got.y != 120 || got.w != 320 || got.h != 200) return 3;
	if (!HIWindowTestAttribute(w, close_box_bit) || HIWindowTestAttribute(w, 5)) return 4;
	unsigned cls = 0;
	if (GetWindowClass(w, &cls) || cls != document_class) return 5;
	if (SetWindowTitleWithCFString(w, CFStringCreateWithCString(0, "test", 0x08000100))) return 6;

	int value = 0x1234, out = 0;
	unsigned size = 0;
	if (SetWindowProperty(w, 'test', 'prop', 4, &value)) return 7;
	if (GetWindowPropertySize(w, 'test', 'prop', &size) || size != 4) return 8;
	if (GetWindowProperty(w, 'test', 'prop', 4, &size, &out) || out != 0x1234) return 9;
	if (RemoveWindowProperty(w, 'test', 'prop') || !GetWindowProperty(w, 'test', 'prop', 4, &size, &out)) return 10;

	if (HIWindowSetBounds(w, content_rgn, screen_pixel, &moved) || HIWindowGetBounds(w, content_rgn, screen_pixel, &got)) return 11;
	if (got.x != 150 || got.y != 160 || got.w != 400 || got.h != 300) return 12;

	void *ns = objc_msgSend(objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, "NSWindow", 0x08000100)), sel_registerName("alloc")),
				sel_registerName("initWithWindowRef:"), w);
	if (ns != w) return 13;

	static const unsigned short black[3] = { 0, 0, 0 };
	if (SetWindowContentColor(w, black)) return 18;
	SetPortWindowPort(w);
	unsigned attributes = 0;
	if (ChangeWindowAttributes(w, 1u << 4, 0) || GetWindowAttributes(w, &attributes)) return 19;	// resizable
	if (!(attributes & (1u << 4)) || !(attributes & 1u)) return 20;					// and the close box
	if (ChangeWindowAttributes(w, 0, 1u << 4) || GetWindowAttributes(w, &attributes) || (attributes & (1u << 4))) return 21;
	void *root = HIViewGetRoot(w);
	if (!root || HIViewGetWindow(root) != w || HIViewSetNeedsDisplay(root, 1)) return 22;
	if (HIViewGetBounds(root, &got) || got.w != 400 || got.h != 300) return 23;
	if (HIViewGetFrame(root, &got) || got.x != 0 || got.y < 0 || got.w != 400 || got.h != 300) return 24;

	ShowWindow(w);
	if (!IsWindowVisible(w)) return 14;
	// the mouse is somewhere: screen and window positions differ by the window origin
	float screen[2], local[2];
	if (HIGetMousePosition(screen_pixel, 0, screen) || HIGetMousePosition(3, w, local)) return 28;
	HIRect frame;
	if (HIWindowGetBounds(w, 32, screen_pixel, &frame)) return 29;	// structure
	float dx = screen[0] - frame.x - local[0], dy = screen[1] - frame.y - local[1];
	if (dx < -1 || dx > 1 || dy < -1 || dy > 1) return 30;
	WindowRef found = (WindowRef)1;
	HIWindowFindAtLocation(screen, screen_pixel, (WindowRef)-1, 0, &found, 0, 0);	// from kFirstWindowOfClass
	BringToFront(w);
	SendBehind(w, 0);
	void *group = 0;
	if (CreateWindowGroup(0, &group) || !group || SetWindowGroup(w, group) || GetWindowGroup(w) != group) return 25;
	int shielding = CGWindowLevelForKey(19);	// kCGShieldingWindowLevelKey
	if (SetWindowGroupLevel(group, shielding)) return 26;
	if (objc_msgSend_level(w, sel_registerName("level")) != shielding) return 27;
	// a Cocoa view as an HIView in the content view, as DXHR adds its GL view
	void *content = HIViewGetRoot(w), *nsview = objc_msgSend(objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, "NSView", 0x08000100)), sel_registerName("alloc")), sel_registerName("init"));
	void *view = 0, *hit = 0;
	static const HIRect inner = { 10, 20, 100, 50 };
	if (HICocoaViewCreate(nsview, 0, &view) || HICocoaViewGetView(view) != nsview || HIViewSetFrame(view, &inner)) return 31;
	HILayoutInfo layout;
	if (HIViewGetLayoutInfo(view, &layout)) return 32;
	layout.side[0].kind = layout.side[1].kind = 1;	// top, left
	layout.side[2].kind = layout.side[3].kind = 2;	// bottom, right
	if (HIViewSetLayoutInfo(view, &layout) || HIViewSetID(view, 'CoGL', 0)) return 33;
	if (!HIViewFindByID(content, 'CoGL', 0, &hit) || hit) return 34;	// not added yet
	if (HIViewAddSubview(content, view) || HIViewFindByID(content, 'CoGL', 0, &hit) || hit != view) return 35;
	if (HIViewGetFrame(view, &got) || got.x != 10 || got.y != 20 || got.w != 100 || got.h != 50) return 36;
	if ((long)objc_msgSend(view, sel_registerName("autoresizingMask")) != (2 | 16)) return 37;	// width and height sizable
	if (HIViewFindByID(view, kHIViewWindowContentID.signature, kHIViewWindowContentID.id, &hit) || hit != content) return 38;
	if (kHIViewWindowContentID.signature != 'wind' || kHIViewWindowContentID.id != 1) return 39;
	HideWindow(w);
	if (IsWindowVisible(w)) return 15;
	DisposeWindow(w);

	short rect[4] = { 50, 60, 250, 360 };	// top, left, bottom, right
	WindowRef p = 0;
	if (CreateNewWindow(plain_class, 0, rect, &p) || !p) return 16;
	if (HIWindowGetBounds(p, content_rgn, screen_pixel, &got) || got.x != 60 || got.y != 50 || got.w != 300 || got.h != 200) return 17;
	DisposeWindow(p);
	return 0;
}
