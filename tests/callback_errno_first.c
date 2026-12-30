// errno when a callback is the first on its thread to use it: the host function
// that called back, and its next callback, find what the callback wrote, and the
// program finds an error that the host function has after that. scandir calls
// back from the host. Each check has a new thread, which has not used errno yet.
extern int *__error(void);
extern int open(const char *, int, ...);
extern int close(int);
extern int scandir(const char *, void *, int (*)(const void *), void *);
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);

enum { EBADF = 9 };
static volatile int *slot;
static int calls, seen, fd, closed;

// the first call writes errno, the second looks at it
static int write_then_look(const void *entry)
{
	(void)entry;
	if (++calls == 1) { slot = __error(); *slot = 71; }
	else if (calls == 2) seen = *slot;
	return 0;
}
// closes the directory that scandir reads, so that its own calls fail after this
static int close_directory(const void *entry)
{
	(void)entry;
	if (++calls == 1) { slot = __error(); closed = close(fd); *slot = 72; }
	return 0;
}

static void *next_callback(void *p)
{
	void *list;
	(void)p;
	calls = 0;
	if (scandir("/", &list, write_then_look, 0) != 0 || calls < 2) return (void *)1;
	if (seen != 71) return (void *)2;
	if (*slot != 71 || __error() != slot || *slot != 71) return (void *)3;
	return 0;
}
static void *later_error(void *p)
{
	void *list;
	(void)p;
	calls = 0;
	scandir("/", &list, close_directory, 0);
	if (!calls || closed) return (void *)4;		// the directory did not get the number fd
	if (*slot != EBADF) return (void *)5;
	if (__error() != slot || *slot != EBADF) return (void *)6;
	return 0;
}

static int on_new_thread(void *(*fn)(void *))
{
	void *t, *rv = 0;
	if (pthread_create(&t, 0, fn, 0) || pthread_join(t, &rv)) return 10;
	return (int)(long)rv;
}

int main(void)
{
	int rc = on_new_thread(next_callback);
	// the number that the next file to be opened gets
	fd = open("/", 0);
	if (fd < 0 || close(fd)) return 11;
	int rc2 = on_new_thread(later_error);
	return rc + 16 * rc2;
}
