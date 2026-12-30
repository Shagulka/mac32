// Carbon event loop timers call the program back with its data, repeat at
// their interval, can be rescheduled and removed; RunApplicationEventLoop
// returns after QuitApplicationEventLoop.
typedef void *EventLoopRef, *EventLoopTimerRef;
typedef void timer_proc(EventLoopTimerRef, void *);
extern EventLoopRef GetCurrentEventLoop(void);
extern EventLoopRef GetMainEventLoop(void);
extern int InstallEventLoopTimer(EventLoopRef, double delay, double interval, timer_proc *, void *data, EventLoopTimerRef *);
extern int RemoveEventLoopTimer(EventLoopTimerRef);
extern int SetEventLoopTimerNextFireTime(EventLoopTimerRef, double);
extern int RunCurrentEventLoop(double seconds);
extern void RunApplicationEventLoop(void);
extern void QuitApplicationEventLoop(void);
extern unsigned GetDblTime(void);

static int ticks;
static EventLoopTimerRef seen;
static void tick(EventLoopTimerRef timer, void *data)
{
	seen = timer;
	*(int *)data += 1;
}
static void quit(EventLoopTimerRef timer, void *data)
{
	(void)timer;
	*(int *)data = 1;
	QuitApplicationEventLoop();
}

int main(void)
{
	EventLoopRef loop = GetCurrentEventLoop();
	if (!loop || loop != GetMainEventLoop()) return 1;
	EventLoopTimerRef timer = 0;
	if (InstallEventLoopTimer(loop, 0.01, 0.01, tick, &ticks, &timer) || !timer) return 2;
	for (int i = 0; i < 50 && ticks < 3; i++) RunCurrentEventLoop(0.05);
	if (ticks < 3 || seen != timer) return 3;
	if (SetEventLoopTimerNextFireTime(timer, 1000.0)) return 4;	// far away: no more ticks
	int before = ticks;
	RunCurrentEventLoop(0.1);
	if (ticks != before) return 5;
	if (RemoveEventLoopTimer(timer)) return 6;

	int quitted = 0;
	EventLoopTimerRef once = 0;
	if (InstallEventLoopTimer(loop, 0.02, 0, quit, &quitted, &once)) return 7;
	RunApplicationEventLoop();
	if (!quitted) return 8;
	RemoveEventLoopTimer(once);
	return GetDblTime() > 0 ? 0 : 9;
}
