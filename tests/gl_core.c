// OpenGL 3.2 core profile: a context, core-only functions (vertex arrays,
// glGetStringi), the context's share group, and buffer ranges mapped into the program's memory. A write
// to part of a range leaves the rest of the buffer as it was.
typedef unsigned int GLenum, GLuint, GLbitfield;
typedef int GLint, GLsizei;
typedef long GLintptr, GLsizeiptr;
extern int CGLChoosePixelFormat(const int *attributes, void **pixel_format, GLint *count);
extern int CGLCreateContext(void *pixel_format, void *share, void **context);
extern int CGLSetCurrentContext(void *context);
extern void *CGLGetShareGroup(void *context);
extern int CGLClearDrawable(void *context);
extern const unsigned char *glGetString(GLenum);
extern const unsigned char *glGetStringi(GLenum, GLuint);
extern void glGetIntegerv(GLenum, GLint *);
extern GLenum glGetError(void);
extern void glGenVertexArrays(GLsizei, GLuint *);
extern void glBindVertexArray(GLuint);
extern void glGenBuffers(GLsizei, GLuint *);
extern void glBindBuffer(GLenum, GLuint);
extern void glBufferData(GLenum, GLsizeiptr, const void *, GLenum);
extern void glGetBufferSubData(GLenum, GLintptr, GLsizeiptr, void *);
extern void *glMapBufferRange(GLenum, GLintptr, GLsizeiptr, GLbitfield);
extern void glFlushMappedBufferRange(GLenum, GLintptr, GLsizeiptr);
extern unsigned char glUnmapBuffer(GLenum);
extern void glDeleteBuffers(GLsizei, const GLuint *);
extern void glGenFramebuffers(GLsizei, GLuint *);
extern void glBindFramebuffer(GLenum, GLuint);

enum {
	kCGLPFAAccelerated = 73, kCGLPFAOpenGLProfile = 99, kCGLOGLPVersion_3_2_Core = 0x3200,
	GL_VERSION = 0x1F02, GL_EXTENSIONS = 0x1F03, GL_NUM_EXTENSIONS = 0x821D,
	GL_ARRAY_BUFFER = 0x8892, GL_DYNAMIC_DRAW = 0x88E8,
	GL_MAP_READ_BIT = 1, GL_MAP_WRITE_BIT = 2, GL_MAP_INVALIDATE_RANGE_BIT = 4, GL_MAP_FLUSH_EXPLICIT_BIT = 0x10,
	GL_FRAMEBUFFER = 0x8D40, GL_FRAMEBUFFER_BINDING = 0x8CA6, GL_INVALID_OPERATION = 0x502,
};

int main(void)
{
	const int attributes[] = { kCGLPFAOpenGLProfile, kCGLOGLPVersion_3_2_Core, kCGLPFAAccelerated, 0 };
	void *format = 0, *context = 0;
	GLint count = 0;
	if (CGLChoosePixelFormat(attributes, &format, &count) || !format) return 1;
	if (CGLCreateContext(format, 0, &context) || !context || CGLSetCurrentContext(context)) return 2;
	if (!CGLGetShareGroup(context) || CGLClearDrawable(context)) return 15;
	const unsigned char *version = glGetString(GL_VERSION);
	if (!version || version[0] < '3' || version[0] > '9') return 3;

	GLint extensions = 0;
	glGetIntegerv(GL_NUM_EXTENSIONS, &extensions);
	if (extensions < 1 || !glGetStringi(GL_EXTENSIONS, 0)) return 4;
	GLuint array = 0;
	glGenVertexArrays(1, &array);
	glBindVertexArray(array);
	if (!array || glGetError()) return 5;

	// framebuffers: bound, and a name that glGenFramebuffers did not make is refused
	GLuint fbo = 0;
	GLint bound = -1;
	glGenFramebuffers(1, &fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, fbo);
	glGetIntegerv(GL_FRAMEBUFFER_BINDING, &bound);
	if (!fbo || bound != (GLint)fbo || glGetError()) return 16;
	glBindFramebuffer(GL_FRAMEBUFFER, fbo + 77);
	if (glGetError() != GL_INVALID_OPERATION) return 17;
	glBindFramebuffer(GL_FRAMEBUFFER, 0);

	unsigned char data[256], back[256];
	for (int i = 0; i < 256; i++) data[i] = (unsigned char)i;
	GLuint buffer = 0;
	glGenBuffers(1, &buffer);
	glBindBuffer(GL_ARRAY_BUFFER, buffer);
	glBufferData(GL_ARRAY_BUFFER, sizeof data, data, GL_DYNAMIC_DRAW);

	// write 8 bytes of a 32-byte range
	unsigned char *p = glMapBufferRange(GL_ARRAY_BUFFER, 64, 32, GL_MAP_WRITE_BIT);
	if (!p) return 6;
	for (int i = 0; i < 8; i++) p[i] = 0xab;
	if (!glUnmapBuffer(GL_ARRAY_BUFFER)) return 7;
	glGetBufferSubData(GL_ARRAY_BUFFER, 0, sizeof back, back);
	for (int i = 0; i < 256; i++)
		if (back[i] != (i >= 64 && i < 72 ? 0xab : i)) return 8;

	// explicit flush of part of a range, offset from the range start
	p = glMapBufferRange(GL_ARRAY_BUFFER, 128, 32, GL_MAP_WRITE_BIT | GL_MAP_FLUSH_EXPLICIT_BIT | GL_MAP_INVALIDATE_RANGE_BIT);
	if (!p) return 9;
	for (int i = 0; i < 4; i++) p[i] = 0xcd;
	glFlushMappedBufferRange(GL_ARRAY_BUFFER, 0, 4);
	if (!glUnmapBuffer(GL_ARRAY_BUFFER)) return 10;
	glGetBufferSubData(GL_ARRAY_BUFFER, 128, 4, back);
	for (int i = 0; i < 4; i++) if (back[i] != 0xcd) return 11;

	// read mapping
	p = glMapBufferRange(GL_ARRAY_BUFFER, 60, 8, GL_MAP_READ_BIT);
	if (!p || p[3] != 63 || p[4] != 0xab) return 12;
	if (!glUnmapBuffer(GL_ARRAY_BUFFER)) return 13;
	glDeleteBuffers(1, &buffer);
	return glGetError() ? 14 : 0;
}
