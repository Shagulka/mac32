// GetProcessBundleLocation for this process is the program (here an
// executable without a bundle), not mac32, by either serial number.
typedef struct { unsigned high, low; } ProcessSerialNumber;
typedef struct { unsigned char hidden[80]; } FSRef;
extern short GetCurrentProcess(ProcessSerialNumber *);
extern int GetProcessBundleLocation(const ProcessSerialNumber *, FSRef *);
extern int FSRefMakePath(const FSRef *, unsigned char *, unsigned);
extern unsigned long strlen(const char *);
extern int strcmp(const char *, const char *);

static int is_me(const FSRef *location)
{
	unsigned char path[1024];
	if (FSRefMakePath(location, path, sizeof path)) return 0;
	unsigned long n = strlen((char *)path);
	return n > 15 && !strcmp((char *)path + n - 15, "/process_bundle");
}

int main(void)
{
	ProcessSerialNumber current = { 0, 2 }, me;	// kCurrentProcess
	FSRef location;
	if (GetProcessBundleLocation(&current, &location) || !is_me(&location)) return 1;
	if (GetCurrentProcess(&me) || GetProcessBundleLocation(&me, &location) || !is_me(&location)) return 2;
	return GetProcessBundleLocation(&current, 0) == -50 ? 0 : 3;
}
