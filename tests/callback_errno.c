// errno across a callback: a host function that calls back into the program
// shares errno with it. What the callback leaves there is what the program
// finds after the call, also if it wrote it itself as its last act. Run a
// second time with MAC32_HOST_SORT=1, so that qsort calls back from the host.
extern int *__error(void);
extern int close(int);
extern void qsort(void *, unsigned long, unsigned long, int (*)(const void *, const void *));
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);
struct once { long sig; char opaque[4]; };
extern int pthread_once(struct once *, void (*)(void));

enum { EBADF = 9 };
static volatile int *slot;	// errno of the thread that runs the checks
static int seen, outer_seen;

static void write_last(void) { *slot = 71; }
static void fail_then_write(void) { close(-1); *slot = 72; }
static void clear(void) { *slot = 0; }
static void look(void) { seen = *slot; }
static void fail(void) { close(-1); }
static void nest(void)
{
	struct once o = { 0x30b1bcba };
	*slot = 73;
	pthread_once(&o, write_last);
	outer_seen = *slot;
	*slot = 74;
}
static int compare(const void *a, const void *b)
{
	int d = *(const int *)a - *(const int *)b;
	*slot = 75;
	return d;
}

// errno after pthread_once calls fn, with `before` in it at the call
static int after(void (*fn)(void), int before)
{
	struct once o = { 0x30b1bcba };
	*slot = before;
	if (pthread_once(&o, fn)) return -1;
	return *slot;
}

static int checks(void)
{
	slot = __error();
	if (after(write_last, 22) != 71) return 1;
	if (after(fail_then_write, 22) != 72) return 2;
	if (after(clear, 22) != 0) return 3;
	if (after(look, 22) != 22 || seen != 22) return 4;
	if (after(fail, 22) != EBADF) return 5;
	if (after(nest, 22) != 74 || outer_seen != 71) return 6;
	if (__error() != slot || *slot != 74) return 7;

	int v[4] = { 3, 1, 2, 0 };
	*slot = 22;
	qsort(v, 4, sizeof v[0], compare);
	if (*slot != 75) return 8;
	for (int i = 0; i < 4; i++) if (v[i] != i) return 9;
	return 0;
}

static void *thread_fn(void *p) { (void)p; return (void *)(long)checks(); }

int main(void)
{
	int rc = checks();
	if (rc) return rc;
	volatile int *mine = slot;
	*mine = 42;
	void *t, *rv = 0;
	if (pthread_create(&t, 0, thread_fn, 0) || pthread_join(t, &rv)) return 10;
	if (rv) return 20 + (int)rv;
	if (slot == mine || *mine != 42) return 11;
	return 0;
}
