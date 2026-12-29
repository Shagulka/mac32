// A program asks for the window of a standard alert before it runs the alert,
// to put the alert above its own windows (Deus Ex: Human Revolution, first
// start): GetDialogWindow, a window group with a level, BringToFront. Then
// the alert runs as before. MAC32_ALERT_ANSWER answers it without a wait.
extern void *NSApplicationLoad(void);
extern long CreateStandardAlert(short type, const void *error, const void *explanation, const void *params, void **dialog);
extern long RunStandardAlert(void *dialog, void *filter, short *item);
extern void *GetDialogWindow(void *dialog);
extern int CreateWindowGroup(unsigned attributes, void **group);
extern int SetWindowGroupLevel(void *group, int level);
extern int SetWindowGroup(void *window, void *group);
extern void *GetWindowGroup(void *window);
extern void BringToFront(void *window);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern int setenv(const char *, const char *, int);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

int main(void)
{
	NSApplicationLoad();
	if (GetDialogWindow(0)) return 1;
	void *dialog = 0, *group = 0;
	if (CreateStandardAlert(2, STR("Test alert"), STR("From tests/standard_alert_window.c"), 0, &dialog) || !dialog) return 2;
	void *window = GetDialogWindow(dialog);
	if (!window) return 3;
	if (GetDialogWindow(dialog) != window) return 4;	// one window for the alert
	if (CreateWindowGroup(0, &group) || !group) return 5;
	if (SetWindowGroupLevel(group, 1500)) return 6;
	if (SetWindowGroup(window, group)) return 7;
	if (GetWindowGroup(window) != group) return 8;
	if ((long)objc_msgSend(window, sel_registerName("level")) != 1500) return 9;
	BringToFront(window);
	setenv("MAC32_ALERT_ANSWER", "1", 1);
	short item = 0;
	if (RunStandardAlert(dialog, 0, &item) || item != 1) return 10;
	return 0;
}
