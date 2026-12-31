// std::string::substr returns its result through a hidden pointer, and on i386
// the called function takes that pointer off the stack.
extern int printf(const char *, ...);
extern unsigned strlen(const char *);
extern int memcmp(const void *, const void *, unsigned);
extern void make(void *s, const char *text, const void *alloc) __asm__("__ZNSsC1EPKcRKSaIcE");
struct str { const char *p; };
struct wstr { const int *p; };

// How many bytes the call took off the stack; the result goes to *ret.
#define CALL(name, ret, s, pos, n, popped) do { \
	unsigned before, after; \
	__asm__ volatile("movl %%esp, %%esi\n\tsubl $32, %%esp\n\tandl $-16, %%esp\n\t" \
		"movl %2, (%%esp)\n\tmovl %3, 4(%%esp)\n\tmovl %4, 8(%%esp)\n\tmovl %5, 12(%%esp)\n\t" \
		"movl %%esp, %%edi\n\tcall " name "\n\tmovl %%esp, %1\n\tmovl %%edi, %0\n\tmovl %%esi, %%esp" \
		: "=&b"(before), "=&a"(after) : "r"(ret), "r"(s), "i"(pos), "i"(n) : "esi", "edi", "memory", "cc"); \
	popped = after - before; } while (0)

int main(void)
{
	static struct str s, part;
	// a wide string as the library lays it out: length, room, owners, text
	static struct { unsigned len, cap; int refs; int text[5]; } wide = { 4, 4, 0, { 'w', 'o', 'l', 'f', 0 } };
	static struct wstr w = { wide.text }, wpart;
	static const char alloc;
	int fail = 0;
	unsigned popped;

	make(&s, "The Wolf Among Us", &alloc);
	CALL("__ZNKSs6substrEmm", &part, &s, 4, 4, popped);
	if (popped != 4 || strlen(part.p) != 4 || memcmp(part.p, "Wolf", 5)) fail = 1, printf("string: %u bytes, \"%s\"\n", popped, part.p);
	CALL("__ZNKSbIwSt11char_traitsIwESaIwEE6substrEmm", &wpart, &w, 1, 2, popped);
	if (popped != 4 || wpart.p[0] != 'o' || wpart.p[1] != 'l' || wpart.p[2]) fail = 1, printf("wstring: %u bytes\n", popped);
	return fail;
}
