// GetProcessInformation: the i386 record is 60 bytes (68 extended) with
// 4-byte pointers. A program asking about itself gets its own name.
typedef struct { unsigned long high, low; } ProcessSerialNumber;
struct ProcessInfoRec {
	unsigned long length;
	unsigned char *name;
	ProcessSerialNumber number;
	unsigned long type, signature, mode;
	void *location;
	unsigned long size, free_mem;
	ProcessSerialNumber launcher;
	unsigned long launch_date, active_time;
	void *app_spec;
};
_Static_assert(sizeof(struct ProcessInfoRec) == 60, "i386 ProcessInfoRec size");

extern short GetCurrentProcess(ProcessSerialNumber *);
extern short GetProcessInformation(const ProcessSerialNumber *, struct ProcessInfoRec *);
extern int memcmp(const void *, const void *, unsigned long);

int main(void)
{
	ProcessSerialNumber self;
	if (GetCurrentProcess(&self)) return 1;

	unsigned char name[64] = { 0 }, guard[4] = { 0xa5, 0xa5, 0xa5, 0xa5 };
	struct ProcessInfoRec info = { .length = sizeof info, .name = name };
	if (GetProcessInformation(&self, &info)) return 2;
	if (name[0] != 12 || memcmp(name + 1, "process_info", 12)) return 3;
	if (info.name != name || info.app_spec) return 4;
	if (guard[0] != 0xa5 || guard[3] != 0xa5) return 5;

	// a record of another size is refused (paramErr), as on a Mac
	info.length = 12;
	if (GetProcessInformation(&self, &info) != -50) return 6;
	if (GetProcessInformation(&self, 0) != -50) return 7;
	return 0;
}
