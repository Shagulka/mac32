// Plain C functions of AppKit and Foundation: NSApplicationLoad for programs
// that start Cocoa from Carbon code, and NSTemporaryDirectory, whose result
// is a string object.
extern unsigned char NSApplicationLoad(void);
extern const void *NSTemporaryDirectory(void);
extern long CFStringGetLength(const void *);
extern unsigned char CFStringGetCString(const void *, char *, long, unsigned);
extern int stat64(const char *, void *);

int main(void)
{
	if (!NSApplicationLoad()) return 1;
	const void *folder = NSTemporaryDirectory();
	if (!folder || CFStringGetLength(folder) < 2) return 2;
	char path[1024], info[108];
	if (!CFStringGetCString(folder, path, sizeof path, 0x08000100) || path[0] != '/') return 3;
	return stat64(path, info) ? 4 : 0;
}
