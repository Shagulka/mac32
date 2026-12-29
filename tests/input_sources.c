// Text Input Sources: the current keyboard sources (ASCII-capable layout
// included), their ASCII-capable property, the notification name, and
// GetKeys filling a KeyMap.
extern void *TISCopyCurrentKeyboardInputSource(void), *TISCopyCurrentASCIICapableKeyboardInputSource(void);
extern void *TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void);
extern void *TISGetInputSourceProperty(void *, const void *);
extern const void *kTISPropertyInputSourceIsASCIICapable, *kTISNotifySelectedKeyboardInputSourceChanged;
extern const void *kCFBooleanTrue;
extern long CFStringGetLength(const void *);
extern void CFRelease(const void *);
extern void GetKeys(unsigned keys[4]);

int main(void)
{
	void *current = TISCopyCurrentKeyboardInputSource(), *ascii = TISCopyCurrentASCIICapableKeyboardInputSource();
	void *layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
	if (!current || !ascii || !layout) return 1;
	if (TISGetInputSourceProperty(layout, kTISPropertyInputSourceIsASCIICapable) != kCFBooleanTrue) return 2;
	if (CFStringGetLength(kTISNotifySelectedKeyboardInputSourceChanged) < 10) return 3;
	unsigned keys[4] = { 0xdeadbeef, 0xdeadbeef, 0xdeadbeef, 0xdeadbeef };
	GetKeys(keys);
	if (keys[0] == 0xdeadbeef && keys[1] == 0xdeadbeef) return 4;	// written (nothing is held down)
	CFRelease(current); CFRelease(ascii); CFRelease(layout);
	return 0;
}
