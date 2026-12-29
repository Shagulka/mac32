// Two OpenGL contexts that share nothing number their buffers alike. Mapping
// the big buffer of one must not go by the size of the other's small one.
extern int CGLChoosePixelFormat(const int *, void **, int *);
extern int CGLCreateContext(void *, void *, void **);
extern int CGLSetCurrentContext(void *);
extern void glGenBuffers(int, unsigned *);
extern void glBindBuffer(unsigned, unsigned);
extern void glBufferData(unsigned, int, const void *, unsigned);
extern void *glMapBuffer(unsigned, unsigned);
extern unsigned char glUnmapBuffer(unsigned);
extern void glGetBufferSubData(unsigned, int, int, void *);
extern unsigned long malloc_size(const void *);
extern void *memset(void *, int, unsigned long);

#define ARRAY_BUFFER 0x8892
#define STATIC_DRAW  0x88E4
#define WRITE_ONLY   0x88B9
#define BIG (1 << 20)

static unsigned buffer(void *ctx, int size)
{
	unsigned name = 0;
	CGLSetCurrentContext(ctx);
	glGenBuffers(1, &name);
	glBindBuffer(ARRAY_BUFFER, name);
	glBufferData(ARRAY_BUFFER, size, 0, STATIC_DRAW);
	return name;
}

int main(void)
{
	int attr[] = { 0 }, n;
	void *pf = 0, *a = 0, *b = 0;
	unsigned char last = 0;
	if (CGLChoosePixelFormat(attr, &pf, &n) || !pf) return 0;	// a Mac with no OpenGL (a build server)
	if (CGLCreateContext(pf, 0, &a) || CGLCreateContext(pf, 0, &b)) return 0;
	if (buffer(a, BIG) != buffer(b, 64)) return 0;		// not numbered alike: nothing to test
	CGLSetCurrentContext(a);
	void *p = glMapBuffer(ARRAY_BUFFER, WRITE_ONLY);
	if (!p) return 1;
	if (malloc_size(p) < BIG) return 2;
	memset(p, 0xab, BIG);
	if (!glUnmapBuffer(ARRAY_BUFFER)) return 3;
	glGetBufferSubData(ARRAY_BUFFER, BIG - 1, 1, &last);
	return last == 0xab ? 0 : 4;
}
