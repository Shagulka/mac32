// ReceiveNextEvent: a program that waits for events this way still gets its
// run loop timers while it waits, and the wait lasts about as long as asked.
typedef struct { long version; void *info; void *retain, *release, *description; } TimerContext;
extern const void *kCFRunLoopDefaultMode;
extern long ReceiveNextEvent(unsigned long count, const void *types, double timeout, unsigned char pull, void **event);
extern double CFAbsoluteTimeGetCurrent(void);
extern void *CFRunLoopGetCurrent(void);
extern void *CFRunLoopTimerCreate(const void *, double fire, double interval, unsigned long flags, long order,
	void *callback, TimerContext *);
extern void CFRunLoopAddTimer(void *loop, void *timer, const void *mode);

enum { eventLoopTimedOutErr = -9875 };

static void on_timer(void *timer, void *info) { ++*(int *)info; }

int main(void)
{
	int fired = 0;
	TimerContext context = { 0, &fired, 0, 0, 0 };
	void *timer = CFRunLoopTimerCreate(0, CFAbsoluteTimeGetCurrent() + 0.05, 0, 0, 0, on_timer, &context);
	if (!timer) return 1;
	CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopDefaultMode);

	void *event = (void *)1;
	double start = CFAbsoluteTimeGetCurrent();
	for (int i = 0; i < 100 && !fired; i++)
		if (ReceiveNextEvent(0, 0, 0.02, 1, &event) != eventLoopTimedOutErr || event) return 2;
	double waited = CFAbsoluteTimeGetCurrent() - start;
	if (!fired) return 3;
	if (waited < 0.04 || waited > 1.0) return 4;

	// no timeout: comes straight back
	start = CFAbsoluteTimeGetCurrent();
	if (ReceiveNextEvent(0, 0, 0.0, 1, &event) != eventLoopTimedOutErr) return 5;
	return CFAbsoluteTimeGetCurrent() - start < 0.05 ? 0 : 6;
}
