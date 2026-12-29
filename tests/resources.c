// Resource Manager lookups by index: a program with no resource fork finds
// nothing (a NULL handle) and can go on to its other sources. The same for
// a menu bar resource.
extern char **GetIndResource(unsigned long type, short index);
extern void ReleaseResource(char **handle);
extern void *GetNewMBar(short menu_bar_id);

int main(void)
{
	if (GetIndResource('vers', 1)) return 1;
	if (GetIndResource('vers', 2)) return 2;
	ReleaseResource(0);
	if (GetNewMBar(128)) return 3;		// no menu bar resource: programs make their menus
	return 0;
}
