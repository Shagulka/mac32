// Keyboard Layout Services: the current layout, its language, kind, name and
// 'uchr' data, which UCKeyTranslate accepts.
extern int KLGetCurrentKeyboardLayout(void **layout);
extern int KLGetKeyboardLayoutProperty(void *layout, unsigned tag, const void **value);
extern long CFStringGetLength(const void *);
extern unsigned long CFGetTypeID(const void *);
extern unsigned long CFStringGetTypeID(void);
extern unsigned char LMGetKbdType(void);
extern int UCKeyTranslate(const void *layout, unsigned short key, unsigned short action, unsigned modifiers,
			  unsigned keyboard, unsigned options, unsigned *dead_keys, unsigned long max,
			  unsigned long *length, unsigned short *chars);

int main(void)
{
	void *layout = 0, *again = 0;
	if (KLGetCurrentKeyboardLayout(&layout) || !layout) return 1;
	if (KLGetCurrentKeyboardLayout(&again) || again != layout) return 2;
	if (KLGetCurrentKeyboardLayout(0) != -50) return 3;

	const void *language = 0, *name = 0, *kind = 0, *uchr = 0, *nothing = 0;
	if (KLGetKeyboardLayoutProperty(layout, 9, &language) || !language) return 4;
	if (CFGetTypeID(language) != CFStringGetTypeID() || CFStringGetLength(language) < 2) return 5;
	if (KLGetKeyboardLayoutProperty(layout, 4, &name) || !name || CFGetTypeID(name) != CFStringGetTypeID()) return 6;
	if (KLGetKeyboardLayoutProperty(layout, 7, &kind) || (unsigned long)kind != 2) return 7;
	if (KLGetKeyboardLayoutProperty(layout, 3, &nothing) != -50) return 8;

	if (KLGetKeyboardLayoutProperty(layout, 1, &uchr) || !uchr) return 9;
	const void *same = 0;
	if (KLGetKeyboardLayoutProperty(layout, 1, &same) || same != uchr) return 10;
	unsigned dead = 0;
	unsigned long length = 0;
	unsigned short chars[4] = { 0 };
	// virtual key 49 is the space bar on every layout
	if (UCKeyTranslate(uchr, 49, 0, 0, LMGetKbdType(), 1, &dead, 4, &length, chars)) return 11;
	return length == 1 && chars[0] == ' ' ? 0 : 12;
}
