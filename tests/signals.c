// Signals reach the program's handlers: sent by the program itself, by a timer
// and by a child that ends; blocked ones wait; ignored ones do nothing.
struct sigaction { void *handler; unsigned mask; int flags; };
extern void *signal(int, void *);
extern int sigaction(int, const struct sigaction *, struct sigaction *);
extern int sigprocmask(int, const unsigned *, unsigned *);
extern int raise(int), kill(int, int), getpid(void), usleep(unsigned), pipe(int *), close(int), fork(void);
extern unsigned alarm(unsigned);
extern int write(int, const void *, unsigned long), waitpid(int, int *, int);
extern int *__error(void);
extern void _exit(int);
enum { SIGPIPE = 13, SIGALRM = 14, SIGTERM = 15, SIGCHLD = 20, SIGUSR1 = 30, SIGUSR2 = 31 };
enum { BLOCK = 1, UNBLOCK = 2, RESETHAND = 4, SIGINFO = 0x40, EPIPE = 32, EINVAL = 22 };

static volatile int count[32], sender, code;
static void plain(int sig) { count[sig]++; }
static void full(int sig, const int *info, void *context)
{
	count[sig]++;
	code = info[0];
	sender = info[3];
}
static int wait_for(int sig, int n)
{
	for (int i = 0; i < 300 && count[sig] < n; i++) usleep(10000);
	return count[sig] == n;
}

int main(void)
{
	// raise and kill: the handler has run when they return
	if (signal(SIGUSR1, plain) != 0) return 1;
	if (raise(SIGUSR1) || count[SIGUSR1] != 1) return 2;
	if (kill(getpid(), SIGUSR1) || count[SIGUSR1] != 2) return 3;
	if (signal(SIGUSR1, (void *)1) != plain) return 4;		// SIG_IGN; the old handler comes back
	if (raise(SIGUSR1) || count[SIGUSR1] != 2) return 5;

	// a timer; without a handler it would end the program
	signal(SIGALRM, plain);
	alarm(1);
	if (!wait_for(SIGALRM, 1)) return 6;

	// blocked: it waits, and comes once unblocked
	const unsigned usr2 = 1u << (SIGUSR2 - 1);
	unsigned old = 99, now = 0;
	struct sigaction a = { full, 0, SIGINFO }, was;
	if (sigaction(SIGUSR2, &a, 0) || sigprocmask(BLOCK, &usr2, &old) || old) return 7;
	if (sigprocmask(BLOCK, 0, &now) || now != usr2) return 8;
	if (raise(SIGUSR2)) return 9;
	usleep(50000);
	if (count[SIGUSR2]) return 10;
	sigprocmask(UNBLOCK, &usr2, 0);
	if (!wait_for(SIGUSR2, 1) || code != SIGUSR2) return 11;

	// the end of a child
	a.flags = SIGINFO;
	sigaction(SIGCHLD, &a, 0);
	int child = fork();
	if (!child) _exit(0);
	if (!wait_for(SIGCHLD, 1) || sender != child) return 12;
	waitpid(child, 0, 0);

	// ignored: a write to a closed pipe fails and does not end the program
	int p[2];
	signal(SIGPIPE, (void *)1);
	pipe(p);
	close(p[0]);
	if (write(p[1], "x", 1) != -1 || *__error() != EPIPE) return 13;

	// a handler for one time, and what cannot be caught
	a.handler = plain; a.flags = RESETHAND;
	sigaction(SIGTERM, &a, 0);
	raise(SIGTERM);
	if (count[SIGTERM] != 1 || sigaction(SIGTERM, 0, &was) || was.handler) return 14;
	if (sigaction(9, &a, 0) != -1 || *__error() != EINVAL) return 15;
	return 0;
}
