// POSIX asynchronous I/O with the i386 struct aiocb (48 bytes): write a block,
// read it back at an offset, wait with aio_suspend, then aio_error/aio_return.
struct sigevent32 { int notify, signo; void *value, *fn, *attr; };
struct aiocb {
	int fildes;
	long long offset;
	volatile void *buf;
	unsigned long nbytes;
	int reqprio;
	struct sigevent32 sigevent;
	int lio_opcode;
};
_Static_assert(sizeof(struct aiocb) == 48, "i386 aiocb size");
_Static_assert(__builtin_offsetof(struct aiocb, buf) == 12, "i386 aio_buf offset");
struct timespec32 { long sec, nsec; };

extern int aio_read(struct aiocb *), aio_write(struct aiocb *), aio_error(const struct aiocb *);
extern long aio_return(struct aiocb *);
extern int aio_suspend(const struct aiocb *const[], int, const struct timespec32 *);
extern int mkstemp(char *);
extern int close(int), unlink(const char *);

static int wait_done(struct aiocb *cb)
{
	const struct aiocb *l[1] = { cb };
	struct timespec32 t = { 5, 0 };
	for (int i = 0; i < 100 && aio_error(cb) == 36 /* EINPROGRESS */; i++)
		if (aio_suspend(l, 1, &t)) return 0;
	return aio_error(cb) == 0;
}

int main(void)
{
	char path[] = "/tmp/mac32-aio-XXXXXX";
	int fd = mkstemp(path);
	if (fd < 0) return 1;
	char out[64], in[16];
	for (int i = 0; i < 64; i++) out[i] = (char)('A' + i % 26);
	struct aiocb w = { .fildes = fd, .offset = 0, .buf = out, .nbytes = sizeof out };
	if (aio_write(&w)) return 2;
	if (!wait_done(&w) || aio_return(&w) != 64) return 3;

	struct aiocb r = { .fildes = fd, .offset = 30, .buf = in, .nbytes = sizeof in };
	if (aio_read(&r)) return 4;
	if (!wait_done(&r) || aio_return(&r) != 16) return 5;
	for (int i = 0; i < 16; i++) if (in[i] != out[30 + i]) return 6;
	if (aio_return(&r) != -1) return 7;	// a finished request is gone
	close(fd);
	unlink(path);
	return 0;
}
