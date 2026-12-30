// FindFolder: a 2-byte volume number and a 4-byte folder ID come back
// through pointers, and nothing next to them is written.
extern short FindFolder(short volume, unsigned long type, unsigned char create, short *found_volume, long *found_folder);
extern int printf(const char *, ...);

enum { kOnSystemDisk = -32768, kUserDomain = -32763, kPreferences = 'pref', kFonts = 'font', fnfErr = -43 };

int main(void)
{
	struct { short guard1, volume, guard2; long folder, guard3; } out = { 0x5a5a, 0, 0x5a5a, 0, 0x5a5a5a5a };
	short status = FindFolder(kUserDomain, kPreferences, 0, &out.volume, &out.folder);
	printf("preferences: status %d volume %d folder %ld\n", status, out.volume, out.folder);
	if (out.guard1 != 0x5a5a || out.guard2 != 0x5a5a || out.guard3 != 0x5a5a5a5a) return 1;
	if (status) return 2;
	if (!out.volume || !out.folder) return 3;

	short volume = 0; long folder = 0;
	status = FindFolder(kOnSystemDisk, kFonts, 0, &volume, &folder);
	printf("fonts: status %d volume %d folder %ld\n", status, volume, folder);
	if (status || !folder) return 4;

	// a folder type that does not exist is an error, not a crash
	status = FindFolder(kUserDomain, '?no?', 0, &volume, &folder);
	printf("unknown: status %d\n", status);
	return status ? 0 : 5;
}
