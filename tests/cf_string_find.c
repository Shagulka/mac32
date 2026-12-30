// CFStringFindWithOptions: the search range goes in by value and the found
// range comes back through a pointer; both are two 4-byte words on i386.
typedef const void *CFStringRef;
typedef long CFIndex;
typedef struct { CFIndex location, length; } CFRange;
enum { kCFStringEncodingUTF8 = 0x08000100, kCFCompareCaseInsensitive = 1, kCFCompareBackwards = 4 };

extern CFStringRef CFStringCreateWithCString(const void *, const char *, unsigned);
extern unsigned char CFStringFindWithOptions(CFStringRef, CFStringRef, CFRange, unsigned long, CFRange *);
extern void CFRelease(const void *);

int main(void)
{
	CFStringRef text = CFStringCreateWithCString(0, "one two ONE two", kCFStringEncodingUTF8);
	CFStringRef two = CFStringCreateWithCString(0, "two", kCFStringEncodingUTF8);
	CFStringRef one = CFStringCreateWithCString(0, "one", kCFStringEncodingUTF8);
	CFStringRef none = CFStringCreateWithCString(0, "three", kCFStringEncodingUTF8);
	if (!text || !two || !one || !none) return 1;

	CFRange all = { 0, 15 }, found = { -1, -1 };
	if (!CFStringFindWithOptions(text, two, all, 0, &found)) return 2;
	if (found.location != 4 || found.length != 3) return 3;

	if (!CFStringFindWithOptions(text, two, all, kCFCompareBackwards, &found)) return 4;
	if (found.location != 12 || found.length != 3) return 5;

	// the search range limits the search
	CFRange tail = { 5, 10 };
	if (!CFStringFindWithOptions(text, one, tail, kCFCompareCaseInsensitive, &found)) return 6;
	if (found.location != 8 || found.length != 3) return 7;
	if (CFStringFindWithOptions(text, one, tail, 0, &found)) return 8;

	// a miss leaves the result alone; no result pointer is allowed
	found = (CFRange){ 77, 78 };
	if (CFStringFindWithOptions(text, none, all, 0, &found)) return 9;
	if (found.location != 77 || found.length != 78) return 10;
	if (!CFStringFindWithOptions(text, two, all, 0, 0)) return 11;

	CFRelease(text); CFRelease(two); CFRelease(one); CFRelease(none);
	return 0;
}
