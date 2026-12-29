// CSCopyUserName: the short and full names of the user running the program.
extern const void *CSCopyUserName(unsigned char short_name);
extern long CFStringGetLength(const void *);
extern void CFRelease(const void *);

int main(void)
{
	const void *short_name = CSCopyUserName(1), *full = CSCopyUserName(0);
	if (!short_name || !full || CFStringGetLength(short_name) < 1 || CFStringGetLength(full) < 1) return 1;
	CFRelease(short_name);
	CFRelease(full);
	return 0;
}
