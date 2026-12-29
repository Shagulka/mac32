// C library calls a Feral game makes in play: the class tests for floats and
// doubles, frexpf/nextafterf, the unsigned and long double wide conversions,
// strnstr, ftime, getprogname, sscanf_l, strftime_l, vswscanf and the wide
// character stdio calls.
typedef int wchar_t;
typedef struct FILE FILE;
struct timeb { long time; unsigned short millitm; short timezone, dstflag; };
_Static_assert(sizeof(struct timeb) == 12, "i386 timeb size");
struct tm { int sec, min, hour, mday, mon, year, wday, yday, isdst; long gmtoff; char *zone; };
typedef __builtin_va_list va_list;

extern int __isnand(double), __isinfd(double), __isinff(float), __isfinitef(float);
extern float frexpf(float, int *), nextafterf(float, float);
extern unsigned long wcstoul(const wchar_t *, wchar_t **, int);
extern unsigned long long wcstoull(const wchar_t *, wchar_t **, int);
extern long double wcstold(const wchar_t *, wchar_t **);
extern char *strnstr(const char *, const char *, unsigned long);
extern int ftime(struct timeb *);
extern const char *getprogname(void);
extern int sscanf_l(const char *, void *, const char *, ...);
extern unsigned long strftime_l(char *, unsigned long, const char *, const struct tm *, void *) __asm("_strftime_l$UNIX2003");
extern int vswscanf(const wchar_t *, const wchar_t *, va_list);
extern FILE *tmpfile(void);
extern int fputwc(wchar_t, FILE *), getwc(FILE *), ungetwc(int, FILE *);
extern void rewind(FILE *);
extern int fclose(FILE *);
extern int strcmp(const char *, const char *);

static int wscan(const wchar_t *s, const wchar_t *f, ...)
{
	va_list ap;
	__builtin_va_start(ap, f);
	int n = vswscanf(s, f, ap);
	__builtin_va_end(ap);
	return n;
}

int main(void)
{
	volatile double zero = 0.0;
	if (!__isnand(zero / zero) || __isnand(1.0)) return 1;
	if (!__isinfd(1.0 / zero) || !__isinff((float)(1.0 / zero)) || __isfinitef((float)(1.0 / zero)) || !__isfinitef(2.0f)) return 2;
	int e;
	if (frexpf(8.0f, &e) != 0.5f || e != 4) return 3;
	if (!(nextafterf(1.0f, 2.0f) > 1.0f)) return 4;

	wchar_t num[] = { '4', '0', '0', '0', '0', '0', '0', '0', '0', '0', 'x', 0 }, *end;
	if (wcstoul(num, &end, 10) != 4000000000u || *end != 'x') return 5;
	wchar_t big[] = { '1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '1', '2', 0 };
	if (wcstoull(big, 0, 10) != 123456789012ull) return 6;
	wchar_t ld[] = { '2', '.', '5', 0 };
	if (wcstold(ld, &end) != 2.5L || end != ld + 3) return 7;

	if (strcmp(strnstr("abcdef", "cd", 6), "cdef") || strnstr("abcdef", "ef", 4)) return 8;
	struct timeb tb;
	if (ftime(&tb) || tb.time < 1000000000 || tb.millitm >= 1000) return 9;
	if (strcmp(getprogname(), "libc_m4")) return 10;

	int a = 0, b = 0;
	if (sscanf_l("7 9", 0, "%d %d", &a, &b) != 2 || a != 7 || b != 9) return 11;
	struct tm t = { .year = 111, .mon = 7, .mday = 23 };
	char buf[32];
	if (strftime_l(buf, sizeof buf, "%Y-%m-%d", &t, 0) != 10 || strcmp(buf, "2011-08-23")) return 12;
	wchar_t ws[] = { '1', '2', ' ', '3', 0 }, wf[] = { '%', 'd', ' ', '%', 'd', 0 };
	if (wscan(ws, wf, &a, &b) != 2 || a != 12 || b != 3) return 13;

	FILE *f = tmpfile();
	if (!f || fputwc(0x00e9, f) != 0x00e9) return 14;
	rewind(f);
	if (getwc(f) != 0x00e9 || ungetwc('z', f) != 'z' || getwc(f) != 'z') return 15;
	fclose(f);
	return 0;
}
