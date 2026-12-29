// errno: each thread has its own, the program can write it through the
// address __error() returns, and that address stays good. The Vorbis decoder
// in FMOD clears errno, reads, and takes 0 bytes with an errno for a failure.
extern int *__error(void);
extern int close(int);
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);

enum { EBADF = 9 };

static void *thread_fn(void *main_slot)
{
	volatile int *slot = __error();
	if (slot == main_slot) return (void *)1;
	if (*slot != 0) return (void *)2;		// a new thread has no error yet
	if (close(-1) != -1 || *slot != EBADF) return (void *)3;
	*slot = 73;
	if (*__error() != 73) return (void *)4;
	return 0;
}

int main(void)
{
	// an error from before the first __error()
	if (close(-1) != -1) return 1;
	volatile int *slot = __error();
	if (*slot != EBADF) return 2;

	// the program clears it, and nothing fails after that
	*slot = 0;
	if (*__error() != 0) return 3;

	// a later error shows at the address the program kept
	if (close(-1) != -1 || *slot != EBADF) return 4;
	if (__error() != slot) return 5;

	// another thread's errors stay there
	*slot = 42;
	void *t, *rv = 0;
	if (pthread_create(&t, 0, thread_fn, (void *)slot) || pthread_join(t, &rv)) return 6;
	if (rv) return 10 + (int)rv;
	if (*slot != 42 || __error() != slot || *slot != 42) return 7;
	return 0;
}
