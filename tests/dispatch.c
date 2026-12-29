// libdispatch: work given as a function and a context, queues, groups,
// semaphores and 64-bit times.
typedef void (^work_t)(void);
extern void *dispatch_get_global_queue(long priority, unsigned long flags);
extern void *dispatch_queue_create(const char *label, void *attr);
extern void dispatch_async_f(void *queue, void *context, void (*work)(void *));
extern void dispatch_sync_f(void *queue, void *context, void (*work)(void *));
extern void *dispatch_group_create(void);
extern void dispatch_group_async(void *group, void *queue, work_t work);
extern long dispatch_group_wait(void *group, unsigned long long timeout);
extern void *dispatch_semaphore_create(long value);
extern long dispatch_semaphore_wait(void *semaphore, unsigned long long timeout);
extern long dispatch_semaphore_signal(void *semaphore);
extern unsigned long long dispatch_time(unsigned long long when, long long delta);
extern void dispatch_release(void *object);

#define FOREVER (~0ULL)
#define NOW 0ULL

struct job { void *done; int value; };

static void add_one(void *context) { ((struct job *)context)->value++; }
static void add_ten_and_signal(void *context)
{
	struct job *job = context;
	job->value += 10;
	dispatch_semaphore_signal(job->done);
}

int main(void)
{
	void *global = dispatch_get_global_queue(0, 0);
	void *serial = dispatch_queue_create("mac32.test", 0);
	void *done = dispatch_semaphore_create(0);
	if (!global || !serial || !done) return 1;

	// an empty semaphore times out; the wait returns non-zero
	if (!dispatch_semaphore_wait(done, dispatch_time(NOW, 20 * 1000 * 1000))) return 2;

	struct job job = { done, 0 };
	dispatch_sync_f(serial, &job, add_one);
	if (job.value != 1) return 3;

	dispatch_async_f(global, &job, add_ten_and_signal);
	if (dispatch_semaphore_wait(done, FOREVER)) return 4;
	if (job.value != 11) return 5;

	void *group = dispatch_group_create();
	if (!group) return 6;
	static int counts[8];
	for (int i = 0; i < 8; i++)
		dispatch_group_async(group, global, ^{ counts[i] = i + 1; });
	if (dispatch_group_wait(group, FOREVER)) return 7;
	for (int i = 0; i < 8; i++) if (counts[i] != i + 1) return 8;

	dispatch_release(group);
	dispatch_release(done);
	dispatch_release(serial);
	return 0;
}
