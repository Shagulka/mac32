// CoreAudio HAL calls FMOD Ex makes before it picks a device: the size of
// the device list, the default output device, and a property listener.
extern int AudioHardwareGetPropertyInfo(unsigned id, unsigned *size, unsigned char *writable);
extern int AudioHardwareGetProperty(unsigned id, unsigned *size, void *data);
extern int AudioHardwareAddPropertyListener(unsigned id, void *listener, void *context);

static int listener(unsigned id, void *context) { return 0; }

int main(void)
{
	unsigned size = 0;
	unsigned char writable = 7;
	if (AudioHardwareGetPropertyInfo('dev#', &size, &writable) || size % 4 || writable > 1) return 1;	// device IDs
	unsigned device = 0;
	size = sizeof device;
	if (AudioHardwareGetProperty('dOut', &size, &device) || size != 4) return 2;	// default output device
	if (AudioHardwareAddPropertyListener('dev#', (void *)listener, 0)) return 3;
	return 0;
}
