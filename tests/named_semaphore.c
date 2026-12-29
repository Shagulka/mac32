// Named POSIX semaphores (FMOD Ex's async thread): open, post, wait,
// trywait on an empty one, close, unlink.
extern void *sem_open(const char *name, int oflag, ...);
extern int sem_post(void *), sem_wait(void *), sem_trywait(void *), sem_close(void *), sem_unlink(const char *);
extern int getpid(void);
extern int snprintf(char *, unsigned long, const char *, ...);

enum { o_creat = 0x200, o_excl = 0x800 };

int main(void)
{
	char name[32];
	snprintf(name, sizeof name, "/mac32-test-%d", getpid());
	void *s = sem_open(name, o_creat | o_excl, 0600, 1);
	if (s == (void *)-1 || !s) return 1;
	if (sem_post(s) || sem_wait(s) || sem_wait(s)) return 2;	// 1 + 1 - 2
	if (sem_trywait(s) != -1) return 3;				// empty
	if (sem_close(s) || sem_unlink(name)) return 4;
	return 0;
}
