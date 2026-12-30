// CFBundleGetFunctionPointerForName on a system framework: the pointer that
// comes back is one this program can call.
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *CFBundleGetBundleWithIdentifier(const void *identifier);
extern void *CFBundleGetFunctionPointerForName(void *bundle, const void *name);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

int main(void)
{
	void *bundle = CFBundleGetBundleWithIdentifier(STR("com.apple.CoreFoundation"));
	if (!bundle) return 1;
	long (*length)(const void *) = CFBundleGetFunctionPointerForName(bundle, STR("CFStringGetLength"));
	if (!length) return 2;
	if (length(STR("four")) != 4) return 3;
	if (CFBundleGetFunctionPointerForName(bundle, STR("CFNoSuchFunctionAnywhere"))) return 4;
	if (CFBundleGetFunctionPointerForName(0, STR("CFStringGetLength"))) return 5;
	return 0;
}
