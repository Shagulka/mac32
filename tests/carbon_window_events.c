// A window's Carbon handlers are told when it moves or changes size
// (kEventWindowBoundsChanged), whoever moved it: programs keep their own copy
// of the window's place from this event.
typedef void *WindowRef;
typedef struct { unsigned cls, kind; } EventTypeSpec;

extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, WindowRef *);
extern void ShowWindow(WindowRef), DisposeWindow(WindowRef);
extern int MoveWindowStructure(WindowRef, short h, short v);
extern int HIWindowSetBounds(WindowRef, unsigned region, unsigned space, const float *bounds);
extern int HIWindowGetBounds(WindowRef, unsigned region, unsigned space, float *bounds);
extern void *GetWindowEventTarget(WindowRef);
extern int InstallEventHandler(void *target, void *handler, unsigned long n, const EventTypeSpec *, void *ud, void **ref);
extern unsigned GetEventClass(void *), GetEventKind(void *);
extern int GetEventParameter(void *, unsigned name, unsigned type, unsigned *actual, unsigned long size,
	unsigned long *outSize, void *data);
extern long ReceiveNextEvent(unsigned long count, const void *types, double timeout, unsigned char pull, void **event);

static struct { int bounds; WindowRef window; unsigned attributes; float seen[4]; } got;

static int on_event(void *call, void *event, void *ud)
{
	(void)call; (void)ud;
	unsigned long n = 0;
	if (GetEventClass(event) != 'wind' || GetEventKind(event) != 27) return -9874;	// eventNotHandledErr
	if (GetEventParameter(event, '----', 'wind', 0, 4, &n, &got.window) || n != 4) return -1;
	if (GetEventParameter(event, 'attr', 'magn', 0, 4, 0, &got.attributes)) return -1;
	// what a handler reads when the event comes: the new place
	if (HIWindowGetBounds(got.window, 33, 2, got.seen)) return -1;
	got.bounds++;
	return 0;
}

static int pump(void)
{
	void *e;
	for (int i = 0; i < 50 && !got.bounds; i++) ReceiveNextEvent(0, 0, 0.02, 1, &e);
	return got.bounds;
}

int main(void)
{
	NSApplicationLoad();
	short rect[4] = { 100, 100, 300, 400 };
	WindowRef w;
	if (CreateNewWindow(6, 0, rect, &w) || !w) return 1;
	ShowWindow(w);
	EventTypeSpec types[1] = { { 'wind', 27 } };
	if (InstallEventHandler(GetWindowEventTarget(w), on_event, 1, types, 0, 0)) return 2;

	if (MoveWindowStructure(w, 300, 200)) return 3;
	if (!pump()) return 4;			// no event: the program's copy would be stale
	if (got.window != w || !(got.attributes & 8)) return 5;	// kWindowBoundsChangeOriginChanged
	if (got.seen[0] != 300) return 6;

	got.bounds = 0;
	float bounds[4] = { 150, 160, 400, 300 };
	if (HIWindowSetBounds(w, 33, 2, bounds)) return 7;
	if (!pump()) return 8;
	if (!(got.attributes & 4)) return 9;	// kWindowBoundsChangeSizeChanged
	if (got.seen[2] != 400 || got.seen[3] != 300) return 10;
	DisposeWindow(w);
	return 0;
}
