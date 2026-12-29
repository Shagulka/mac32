// IOHID: the manager's type ID answers CFGetTypeID, and the element and
// value calls a game binds are there (no devices are shown to programs).
extern void *IOHIDManagerCreate(const void *allocator, unsigned options);
extern unsigned long IOHIDManagerGetTypeID(void);
extern unsigned long CFGetTypeID(const void *);
extern void CFRelease(const void *);
extern unsigned IOHIDElementGetUsage(void *), IOHIDElementGetUsagePage(void *), IOHIDElementGetCookie(void *);
extern void *IOHIDElementGetDevice(void *), *IOHIDValueGetElement(void *), *IOHIDDeviceGetProperty(void *, const void *);
extern long IOHIDValueGetIntegerValue(void *);
extern unsigned long long IOHIDValueGetTimeStamp(void *);
extern void IOHIDDeviceUnscheduleFromRunLoop(void *, void *, const void *);

int main(void)
{
	void *manager = IOHIDManagerCreate(0, 0);
	if (!manager) return 1;
	if (!IOHIDManagerGetTypeID() || CFGetTypeID(manager) != IOHIDManagerGetTypeID()) return 2;
	CFRelease(manager);
	// bound, not called: a program only reaches them with a device's objects
	void *bound[] = { (void *)IOHIDElementGetUsage, (void *)IOHIDElementGetUsagePage, (void *)IOHIDElementGetCookie,
			  (void *)IOHIDElementGetDevice, (void *)IOHIDValueGetElement, (void *)IOHIDDeviceGetProperty,
			  (void *)IOHIDValueGetIntegerValue, (void *)IOHIDValueGetTimeStamp, (void *)IOHIDDeviceUnscheduleFromRunLoop };
	for (unsigned i = 0; i < sizeof bound / sizeof *bound; i++) if (!bound[i]) return 3;
	return 0;
}
