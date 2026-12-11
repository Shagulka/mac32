// %p keeps its flags and width: Feral's "FERAL_WSTR||%018p" tokens are
// 30 characters, and the program cuts them out by that length.
extern int snprintf(char *, unsigned long, const char *, ...);
extern int strcmp(const char *, const char *);

int main(void)
{
	char b[64];
	snprintf(b, sizeof b, "FERAL_WSTR||%018p", (void *)0x10677b00);
	if (strcmp(b, "FERAL_WSTR||0x0000000010677b00")) return 1;
	snprintf(b, sizeof b, "[%p] [%-8p] [%p]", (void *)0x1234, (void *)0x1f, (void *)0);
	if (strcmp(b, "[0x1234] [0x1f    ] [0x0]")) return 2;
	return snprintf(b, sizeof b, "%*p", 12, (void *)0xabc) == 12 ? 0 : 3;
}
