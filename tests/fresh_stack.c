// main starts on stack that nothing has used: what the program's static
// initializers left on the stack is gone. (Some programs read locals they
// never set and get zeros on a Mac.)
#define SIZE (64 * 1024)

static void __attribute__((noinline)) dirty(void)
{
	volatile unsigned char buffer[SIZE];
	for (int i = 0; i < SIZE; i++) buffer[i] = 0xa5;
}

__attribute__((constructor)) static void initializer(void) { dirty(); }

static int __attribute__((noinline)) dirty_bytes(void)
{
	volatile unsigned char buffer[SIZE];	// not set on purpose
	int n = 0;
	for (int i = 0; i < SIZE; i++) n += buffer[i] == 0xa5;
	return n;
}

int main(void)
{
	return dirty_bytes() ? 1 : 0;
}
