// %@ in the printf family prints the object's description, as Apple's libc
// does. Deus Ex: Human Revolution joins the parts of each display mode's name
// with vsnprintf("%@%@", a, b): when %@ printed nothing, every name was empty
// and the game kept one display mode. A %@ also takes its argument, so the
// conversions after it read the right ones.
typedef const void *CFStringRef;
typedef __builtin_va_list va_list;
#define va_start(ap, last) __builtin_va_start(ap, last)
#define va_end(ap) __builtin_va_end(ap)

extern CFStringRef CFStringCreateWithCString(const void *, const char *, unsigned);
extern int vsnprintf(char *, unsigned long, const char *, va_list);
extern int strcmp(const char *, const char *);

static int join(char *buf, unsigned long size, const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(buf, size, fmt, ap);
	va_end(ap);
	return n;
}

int main(void)
{
	CFStringRef a = CFStringCreateWithCString(0, "800 x 600", 0x08000100);
	CFStringRef b = CFStringCreateWithCString(0, " 144Hz", 0x08000100);
	if (!a || !b) return 1;
	char buf[64];

	if (join(0, 0, "%@%@", a, b) != 15) return 2;			// measuring first, as the game does
	if (join(buf, sizeof buf, "%@%@", a, b) != 15) return 3;
	if (strcmp(buf, "800 x 600 144Hz")) return 4;

	if (join(buf, sizeof buf, "%@ (%d)", a, 7) != 13 || strcmp(buf, "800 x 600 (7)")) return 5;
	if (join(buf, sizeof buf, "[%@]", (CFStringRef)0) != 8 || strcmp(buf, "[(null)]")) return 6;
	return 0;
}
