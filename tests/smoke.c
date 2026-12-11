// The test harness itself: a 32-bit program starts, calls the C library
// through the bridges and returns its status.
extern int snprintf(char *, unsigned long, const char *, ...);
extern int strcmp(const char *, const char *);

int main(int argc, char **argv)
{
	char text[16];
	if (argc != 1 || !argv[0]) return 1;
	if (snprintf(text, sizeof text, "%d-%s", 32, "bit") != 6) return 2;
	return strcmp(text, "32-bit") ? 3 : 0;
}
