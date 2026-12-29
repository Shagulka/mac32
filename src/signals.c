// Signals for the program: signal, sigaction, sigprocmask, raise and kill.
//
// A host handler cannot run 32-bit code where the signal struck: that may be
// anywhere, in the middle of a call between the two worlds. So it writes the
// signal to a pipe, and a thread of ours calls the program's handler. A signal
// the program sends itself (raise, kill) runs its handler at once, on the
// thread that sent it. The idea of a thread for this is from 32Silicon by
// Jackson Dam, https://github.com/JacksonDam/32Silicon, src/bridge/signals.c.
//
// What a real Mac does and this does not: a handler cannot leave with longjmp
// unless the program sent the signal itself, and handlers for crashes (SIGSEGV
// and the like) are kept but not called; mac32 writes its crash report.
#include "thunks.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

struct gsigaction { g32 handler; uint32_t mask, flags; };	// i386 struct sigaction
struct note { int32_t sig, code, pid, uid, status; };		// what goes through the pipe; sig 0: only look again

static struct gsigaction table[NSIG];
static int to_us = -1, from_host;		// the pipe
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t done = PTHREAD_COND_INITIALIZER;
static uint32_t main_mask, pending, running;	// a bit for each signal
static struct note notes[NSIG];
static pthread_t deliverer;

static uint32_t bit(int sig) { return 1u << (sig - 1); }
static int is_crash(int sig)
{
	return sig == SIGSEGV || sig == SIGBUS || sig == SIGILL || sig == SIGFPE || sig == SIGTRAP;
}

static void on_signal(int sig, siginfo_t *si, void *uc)
{
	(void)uc;
	const int e = errno;
	const struct note n = { sig, si->si_code, si->si_pid, (int32_t)si->si_uid, si->si_status };
	if (to_us >= 0) write(to_us, &n, sizeof n);
	errno = e;
}

// call the program's handler on this thread
static void call_handler(const struct note *n)
{
	pthread_mutex_lock(&lock);
	const struct gsigaction a = table[n->sig];
	if (a.handler > 1 && (a.flags & SA_RESETHAND)) table[n->sig].handler = 0;
	pthread_mutex_unlock(&lock);
	if (a.handler <= 1) return;
	if (!(a.flags & SA_SIGINFO)) { gcall(a.handler, 1, (uint32_t)n->sig); return; }
	// i386 siginfo_t: signo, errno, code, pid, uid, status, address, value, band; the context stays empty
	const g32 info = gmalloc(64 + 64);
	int32_t *i = G2H(info);
	memset(i, 0, 128);
	i[0] = n->sig; i[2] = n->code; i[3] = n->pid; i[4] = n->uid; i[5] = n->status;
	gcall(a.handler, 3, (uint32_t)n->sig, info, info + 64);
	gfree(info);
}

static void *deliver(void *arg)
{
	(void)arg;
	sigset_t all;
	sigfillset(&all);
	pthread_sigmask(SIG_SETMASK, &all, NULL);
	pthread_setname_np("mac32 signals");
	struct note n;
	for (;;) {
		const ssize_t got = read(from_host, &n, sizeof n);
		if (got < 0 && errno == EINTR) continue;
		if (got != sizeof n) return NULL;
		pthread_mutex_lock(&lock);
		if (n.sig) { notes[n.sig] = n; pending |= bit(n.sig); }
		uint32_t now;
		while ((now = pending & ~main_mask)) {
			const int sig = __builtin_ctz(now) + 1;
			pending &= ~bit(sig);
			running = bit(sig);
			n = notes[sig];
			pthread_mutex_unlock(&lock);
			call_handler(&n);
			pthread_mutex_lock(&lock);
			running = 0;
			pthread_cond_broadcast(&done);
		}
		pthread_mutex_unlock(&lock);
	}
}

static void in_child(void) { to_us = -1; }	// the pipe is the parent's
static void start(void)
{
	int p[2];
	if (pipe(p)) return;
	for (int i = 0; i < 2; i++) fcntl(p[i], F_SETFD, FD_CLOEXEC);
	fcntl(p[1], F_SETFL, O_NONBLOCK);
	from_host = p[0];
	if (pthread_create(&deliverer, NULL, deliver, NULL)) return;
	pthread_detach(deliverer);
	to_us = p[1];
	pthread_atfork(NULL, NULL, in_child);
}
static pthread_once_t once = PTHREAD_ONCE_INIT;

static int set_action(int sig, const struct gsigaction *a, struct gsigaction *old)
{
	if (sig < 1 || sig >= NSIG || ((sig == SIGKILL || sig == SIGSTOP) && a)) { errno = EINVAL; return -1; }
	pthread_mutex_lock(&lock);
	const struct gsigaction was = table[sig];
	if (a) table[sig] = *a;
	pthread_mutex_unlock(&lock);
	if (old) *old = was;
	if (!a || is_crash(sig)) return 0;
	struct sigaction h = { .sa_flags = (int)a->flags & (SA_RESTART | SA_NOCLDSTOP | SA_NOCLDWAIT | SA_RESETHAND) };
	if (a->handler > 1) {
		pthread_once(&once, start);
		h.sa_sigaction = on_signal;
		h.sa_flags |= SA_SIGINFO;
	} else h.sa_handler = a->handler ? SIG_IGN : SIG_DFL;
	return sigaction(sig, &h, NULL);
}

static void t_sigaction(uint32_t *args, struct hres *r)
{
	struct gsigaction a, old;
	if (A(1)) memcpy(&a, G2H(A(1)), sizeof a);
	const int e = set_action((int)A(0), A(1) ? &a : NULL, &old);
	if (!e && A(2)) memcpy(G2H(A(2)), &old, sizeof old);
	RET(e);
}
static void t_signal(uint32_t *args, struct hres *r)
{
	const struct gsigaction a = { .handler = A(1), .flags = SA_RESTART };
	struct gsigaction old;
	RET(set_action((int)A(0), &a, &old) ? 0xffffffffu : old.handler);	// SIG_ERR
}

// Signals reach the process on any thread, and the host's own threads block
// none. So what the main thread blocks is held back from the program.
static void t_sigprocmask(uint32_t *args, struct hres *r)
{
	const int how = (int)A(0);
	sigset_t set = A(1) ? *(uint32_t *)G2H(A(1)) : 0, old = 0;
	if (A(1) && (how < SIG_BLOCK || how > SIG_SETMASK)) { errno = EINVAL; RET(-1); return; }
	for (int s = 1; s < NSIG; s++) if (is_crash(s) || s == SIGABRT) set &= ~bit(s);
	pthread_sigmask(how, A(1) ? &set : NULL, &old);
	if (A(2)) *(uint32_t *)G2H(A(2)) = old;
	if (A(1) && pthread_main_np()) {
		sigset_t now;
		pthread_sigmask(SIG_SETMASK, NULL, &now);
		pthread_mutex_lock(&lock);
		main_mask = now;
		// a handler that is running for one of them ends first
		const struct timespec at_most = { 1, 0 };
		while (running & main_mask)
			if (pthread_cond_timedwait_relative_np(&done, &lock, &at_most)) break;
		const int look = (pending & ~main_mask) != 0;
		pthread_mutex_unlock(&lock);
		const struct note again = { 0 };
		if (look && to_us >= 0) write(to_us, &again, sizeof again);
	}
	RET(0);
}

// a signal the program sends itself: its handler, now, unless it is blocked
static int send_self(int sig)
{
	if (sig < 1 || sig >= NSIG) return 0;
	sigset_t mask = 0;
	pthread_sigmask(SIG_SETMASK, NULL, &mask);
	pthread_mutex_lock(&lock);
	const int ours = table[sig].handler > 1;
	pthread_mutex_unlock(&lock);
	if (!ours || (mask & bit(sig))) return 0;
	const struct note n = { .sig = sig };	// macOS gives no sender here either
	call_handler(&n);
	return 1;
}
static void t_raise(uint32_t *args, struct hres *r) { RET(send_self((int)A(0)) ? 0 : raise((int)A(0))); }
static void t_kill(uint32_t *args, struct hres *r)
{
	RET((pid_t)A(0) == getpid() && send_self((int)A(1)) ? 0 : kill((pid_t)A(0), (int)A(1)));
}

static struct hfn signal_fns[] = {
	R("_sigaction", t_sigaction), R("_signal", t_signal), R("_bsd_signal", t_signal),
	R("_sigprocmask", t_sigprocmask), R("_pthread_sigmask", t_sigprocmask),
	R("_raise", t_raise), R("_kill", t_kill), R("_kill$UNIX2003", t_kill),
};
void thunks_signals_init(void) { REGISTER(signal_fns); }
