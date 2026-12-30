// NSSetUncaughtExceptionHandler: the program's handler is kept and given back.
typedef void handler(void *exception);
extern void NSSetUncaughtExceptionHandler(handler *);
extern handler *NSGetUncaughtExceptionHandler(void);

static void on_exception(void *exception) { (void)exception; }

int main(void)
{
	if (NSGetUncaughtExceptionHandler()) return 1;
	NSSetUncaughtExceptionHandler(on_exception);
	if (NSGetUncaughtExceptionHandler() != on_exception) return 2;
	NSSetUncaughtExceptionHandler(0);
	return NSGetUncaughtExceptionHandler() ? 3 : 0;
}
