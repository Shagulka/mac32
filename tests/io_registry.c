// IOKit registry: entries by path and by matching, their names, class
// conformance and child iterators.
extern unsigned IORegistryEntryFromPath(unsigned master, const char *path);
extern int IORegistryEntryGetName(unsigned entry, char name[128]);
extern int IORegistryEntryCreateIterator(unsigned entry, const char *plane, unsigned options, unsigned *iterator);
extern int IOObjectConformsTo(unsigned object, const char *class_name);
extern unsigned IOServiceGetMatchingService(unsigned master, const void *matching);
extern const void *IOServiceMatching(const char *);
extern const void *IOServiceNameMatching(const char *);
extern const void *IOBSDNameMatching(unsigned master, unsigned options, const char *);
extern unsigned IOIteratorNext(unsigned);
extern int IOObjectRelease(unsigned);
extern unsigned long strlen(const char *);
extern int strcmp(const char *, const char *);

int main(void)
{
	unsigned root = IORegistryEntryFromPath(0, "IOService:/");
	if (!root) return 1;
	char name[128] = "";
	if (IORegistryEntryGetName(root, name) || !strlen(name)) return 2;
	if (!IOObjectConformsTo(root, "IORegistryEntry") || IOObjectConformsTo(root, "IOHIDDevice")) return 3;

	unsigned children = 0;
	if (IORegistryEntryCreateIterator(root, "IOService", 0, &children) || !children) return 4;
	unsigned child = IOIteratorNext(children);
	if (!child) return 5;
	IOObjectRelease(child);
	IOObjectRelease(children);

	unsigned resources = IOServiceGetMatchingService(0, IOServiceNameMatching("IOResources"));
	if (!resources || IORegistryEntryGetName(resources, name) || strcmp(name, "IOResources")) return 6;
	IOObjectRelease(resources);
	unsigned platform = IOServiceGetMatchingService(0, IOServiceMatching("IOPlatformExpertDevice"));
	if (!platform) return 7;
	IOObjectRelease(platform);
	if (!IOBSDNameMatching(0, 0, "disk0")) return 8;
	IOObjectRelease(root);
	return 0;
}
