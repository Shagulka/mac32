// libcurl: a file fetched into a callback, and one written by curl itself.
extern void *curl_easy_init(void);
extern int curl_easy_setopt(void *, int, ...);
extern int curl_easy_perform(void *);
extern int curl_easy_getinfo(void *, int, ...);
extern void curl_easy_cleanup(void *);
extern void *fopen(const char *, const char *);
extern unsigned long fread(void *, unsigned long, unsigned long, void *);
extern int fclose(void *);
extern int unlink(const char *);
extern void *memcpy(void *, const void *, unsigned long);
extern int memcmp(const void *, const void *, unsigned long);

enum { WRITEDATA = 10001, URL = 10002, WRITEFUNCTION = 20011, SIZE_DOWNLOAD = 0x300008 };
static char want[8192], got[8192];
static unsigned long n_got;

static unsigned long take(char *p, unsigned long size, unsigned long n, void *data)
{
	if (data != (void *)77 || n_got + size * n > sizeof got) return 0;
	memcpy(got + n_got, p, size * n);
	n_got += size * n;
	return size * n;
}
static unsigned long whole(const char *path, char *to)
{
	void *f = fopen(path, "r");
	if (!f) return 0;
	unsigned long n = fread(to, 1, sizeof want, f);
	fclose(f);
	return n;
}

int main(void)
{
	unsigned long n = whole("/etc/shells", want);
	double size = 0;
	void *c = curl_easy_init();
	if (!n || !c) return 1;
	if (curl_easy_setopt(c, URL, "file:///etc/shells")) return 2;
	if (curl_easy_setopt(c, WRITEFUNCTION, take) || curl_easy_setopt(c, WRITEDATA, (void *)77)) return 3;
	if (curl_easy_perform(c) || n_got != n || memcmp(want, got, n)) return 4;
	if (curl_easy_getinfo(c, SIZE_DOWNLOAD, &size) || size != (double)n) return 5;
	void *f = fopen("build/curl_file.out", "w");
	if (!f || curl_easy_setopt(c, WRITEFUNCTION, (void *)0) || curl_easy_setopt(c, WRITEDATA, f)) return 6;
	if (curl_easy_perform(c)) return 7;
	fclose(f);
	curl_easy_cleanup(c);
	for (unsigned i = 0; i < sizeof got; i++) got[i] = 0;
	if (whole("build/curl_file.out", got) != n || memcmp(want, got, n)) return 8;
	unlink("build/curl_file.out");
	return 0;
}
