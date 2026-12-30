// What a library leaves to run at exit: not run any more once the program has
// closed the library for good, but run when it is still open.
extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
extern int dlclose(void *);
extern void _exit(int);

static void of_closed(void) { _exit(9); }
static void of_open(void) { _exit(0); }

static void *load(const char *path, void (*fn)(void))
{
	void *h = dlopen(path, 2);
	void (*arm)(void (*)(void)) = h ? (void (*)(void (*)(void)))dlsym(h, "arm") : 0;
	if (!arm) _exit(3);
	arm(fn);
	return h;
}

int main(void)
{
	void *open = load("build/closer_a.dylib", of_open);
	void *closed = load("build/closer_b.dylib", of_closed);
	if (open == closed || dlopen("build/closer_a.dylib", 2) != open) return 4;
	dlclose(open);		// opened twice, closed once
	dlclose(closed);
	return 5;		// of_open turns this into 0
}
