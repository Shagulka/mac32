// std::ofstream in GCC's layout: the filebuf is at offset 8 (as in ifstream).
// Deus Ex: Human Revolution inlines the destructor and closes the filebuf
// there when it writes a text file on quit.
extern void ofstream_ctor(void *, const char *, int) __asm("__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode");
extern void *ostream_write(void *, const char *, int) __asm("__ZNSo5writeEPKci");
extern void *filebuf_close(void *) __asm("__ZNSt13basic_filebufIcSt11char_traitsIcEE5closeEv");
extern int open(const char *, int, ...), close(int), unlink(const char *), getpid(void);
extern long read(int, void *, unsigned long);
extern int snprintf(char *, unsigned long, const char *, ...);

enum { OUT = 16, TRUNC = 32 };

int main(void)
{
	static unsigned char ofs[1024] __attribute__((aligned(16)));
	char path[64], buf[8] = { 0 };
	snprintf(path, sizeof path, "/tmp/mac32-ofstream-%d.txt", getpid());
	ofstream_ctor(ofs, path, OUT | TRUNC);
	if (ostream_write(ofs, "hello", 5) != ofs) return 1;
	void *filebuf = ofs + 8;
	if (filebuf_close(filebuf) != filebuf) return 2;	// what the inlined destructor does
	int fd = open(path, 0);
	if (fd < 0 || read(fd, buf, sizeof buf) != 5 || buf[0] != 'h' || buf[4] != 'o') return 3;
	close(fd);
	unlink(path);
	return 0;
}
