// HID manager: mac32 shows programs no game controllers (keyboard and mouse
// come as Cocoa events), so a program that sets up its controller callbacks
// goes on with no devices and no input values.
extern void *IOHIDManagerCreate(const void *allocator, unsigned long options);
extern void IOHIDManagerSetDeviceMatchingMultiple(void *manager, const void *matching);
extern void IOHIDManagerRegisterDeviceMatchingCallback(void *manager, void *callback, void *context);
extern void IOHIDManagerRegisterDeviceRemovalCallback(void *manager, void *callback, void *context);
extern void IOHIDManagerRegisterInputValueCallback(void *manager, void *callback, void *context);
extern void IOHIDManagerScheduleWithRunLoop(void *manager, void *loop, const void *mode);
extern int IOHIDManagerOpen(void *manager, unsigned long options);
extern const void *IOHIDManagerCopyDevices(void *manager);
extern void *CFRunLoopGetCurrent(void);
extern const void *kCFRunLoopDefaultMode;
extern long CFRunLoopRunInMode(const void *mode, double seconds, unsigned char once);

static int calls;
static void on_device(void *context, int result, void *sender, void *device) { calls++; }
static void on_value(void *context, int result, void *sender, void *value) { calls++; }

int main(void)
{
	void *manager = IOHIDManagerCreate(0, 0);
	if (!manager) return 1;
	IOHIDManagerSetDeviceMatchingMultiple(manager, 0);
	IOHIDManagerRegisterDeviceMatchingCallback(manager, on_device, 0);
	IOHIDManagerRegisterDeviceRemovalCallback(manager, on_device, 0);
	IOHIDManagerRegisterInputValueCallback(manager, on_value, 0);
	IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
	if (IOHIDManagerOpen(manager, 0)) return 2;
	CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, 0);
	if (IOHIDManagerCopyDevices(manager)) return 3;
	return calls ? 4 : 0;
}
