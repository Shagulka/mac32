// LSCopyDisplayNameForURL: the name comes back as a string object through a
// 4-byte pointer.
extern const void *CFURLCreateFromFileSystemRepresentation(const void *, const unsigned char *, long, unsigned char);
extern long LSCopyDisplayNameForURL(const void *url, const void **name);
extern long CFStringGetLength(const void *);
extern unsigned char CFStringGetCString(const void *, char *, long, unsigned);
extern void CFRelease(const void *);
extern int strcmp(const char *, const char *);

int main(void)
{
	const void *url = CFURLCreateFromFileSystemRepresentation(0, (const unsigned char *)"/usr/bin", 8, 1);
	if (!url) return 1;
	struct { const void *name; unsigned long guard; } out = { 0, 0xa5a5a5a5 };
	if (LSCopyDisplayNameForURL(url, &out.name) || !out.name) return 2;
	if (out.guard != 0xa5a5a5a5) return 3;
	char text[64];
	if (!CFStringGetCString(out.name, text, sizeof text, 0x08000100) || strcmp(text, "bin")) return 4;
	CFRelease(out.name);
	if (LSCopyDisplayNameForURL(url, 0) != -50) return 5;	// paramErr
	CFRelease(url);
	return 0;
}
