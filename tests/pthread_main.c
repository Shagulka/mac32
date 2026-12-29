// pthread_main_np: 1 on the thread that runs main, 0 on any other.
extern int pthread_main_np(void);
extern int pthread_create(void **thread, const void *attr, void *(*start)(void *), void *arg);
extern int pthread_join(void *thread, void **result);

static void *on_thread(void *arg) { return (void *)(long)(pthread_main_np() + 10); }

int main(void)
{
	if (pthread_main_np() != 1) return 1;
	void *thread = 0, *result = 0;
	if (pthread_create(&thread, 0, on_thread, 0) || pthread_join(thread, &result)) return 2;
	return (long)result == 10 ? 0 : 3;
}
