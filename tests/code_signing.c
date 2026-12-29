// Code signing about the program itself: a requirement from its binary form
// (DXHR's "anchor apple generic"), the program's own code, and its validity
// (this test program is not signed).
extern int SecRequirementCreateWithData(const void *data, unsigned flags, void **requirement);
extern int SecRequirementCreateWithString(const void *text, unsigned flags, void **requirement);
extern int SecCodeCopySelf(unsigned flags, void **code);
extern int SecCodeCheckValidity(void *code, unsigned flags, void *requirement);
extern const void *CFDataCreate(const void *, const unsigned char *, long);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void CFRelease(const void *);

static const unsigned char generic[16] = {	// requirement blob: magic, length, expression, opAppleGenericAnchor
	0xfa, 0xde, 0x0c, 0x00, 0, 0, 0, 16, 0, 0, 0, 1, 0, 0, 0, 15 };

enum { errSecCSUnsigned = -67062 };

int main(void)
{
	void *from_data = 0, *from_text = 0, *self = 0;
	if (SecRequirementCreateWithData(CFDataCreate(0, generic, sizeof generic), 0, &from_data) || !from_data) return 1;
	if (SecRequirementCreateWithString(CFStringCreateWithCString(0, "anchor apple generic", 0x08000100), 0, &from_text) || !from_text) return 2;
	if (SecCodeCopySelf(0, &self) || !self) return 3;
	if (SecCodeCheckValidity(self, 0, from_data) != errSecCSUnsigned) return 4;
	if (SecCodeCheckValidity(self, 0, 0) != errSecCSUnsigned) return 5;
	CFRelease(self);
	return 0;
}
