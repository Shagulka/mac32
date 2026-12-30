// The main thread waits on a condition for a worker, and the worker changes a
// window, which AppKit only allows on the main thread. Neither may wait for ever.
extern void *NSClassFromString(const void *);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);
extern int pthread_mutex_lock(void *), pthread_mutex_unlock(void *);
extern int pthread_cond_wait(void *, void *), pthread_cond_signal(void *);
extern int pthread_cond_timedwait(void *, void *, const void *);
extern int usleep(unsigned);
extern long time(long *);
extern unsigned alarm(unsigned);
#define MSG(o, s, ...) objc_msgSend(o, sel_registerName(s), ##__VA_ARGS__)

static struct { long sig; char rest[40]; } mutex = { 0x32AAABA7, { 0 } };
static struct { long sig; char rest[24]; } cond = { 0x3CB0B1BB, { 0 } };
static void *window;
static void *class_of(const char *name) { return NSClassFromString(CFStringCreateWithCString(0, name, 0x600)); }
static int done, rounds;

static void *worker(void *late)
{
	if (late) usleep(3000);		// the main thread is asleep by now
	MSG(window, "setReleasedWhenClosed:", 0);
	pthread_mutex_lock(&mutex);
	done = 1;
	pthread_cond_signal(&cond);
	pthread_mutex_unlock(&mutex);
	return 0;
}

int main(void)
{
	alarm(30);
	MSG(class_of("NSApplication"), "sharedApplication");
	window = MSG(MSG(class_of("NSWindow"), "alloc"), "init");
	if (!window) return 1;
	for (; rounds < 400; rounds++) {
		void *t;
		done = 0;
		if (pthread_create(&t, 0, worker, rounds % 2 ? (void *)1 : 0)) return 2;
		pthread_mutex_lock(&mutex);
		while (!done) {
			long until[2] = { time(0) + 20, 0 };
			int rc = rounds % 4 < 2 ? pthread_cond_wait(&cond, &mutex) : pthread_cond_timedwait(&cond, &mutex, until);
			if (rc) return 3;
		}
		pthread_mutex_unlock(&mutex);
		pthread_join(t, 0);
	}
	return 0;
}
