// Window calls with the handle of a disposed window fail and do not crash:
// Deus Ex: Human Revolution still asks for a property of its old window after
// it disposes of it to switch to fullscreen.
typedef void *WindowRef;
extern void *NSApplicationLoad(void);
extern int CreateNewWindow(unsigned cls, unsigned attributes, const short *rect, WindowRef *);
extern void ShowWindow(WindowRef), DisposeWindow(WindowRef);
extern int SetWindowProperty(WindowRef, unsigned creator, unsigned tag, unsigned long size, const void *data);
extern int GetWindowPropertySize(WindowRef, unsigned creator, unsigned tag, unsigned long *size);
extern int GetWindowProperty(WindowRef, unsigned creator, unsigned tag, unsigned long cap, unsigned long *size, void *data);

int main(void)
{
	NSApplicationLoad();
	short rect[4] = { 100, 100, 300, 400 };
	WindowRef w, w2;
	if (CreateNewWindow(6, 0, rect, &w) || !w) return 1;
	ShowWindow(w);
	int v = 42;
	unsigned long n = 0;
	if (SetWindowProperty(w, 'DXHR', 'test', sizeof v, &v) || GetWindowPropertySize(w, 'DXHR', 'test', &n) || n != 4) return 2;
	DisposeWindow(w);
	if (GetWindowPropertySize(w, 'DXHR', 'test', &n) == 0) return 3;	// fails, no crash
	if (GetWindowProperty(w, 'DXHR', 'test', sizeof v, &n, &v) == 0) return 4;
	ShowWindow(w);
	if (CreateNewWindow(6, 0, rect, &w2) || !w2 || w2 == w) return 5;	// a new window is a new handle
	if (SetWindowProperty(w2, 'DXHR', 'test', sizeof v, &v) || GetWindowPropertySize(w2, 'DXHR', 'test', &n)) return 6;
	DisposeWindow(w2);
	return 0;
}
