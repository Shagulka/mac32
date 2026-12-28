// The guest libc++ (libmac32cxx2.dylib) includes the Ryu float-to-text code
// that std::to_chars calls: shortest, fixed and exponent forms.
struct to_chars_result { char *ptr; int ec; };
enum { SCIENTIFIC = 1, FIXED = 2, GENERAL = 3 };
extern struct to_chars_result d2s(char *, char *, double, int) __asm("__ZNSt3__116__d2s_buffered_nEPcS0_dNS_12chars_formatE");
extern struct to_chars_result f2s(char *, char *, float, int) __asm("__ZNSt3__116__f2s_buffered_nEPcS0_fNS_12chars_formatE");
extern struct to_chars_result d2fixed(char *, char *, double, unsigned) __asm("__ZNSt3__120__d2fixed_buffered_nEPcS0_dj");
extern struct to_chars_result d2exp(char *, char *, double, unsigned) __asm("__ZNSt3__118__d2exp_buffered_nEPcS0_dj");

static int is(const char *b, struct to_chars_result r, const char *want)
{
	int n = (int)(r.ptr - b), i = 0;
	if (r.ec) return 0;
	for (; want[i]; i++) if (i >= n || b[i] != want[i]) return 0;
	return i == n;
}

int main(void)
{
	char b[64];
	if (!is(b, d2s(b, b + sizeof b, 0.1, GENERAL), "0.1")) return 1;
	if (!is(b, d2s(b, b + sizeof b, 1e300, SCIENTIFIC), "1e+300")) return 2;
	if (!is(b, f2s(b, b + sizeof b, 2.5f, FIXED), "2.5")) return 3;
	if (!is(b, d2fixed(b, b + sizeof b, 3.14159, 2), "3.14")) return 4;
	if (!is(b, d2exp(b, b + sizeof b, 12345.0, 2), "1.23e+04")) return 5;
	return 0;
}
