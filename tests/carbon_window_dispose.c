// Notifications queued before DisposeWindow must not call a guest handler
// whose window and user data have already gone away (DXHR on quit).
typedef void *WindowRef;
typedef struct { unsigned cls, kind; } EventTypeSpec;

extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned, unsigned, const short *, WindowRef *);
extern void ShowWindow(WindowRef), DisposeWindow(WindowRef);
extern int MoveWindowStructure(WindowRef, short, short);
extern void *GetWindowEventTarget(WindowRef);
extern int InstallEventHandler(void *, void *, unsigned long, const EventTypeSpec *, void *, void **);
extern long ReceiveNextEvent(unsigned long, const void *, double, unsigned char, void **);

static int calls[2];
static int on_window(void *call, void *event, void *data)
{
	(void)call; (void)event;
	(*(int *)data)++;
	return 0;
}

int main(void)
{
	NSApplicationLoad();
	WindowRef w[2];
	short rect[] = { 100, 100, 300, 400 };
	EventTypeSpec types[] = { { 'wind', 27 }, { 'wind', 5 }, { 'wind', 6 } };
	for (int i = 0; i < 2; i++) {
		if (CreateNewWindow(6, 0, rect, &w[i])) return 1;
		ShowWindow(w[i]);
		if (InstallEventHandler(GetWindowEventTarget(w[i]), on_window, 3, types, &calls[i], 0)) return 2;
	}
	// Queue a bounds change, then close the first window before dispatch.
	if (MoveWindowStructure(w[0], 250, 200)) return 3;
	DisposeWindow(w[0]);
	calls[0] = calls[1] = 0;
	if (MoveWindowStructure(w[1], 350, 200)) return 4;
	void *e;
	for (int i = 0; i < 50 && !calls[1]; i++) ReceiveNextEvent(0, 0, 0.02, 1, &e);
	DisposeWindow(w[1]);
	if (!calls[1]) return 5;
	if (calls[0]) return 6;
	return 0;
}
