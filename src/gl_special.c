// OpenGL calls that cannot be plain signature thunks: arrays of pointers,
// pointer results, and mapped buffers (host mappings sit above 4 GB, so the
// guest writes into a low shadow copy that we push back on flush/unmap).
#include <OpenGL/glu.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <string.h>
#include <pthread.h>
#include "thunks.h"
#include "metal_present.h"

// OpenGL 3.2 core names that gl.h does not declare (gl3.h cannot be mixed with it)
extern void *glMapBufferRange(GLenum target, GLintptr offset, GLsizeiptr length, GLbitfield access);
extern void glFlushMappedBufferRange(GLenum target, GLintptr offset, GLsizeiptr length);
#ifndef GL_MAP_READ_BIT
#define GL_MAP_READ_BIT 0x0001
#define GL_MAP_WRITE_BIT 0x0002
#define GL_MAP_INVALIDATE_RANGE_BIT 0x0004
#define GL_MAP_INVALIDATE_BUFFER_BIT 0x0008
#define GL_MAP_FLUSH_EXPLICIT_BIT 0x0010
#endif
#ifndef GL_COPY_READ_BUFFER
#define GL_COPY_READ_BUFFER 0x8F36
#define GL_COPY_WRITE_BUFFER 0x8F37
#endif
#ifndef GL_UNIFORM_BUFFER
#define GL_UNIFORM_BUFFER 0x8A11
#define GL_UNIFORM_BUFFER_BINDING 0x8A28
#endif
#ifndef GL_TEXTURE_BUFFER
#define GL_TEXTURE_BUFFER 0x8C2A
#define GL_TEXTURE_BINDING_BUFFER 0x8C2C
#endif
#ifndef GL_TRANSFORM_FEEDBACK_BUFFER
#define GL_TRANSFORM_FEEDBACK_BUFFER 0x8C8E
#define GL_TRANSFORM_FEEDBACK_BUFFER_BINDING 0x8C8F
#endif

// array of 32-bit guest pointers -> host array
static const void **ptrs(g32 arr, int n)
{
	const void **h = malloc(sizeof *h * (size_t)(n > 0 ? n : 1));
	for (int i = 0; i < n; i++) {
		g32 p = ((g32 *)G2H(arr))[i];
		h[i] = p ? G2H(p) : NULL;
	}
	return h;
}
int m32_twd_shadow_fix = 0;
extern int m32_metal_in_ui_pass(void);

// Fixes Telltale's broken Mac hlsl2glsl shadow PCF shaders:
// 1) Rewrites `vec4(step (edge, Depths*.x))` -> `step (vec4(edge), Depths*)`
//    (the shipped shaders discarded Depths.y/.z/.w, breaking PCF into blocky stripes).
// 2) Scales DeltaUVXBOX / DeltaUVXBOXStatic filter offsets when shadow maps
//    are upgraded from 512x512 to 2048x2048.
static char *patch_twd_shadow_glsl(GLsizei count, const GLchar *const *strings, const GLint *lengths)
{
	if (!m32_twd_shadow_fix || count <= 0 || !strings) return NULL;
	size_t total = 0;
	for (GLsizei i = 0; i < count; i++) {
		if (!strings[i]) continue;
		total += (lengths && lengths[i] >= 0) ? (size_t)lengths[i] : strlen(strings[i]);
	}
	if (total < 20) return NULL;
	char *src = malloc(total + 1);
	if (!src) return NULL;
	size_t pos = 0;
	for (GLsizei i = 0; i < count; i++) {
		if (!strings[i]) continue;
		size_t n = (lengths && lengths[i] >= 0) ? (size_t)lengths[i] : strlen(strings[i]);
		memcpy(src + pos, strings[i], n);
		pos += n;
	}
	src[pos] = '\0';

	if (strncmp(src, "//SceneShadowBuffer", 19) != 0 || !strstr(src, "vec4(step (")) {
		free(src);
		return NULL;
	}

	size_t cap = total * 2 + 1024;
	char *out = malloc(cap);
	if (!out) { free(src); return NULL; }
	size_t olen = 0;

	const char *p = src;
	while (*p) {
		const char *nl = strchr(p, '\n');
		size_t llen = nl ? (size_t)(nl - p + 1) : strlen(p);
		int has_vec2   = (memmem(p, llen, "= vec2(", 7) != NULL);
		int is_delta8  = (has_vec2 && memmem(p, llen, "DeltaUVXBOXStatic", 17) != NULL);
		int is_delta16 = (has_vec2 && !is_delta8 && memmem(p, llen, "DeltaUVXBOX", 11) != NULL);

		const char *q = p, *end = p + llen;
		while (q < end) {
			if (olen + 256 > cap) {
				cap *= 2;
				char *tmp = realloc(out, cap);
				if (!tmp) { free(out); free(src); return NULL; }
				out = tmp;
			}
			// Rewrite `vec4(step (<edge>, <var>.x))` -> `step (vec4(<edge>), <var>)`
			if ((size_t)(end - q) > 16 && memcmp(q, "vec4(step (", 11) == 0) {
				const char *es = q + 11;
				const char *comma = memmem(es, (size_t)(end - es), ", ", 2);
				const char *close = comma ? memmem(comma + 2, (size_t)(end - (comma + 2)), ".x))", 4) : NULL;
				if (comma && close && (size_t)(comma - es) < 64 && (size_t)(close - (comma + 2)) < 64) {
					size_t elen = (size_t)(comma - es);
					size_t vlen = (size_t)(close - (comma + 2));
					memcpy(out + olen, "step (vec4(", 11); olen += 11;
					memcpy(out + olen, es, elen); olen += elen;
					memcpy(out + olen, "), ", 3); olen += 3;
					memcpy(out + olen, comma + 2, vlen); olen += vlen;
					out[olen++] = ')';
					q = close + 4;
					continue;
				}
			}
			// Scale PCF offsets on DeltaUV lines (all 8 lights: DeltaUVXBOX, _i0, _i0_i1, ...) for 1024x1024 shadow maps
			if (is_delta16) {
				if ((size_t)(end - q) >= 6 && memcmp(q, "0.0035", 6) == 0) {
					memcpy(out + olen, "0.0014", 6); olen += 6;
					q += 6;
					continue;
				}
				if ((size_t)(end - q) >= 5 && memcmp(q, "0.007", 5) == 0) {
					memcpy(out + olen, "0.0032", 6); olen += 6;
					q += 5;
					continue;
				}
			} else if (is_delta8) {
				if ((size_t)(end - q) >= 4 && memcmp(q, "0.01", 4) == 0) {
					memcpy(out + olen, "0.0024", 6); olen += 6;
					q += 4;
					continue;
				}
			}
			out[olen++] = *q++;
		}
		p = end;
	}
	out[olen] = '\0';
	free(src);
	return out;
}

static char *patch_twd_batch_glsl(GLuint sh, const char *src);
static void batch_clear_shader(GLuint sh);
static void t_glShaderSource(uint32_t *args, struct hres *r)
{
	(void)r;
	batch_clear_shader(A(0));
	const void **s = ptrs(A(2), (int)A(1));
	const GLint *lens = A(3) ? G2H(A(3)) : NULL;
	char *patched = patch_twd_shadow_glsl((GLsizei)A(1), (const GLchar *const *)s, lens);
	if (patched) {
		char *b = patch_twd_batch_glsl(A(0), patched);
		if (b) { free(patched); patched = b; }
		const GLchar *ps = patched;
		glShaderSource(A(0), 1, &ps, NULL);
		free(patched);
	} else {
		// Concatenate only if batcher is enabled for TWD
		char *b = NULL;
		if (m32_twd_shadow_fix && A(1) > 0 && s) {
			size_t tot = 0;
			for (GLsizei i = 0; i < (GLsizei)A(1); i++)
				if (s[i]) tot += (lens && lens[i] >= 0) ? (size_t)lens[i] : strlen((const char *)s[i]);
			if (tot > 40 && tot < 131072) {
				char *cat = malloc(tot + 1);
				if (cat) {
					size_t pos = 0;
					for (GLsizei i = 0; i < (GLsizei)A(1); i++) {
						if (!s[i]) continue;
						size_t n = (lens && lens[i] >= 0) ? (size_t)lens[i] : strlen((const char *)s[i]);
						memcpy(cat + pos, s[i], n); pos += n;
					}
					cat[pos] = '\0';
					b = patch_twd_batch_glsl(A(0), cat);
					free(cat);
				}
			}
		}
		if (b) {
			const GLchar *ps = b;
			glShaderSource(A(0), 1, &ps, NULL);
			free(b);
		} else {
			glShaderSource(A(0), (GLsizei)A(1), (const GLchar *const *)s, lens);
		}
	}
	free(s);
}
static void t_glShaderSourceARB(uint32_t *args, struct hres *r)
{
	(void)r;
	batch_clear_shader(A(0));
	const void **s = ptrs(A(2), (int)A(1));
	const GLint *lens = A(3) ? G2H(A(3)) : NULL;
	char *patched = patch_twd_shadow_glsl((GLsizei)A(1), (const GLchar *const *)s, lens);
	if (patched) {
		char *b = patch_twd_batch_glsl(A(0), patched);
		if (b) { free(patched); patched = b; }
		const GLcharARB *ps = patched;
		glShaderSourceARB((GLhandleARB)(uintptr_t)A(0), 1, &ps, NULL);
		free(patched);
	} else {
		char *b = NULL;
		if (m32_twd_shadow_fix && A(1) > 0 && s) {
			size_t tot = 0;
			for (GLsizei i = 0; i < (GLsizei)A(1); i++)
				if (s[i]) tot += (lens && lens[i] >= 0) ? (size_t)lens[i] : strlen((const char *)s[i]);
			if (tot > 40 && tot < 131072) {
				char *cat = malloc(tot + 1);
				if (cat) {
					size_t pos = 0;
					for (GLsizei i = 0; i < (GLsizei)A(1); i++) {
						if (!s[i]) continue;
						size_t n = (lens && lens[i] >= 0) ? (size_t)lens[i] : strlen((const char *)s[i]);
						memcpy(cat + pos, s[i], n); pos += n;
					}
					cat[pos] = '\0';
					b = patch_twd_batch_glsl(A(0), cat);
					free(cat);
				}
			}
		}
		if (b) {
			const GLcharARB *ps = b;
			glShaderSourceARB((GLhandleARB)(uintptr_t)A(0), 1, &ps, NULL);
			free(b);
		} else {
			glShaderSourceARB((GLhandleARB)(uintptr_t)A(0), (GLsizei)A(1), (const GLcharARB **)s, lens);
		}
	}
	free(s);
}
static void t_glMultiDrawElements(uint32_t *args, struct hres *r)
{
	(void)r;
	// index "pointers" are offsets when an element buffer is bound: keep the values
	int n = (int)A(4);
	const void **h = malloc(sizeof *h * (size_t)(n > 0 ? n : 1));
	for (int i = 0; i < n; i++) h[i] = (const void *)(uintptr_t)((g32 *)G2H(A(3)))[i];
	glMultiDrawElements(A(0), G2H(A(1)), A(2), (const GLvoid *const *)h, n);
	free(h);
}
static void t_glTransformFeedbackVaryingsEXT(uint32_t *args, struct hres *r)
{
	(void)r;
	const void **s = ptrs(A(2), (int)A(1));
	glTransformFeedbackVaryingsEXT(A(0), (GLsizei)A(1), (const GLchar *const *)s, A(3));
	free(s);
}
extern void glTransformFeedbackVaryings(GLuint, GLsizei, const GLchar *const *, GLenum);
static void t_glTransformFeedbackVaryings(uint32_t *args, struct hres *r)
{
	(void)r;
	const void **varyings = ptrs(A(2), (GLsizei)A(1));
	glTransformFeedbackVaryings(A(0), (GLsizei)A(1), (const GLchar *const *)varyings, A(3));
	free(varyings);
}
static void t_glGetAttachedObjectsARB(uint32_t *args, struct hres *r)
{
	(void)r;
	int max = (int)A(1);
	GLhandleARB h[256];
	GLsizei n = 0;
	glGetAttachedObjectsARB((GLhandleARB)(uintptr_t)A(0), max < 256 ? max : 256, &n, h);
	if (A(2)) *(int32_t *)G2H(A(2)) = n;
	for (int i = 0; i < n; i++) ((uint32_t *)G2H(A(3)))[i] = (uint32_t)(uintptr_t)h[i];
}
// pointer queries: the values were set by the guest, so they fit in 32 bits
static void put_ptr(g32 dst, void *p) { *(g32 *)G2H(dst) = (g32)(uintptr_t)p; }
static void t_glGetPointerv(uint32_t *args, struct hres *r) { (void)r; void *p = NULL; glGetPointerv(A(0), &p); put_ptr(A(1), p); }
static void t_glGetVertexAttribPointerv(uint32_t *args, struct hres *r) { (void)r; void *p = NULL; glGetVertexAttribPointerv(A(0), A(1), &p); put_ptr(A(2), p); }

// glGetString results are kept for good: programs hold on to them. The
// version and extension strings can differ between contexts in one process.
extern const GLubyte *glGetStringi(GLenum name, GLuint index);
static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
struct gl_string { struct gl_string *next; g32 value; };
static struct gl_string *strings;

static g32 keep_string(const GLubyte *value)
{
	if (!value) return 0;
	pthread_mutex_lock(&lk);
	for (struct gl_string *item = strings; item; item = item->next) {
		if (!strcmp(G2H(item->value), (const char *)value)) {
			pthread_mutex_unlock(&lk);
			return item->value;
		}
	}
	g32 address = gstrdup((const char *)value);
	struct gl_string *item = malloc(sizeof(*item));
	if (item) {
		*item = (struct gl_string){strings, address};
		strings = item;
	}
	pthread_mutex_unlock(&lk);
	return address;
}

static void t_glGetString(uint32_t *args, struct hres *r) { RET(keep_string(glGetString(A(0)))); }
static void t_glGetStringi(uint32_t *args, struct hres *r) { RET(keep_string(glGetStringi(A(0), A(1)))); }

// ---- mapped buffers ---------------------------------------------------------
// One shadow per buffer object name, kept between maps and freed when the
// buffer is deleted. (Mapping state is per context in GL; the game uses one.)
struct mapping { GLuint buf; void *host; g32 shadow; uint32_t cap, size, off, buf_size; int explicit_flush, flushed, write, has_buf_size, flushable; uint8_t *ibo_copy; uint32_t ibo_bytes; uint8_t *vbo_copy; uint32_t vbo_bytes; };
static struct mapping *maps;
static uint32_t nmaps, capmaps;
static GLuint s_bound_buf[4];
static int s_bound_buf_valid[4];
static int s_in_dlist = 0;
int m32_gl_in_dlist(void) { return s_in_dlist; }
static inline int gl_cache_on(void) { return m32_telltale_mode && !s_in_dlist; }
static void batch_invalidate_buf(GLuint buf);
static void batch_reset_active(void);
void m32_gl_flush_batch(void);

static int buf_target_idx(GLenum target)
{
	switch (target) {
	case GL_ARRAY_BUFFER: return 0;
	case GL_ELEMENT_ARRAY_BUFFER: return 1;
	case GL_PIXEL_PACK_BUFFER: return 2;
	case GL_PIXEL_UNPACK_BUFFER: return 3;
	default: return -1;
	}
}
static GLenum binding_of(GLenum target)
{
	switch (target) {
	case GL_ARRAY_BUFFER: return GL_ARRAY_BUFFER_BINDING;
	case GL_ELEMENT_ARRAY_BUFFER: return GL_ELEMENT_ARRAY_BUFFER_BINDING;
	case GL_PIXEL_PACK_BUFFER: return GL_PIXEL_PACK_BUFFER_BINDING;
	case GL_PIXEL_UNPACK_BUFFER: return GL_PIXEL_UNPACK_BUFFER_BINDING;
	case GL_COPY_READ_BUFFER: return GL_COPY_READ_BUFFER;		// the same names
	case GL_COPY_WRITE_BUFFER: return GL_COPY_WRITE_BUFFER;
	case GL_UNIFORM_BUFFER: return GL_UNIFORM_BUFFER_BINDING;
	case GL_TEXTURE_BUFFER: return GL_TEXTURE_BINDING_BUFFER;
	case GL_TRANSFORM_FEEDBACK_BUFFER: return GL_TRANSFORM_FEEDBACK_BUFFER_BINDING;
	default: die("glMapBuffer: unknown target %#x", target);
	}
}
static struct mapping *find_buf(GLuint b)
{
	for (uint32_t i = 0; i < nmaps; i++) if (maps[i].buf == b) return &maps[i];
	return NULL;
}
static struct mapping *mapping_for(GLenum target, int create)
{
	int ti = buf_target_idx(target);
	GLuint b = 0;
	if (gl_cache_on() && ti >= 0 && s_bound_buf_valid[ti]) {
		b = s_bound_buf[ti];
	} else {
		GLint bi = 0;
		glGetIntegerv(binding_of(target), &bi);
		b = (GLuint)bi;
		if (gl_cache_on() && ti >= 0) { s_bound_buf[ti] = b; s_bound_buf_valid[ti] = 1; }
	}
	struct mapping *m = find_buf(b);
	if (m || !create) return m;
	if (nmaps == capmaps) {
		capmaps = capmaps ? capmaps * 2 : 256;
		maps = realloc(maps, sizeof *maps * capmaps);
	}
	m = &maps[nmaps++];
	memset(m, 0, sizeof *m);
	m->buf = b;
	m->flushable = 1;
	return m;
}
static void forget_buffers(GLsizei n, const GLuint *names)
{
	for (GLsizei i = 0; i < n; i++) {
		for (int k = 0; k < 4; k++) if (s_bound_buf[k] == names[i]) s_bound_buf[k] = 0;
		batch_invalidate_buf(names[i]);
		struct mapping *m = find_buf(names[i]);
		if (!m) continue;
		gfree(m->shadow);
		free(m->ibo_copy);
		free(m->vbo_copy);
		*m = maps[--nmaps];
	}
}
static void t_glDeleteBuffers(uint32_t *args, struct hres *r)
{
	(void)r;
	forget_buffers((GLsizei)A(0), G2H(A(1)));
	glDeleteBuffers((GLsizei)A(0), G2H(A(1)));
}
static void t_glDeleteBuffersARB(uint32_t *args, struct hres *r)
{
	(void)r;
	forget_buffers((GLsizei)A(0), G2H(A(1)));
	glDeleteBuffersARB((GLsizei)A(0), G2H(A(1)));
}
static g32 shadow_map(GLenum target, void *host, uint32_t off, uint32_t size, int read, int write, int explicit_flush)
{
	if (!host) return 0;
	struct mapping *m = mapping_for(target, 1);
	if (m->cap < size) {
		gfree(m->shadow);
		m->cap = size;
		m->shadow = gmalloc(size ? size : 16);
	}
	m->host = host;
	m->size = size;
	m->off = off;
	m->write = write;
	m->explicit_flush = explicit_flush;
	m->flushed = 0;
	if (read) memcpy(G2H(m->shadow), host, size);
	return m->shadow;
}
static void t_glMapBuffer(uint32_t *args, struct hres *r)
{
	struct mapping *m = mapping_for(A(0), 1);
	GLint size = 0, flushable = GL_TRUE;
	if (m32_telltale_mode && m && m->has_buf_size) {
		size = (GLint)m->buf_size;
		flushable = m->flushable ? GL_TRUE : GL_FALSE;
	} else {
		glGetBufferParameteriv(A(0), GL_BUFFER_SIZE, &size);
		glGetBufferParameteriv(A(0), GL_BUFFER_FLUSHING_UNMAP_APPLE, &flushable);
		if (m) { m->buf_size = (uint32_t)size; m->has_buf_size = 1; m->flushable = flushable != GL_FALSE; }
	}
	void *h = glMapBuffer(A(0), A(1));
	RET(shadow_map(A(0), h, 0, (uint32_t)size, A(1) != GL_WRITE_ONLY, A(1) != GL_READ_ONLY, !flushable));
}
// Batching reads vertices and indices from copies of its own. What the program
// wrote to a mapped buffer goes there too: `off` is from the start of the mapping.
static void copy_mapped(GLenum target, const struct mapping *m, uint32_t off, uint32_t n)
{
	uint8_t *copy = target == GL_ELEMENT_ARRAY_BUFFER ? m->ibo_copy : target == GL_ARRAY_BUFFER ? m->vbo_copy : NULL;
	uint32_t bytes = target == GL_ELEMENT_ARRAY_BUFFER ? m->ibo_bytes : m->vbo_bytes;
	if (m32_telltale_mode && m->write && copy && (uint64_t)m->off + off + n <= bytes)
		memcpy(copy + m->off + off, (char *)G2H(m->shadow) + off, n);
}
static void t_glFlushMappedBufferRangeAPPLE(uint32_t *args, struct hres *r)
{
	(void)r;
	struct mapping *m = mapping_for(A(0), 0);
	if (!m) return;
	memcpy((char *)m->host + A(1), (char *)G2H(m->shadow) + A(1), A(2));
	copy_mapped(A(0), m, A(1), A(2));
	m->flushed = 1;
	glFlushMappedBufferRangeAPPLE(A(0), (GLintptr)A(1), (GLsizeiptr)A(2));
}
// target, offset, length, access. The shadow holds just the range. It starts
// as a copy of the range unless the program gives the range up (invalidate):
// at unmap the whole shadow goes back, and what the program did not write
// must not change.
static void t_glMapBufferRange(uint32_t *args, struct hres *r)
{
	GLbitfield access = A(3);
	void *h = glMapBufferRange(A(0), (GLintptr)(int32_t)A(1), (GLsizeiptr)(int32_t)A(2), access);
	int keep = !(access & (GL_MAP_INVALIDATE_RANGE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT));
	RET(shadow_map(A(0), h, A(1), A(2), (access & GL_MAP_READ_BIT) || keep, (access & GL_MAP_WRITE_BIT) != 0,
		(access & GL_MAP_FLUSH_EXPLICIT_BIT) != 0));
}
// offset is from the start of the mapped range
static void t_glFlushMappedBufferRange(uint32_t *args, struct hres *r)
{
	(void)r;
	struct mapping *m = mapping_for(A(0), 0);
	if (!m || !m->host) return;
	if (A(1) <= m->size && A(2) <= m->size - A(1)) {
		memcpy((char *)m->host + A(1), (char *)G2H(m->shadow) + A(1), A(2));
		copy_mapped(A(0), m, A(1), A(2));
	}
	m->flushed = 1;
	glFlushMappedBufferRange(A(0), (GLintptr)(int32_t)A(1), (GLsizeiptr)(int32_t)A(2));
}
static void t_glUnmapBuffer(uint32_t *args, struct hres *r)
{
	struct mapping *m = mapping_for(A(0), 0);
	int whole = (m && m->write && !(m->explicit_flush && m->flushed));
	if (whole)
		memcpy(m->host, G2H(m->shadow), m->size);
	if (m && m->write && m32_telltale_mode) {
		if (whole) copy_mapped(A(0), m, 0, m->size);
		batch_invalidate_buf(m->buf);
	}
	if (m) m->host = NULL;
	RET(glUnmapBuffer(A(0)));
}
static void t_glGetBufferPointerv(uint32_t *args, struct hres *r)
{
	(void)r;
	struct mapping *m = mapping_for(A(0), 0);
	*(g32 *)G2H(A(2)) = m && m->host ? m->shadow : 0;
}

static struct hfn gls[] = {
	// GLU (still in OpenGL.framework): numbers and pointers to plain arrays
	G("_gluBuild1DMipmaps", gluBuild1DMipmaps, "i:uiiuup"),
	G("_gluBuild2DMipmaps", gluBuild2DMipmaps, "i:uiiiuup"),
	G("_gluScaleImage", gluScaleImage, "i:uiiupiiup"),
	G("_gluLookAt", gluLookAt, "v:ddddddddd"),
	G("_gluOrtho2D", gluOrtho2D, "v:dddd"), G("_gluPerspective", gluPerspective, "v:dddd"),
	G("_gluProject", gluProject, "i:dddpppppp"), G("_gluUnProject", gluUnProject, "i:dddpppppp"),
	G("_gluPickMatrix", gluPickMatrix, "v:ddddp"),
	G("_gluErrorString", gluErrorString, "S:u"), G("_gluGetString", gluGetString, "S:u"),
	R("_glShaderSource", t_glShaderSource), R("_glShaderSourceARB", t_glShaderSourceARB),
	R("_glMultiDrawElements", t_glMultiDrawElements), R("_glMultiDrawElementsEXT", t_glMultiDrawElements),
	R("_glTransformFeedbackVaryingsEXT", t_glTransformFeedbackVaryingsEXT),
	R("_glTransformFeedbackVaryings", t_glTransformFeedbackVaryings),
	R("_glGetAttachedObjectsARB", t_glGetAttachedObjectsARB),
	R("_glGetPointerv", t_glGetPointerv), R("_glGetPointervEXT", t_glGetPointerv),
	R("_glGetVertexAttribPointerv", t_glGetVertexAttribPointerv),
	R("_glGetVertexAttribPointervARB", t_glGetVertexAttribPointerv),
	R("_glGetString", t_glGetString), R("_glGetStringi", t_glGetStringi),
	R("_glMapBuffer", t_glMapBuffer), R("_glMapBufferARB", t_glMapBuffer),
	R("_glFlushMappedBufferRangeAPPLE", t_glFlushMappedBufferRangeAPPLE),
	R("_glMapBufferRange", t_glMapBufferRange), R("_glFlushMappedBufferRange", t_glFlushMappedBufferRange),
	R("_glUnmapBuffer", t_glUnmapBuffer), R("_glUnmapBufferARB", t_glUnmapBuffer),
	R("_glDeleteBuffers", t_glDeleteBuffers), R("_glDeleteBuffersARB", t_glDeleteBuffersARB),
	R("_glGetBufferPointerv", t_glGetBufferPointerv), R("_glGetBufferPointervARB", t_glGetBufferPointerv),
};

// During the separated UI pass on a transparent (0,0,0,0) canvas, preserve
// premultiplied alpha coverage so Metal can composite crisp UI (including fade-
// to-black curtains, subtitles, menus, dialogue choices, cursor) over the
// upscaled / frame-generated 3D world with mathematically identical blending.
static void apply_ui_blend_func(GLenum srgb, GLenum drgb, GLenum sa, GLenum da)
{
	if (srgb == GL_SRC_ALPHA && drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
		return;
	}
	if (srgb == GL_ZERO && drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_ZERO, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
		return;
	}
	if ((srgb == GL_SRC_ALPHA || srgb == GL_ONE) && drgb == GL_ONE) {
		glBlendFuncSeparate(srgb, GL_ONE, GL_ZERO, GL_ONE);
		return;
	}
	if (srgb == GL_ONE && drgb == GL_ONE_MINUS_SRC_ALPHA) {
		glBlendFuncSeparate(GL_ONE, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
		return;
	}
	if (srgb == GL_ONE && drgb == GL_ZERO) {
		glBlendFuncSeparate(GL_ONE, GL_ZERO, GL_ONE, GL_ZERO);
		return;
	}
	glBlendFuncSeparate(srgb, drgb, sa, da);
}
// Tracked GL state (avoids glGet* sync stalls under kCGLCEMPEngine)
GLuint    m32_gl_bound_fbo = 0;
GLenum    m32_gl_blend_srgb = GL_ONE;
GLenum    m32_gl_blend_drgb = GL_ZERO;
GLboolean m32_gl_cmask[4] = { GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE };

static void t_glBlendFunc_ui(uint32_t *args, struct hres *r)
{
	(void)r;
	GLenum sf = A(0), df = A(1);
	m32_gl_blend_srgb = sf; m32_gl_blend_drgb = df;
	if (m32_metal_in_ui_pass()) {
		apply_ui_blend_func(sf, df, sf, df);
		return;
	}
	glBlendFunc(sf, df);
}
static void t_glBlendFuncSeparate_ui(uint32_t *args, struct hres *r)
{
	(void)r;
	GLenum srgb = A(0), drgb = A(1), sa = A(2), da = A(3);
	m32_gl_blend_srgb = srgb; m32_gl_blend_drgb = drgb;
	if (m32_metal_in_ui_pass()) {
		apply_ui_blend_func(srgb, drgb, sa, da);
		return;
	}
	glBlendFuncSeparate(srgb, drgb, sa, da);
}
static void t_glColorMask_ui(uint32_t *args, struct hres *r)
{
	(void)r;
	GLboolean mr = (GLboolean)(A(0) != 0), mg = (GLboolean)(A(1) != 0);
	GLboolean mb = (GLboolean)(A(2) != 0), ma = (GLboolean)(A(3) != 0);
	m32_gl_cmask[0] = mr; m32_gl_cmask[1] = mg; m32_gl_cmask[2] = mb; m32_gl_cmask[3] = ma;
	if (m32_metal_in_ui_pass() && (mr || mg || mb)) ma = GL_TRUE;
	glColorMask(mr, mg, mb, ma);
}
static struct hfn h_glBlendFunc_ui = R("_glBlendFunc", t_glBlendFunc_ui);
static struct hfn h_glBlendFuncSeparate_ui = R("_glBlendFuncSeparate", t_glBlendFuncSeparate_ui);
static struct hfn h_glColorMask_ui = R("_glColorMask", t_glColorMask_ui);

// Safe GL state shadow cache (Telltale-only; disabled inside display lists and
// invalidated across glNewList/glEndList/glCallList/glCallLists/glPopAttrib)
static GLuint  s_cur_prog = 0xffffffffu;
static GLuint  s_cur_vao  = 0xffffffffu;
static GLenum  s_cur_active_tex = 0;
static GLuint  s_cur_tex2d[16];
static uint8_t s_cur_tex2d_valid[16];
static int     s_cur_dmask = -1;
static GLenum  s_cur_dfunc = 0;
static GLenum  s_cur_fface = 0;
static GLenum  s_cur_cface = 0;
static GLuint  s_cur_smask = 0;
static int     s_cur_smask_valid = 0;
static double  s_cur_dr_n = 0.0, s_cur_dr_f = 0.0;
static int     s_cur_dr_valid = 0;
static GLint   s_cur_vp[4];
static int     s_cur_vp_valid = 0;
static GLint   s_cur_sc[4];
static int     s_cur_sc_valid = 0;
static int8_t  s_cur_cap[7] = { -1, -1, -1, -1, -1, -1, -1 };
static int     s_cur_af_valid = 0;
static GLenum  s_cur_af_fn = 0;
static float   s_cur_af_ref = 0.0f;

static inline int cap_slot(GLenum cap)
{
	// Only truly global single-bit GL capabilities (NEVER per-texture-unit GL_TEXTURE_2D!)
	switch (cap) {
	case GL_BLEND:               return 0;
	case GL_DEPTH_TEST:          return 1;
	case GL_CULL_FACE:           return 2;
	case GL_SCISSOR_TEST:        return 3;
	case GL_STENCIL_TEST:        return 4;
	case GL_ALPHA_TEST:          return 5;
	case GL_POLYGON_OFFSET_FILL: return 6;
	default:                     return -1;
	}
}

void m32_gl_invalidate_state_cache(void)
{
	extern int m32_gl_batch_pending;
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	batch_reset_active();
	s_cur_prog = 0xffffffffu;
	s_cur_vao = 0xffffffffu;
	s_cur_active_tex = 0;
	memset(s_cur_tex2d_valid, 0, sizeof s_cur_tex2d_valid);
	memset(s_bound_buf_valid, 0, sizeof s_bound_buf_valid);
	s_cur_dmask = -1;
	s_cur_dfunc = 0;
	s_cur_fface = 0;
	s_cur_cface = 0;
	s_cur_smask_valid = 0;
	s_cur_dr_valid = 0;
	s_cur_vp_valid = 0;
	s_cur_sc_valid = 0;
	s_cur_af_valid = 0;
	memset(s_cur_cap, -1, sizeof s_cur_cap);
}

// ---- Automatic Micro-Draw Batcher for Telltale foliage/quad scenes ----------
// Collapses consecutive 6-index quad draws on the same (program, VAO) that only
// update V37 (WorldViewProj mat4) and optionally V52 (WorldView Z vec4) into a
// single batched glDrawRangeElements call of up to 128 quads (cuts ~2,126 draws
// down to ~20 draws with 100% pixel-identical output).
#define BATCH_MAX 64
#define BATCH_SH_MAX 8192
#define BATCH_VAO_MAX 4096
#define BATCH_ATTRIB_LOC 15
#define BATCH_MAX_CNT 360
#define BATCH_MAX_DRAWS_PER_VAO 1024

int m32_gl_batch_pending = 0;
static int s_batch_en = -1;
static uint8_t s_sh_batch[BATCH_SH_MAX];     // 1 = V37 only, 2 = V37 + V52
static uint8_t s_prog_bflag[BATCH_SH_MAX];

struct batch_prog {
	GLint loc_base, loc_V37, loc_mV37, loc_V52, loc_mV52;
	uint8_t has_V52, ready;
};
static struct batch_prog s_bprogs[BATCH_SH_MAX];
static struct batch_prog *s_bprog = NULL;

struct vao_draw_ent {
	uint32_t off;
	uint16_t cnt;
	uint8_t  ready;
	uint32_t vstart;
};
struct vao_qid {
	GLuint ibo;
	GLuint exp_vao;
	GLuint exp_vbo;
	GLuint src_vbos[8];
	uint8_t nsrc_vbos;
	uint8_t vbo_updates;
	uint32_t seen_cnt;
	uint32_t seen_cap;
	struct vao_draw_ent *ents;
	uint32_t dirty_frame;
	uint8_t inited, dirty, failed;
};
struct vao_attr_rec {
	uint8_t  enabled, size, norm, has_ptr;
	GLenum   type;
	GLsizei  stride;
	GLuint   buf;
	uint32_t ptr;
};
static uint32_t s_batch_frame = 1;
static GLuint s_vao_ibo[BATCH_VAO_MAX];
static struct vao_qid s_vq[BATCH_VAO_MAX];
static struct vao_attr_rec s_vao_attr[BATCH_VAO_MAX][16];
static uint8_t s_vao_attr_known[BATCH_VAO_MAX];

// Pending scalar uniforms + active batch accumulation buffer
static float     s_pV37[16];
static GLboolean s_pV37_tr = 0;
static int       s_pV37_valid = 0, s_pV37_dirty = 0;
static float     s_pV52[4];
static int       s_pV52_valid = 0, s_pV52_dirty = 0;

static int       s_b_cnt = 0;
static uint32_t  s_b_sl0 = 0;
static uint32_t  s_b_vstart = 0;
static uint32_t  s_b_vcount = 0;
static uintptr_t s_b_baseOff = 0;
static uint32_t  s_b_firstCnt = 0;
static GLuint    s_b_minV = 0, s_b_maxV = 0;
static GLuint    s_b_exp_vao = 0;
static GLboolean s_b_tr = 0;
static float     s_b_V37[BATCH_MAX * 16];
static float     s_b_V52[BATCH_MAX * 4];

static int batch_enabled(void)
{
	if (__builtin_expect(s_batch_en < 0, 0)) {
		const char *e = getenv("MAC32_BATCH");
		s_batch_en = (!e || atoi(e) != 0) ? 1 : 0;
	}
	return s_batch_en;
}

static int is_ident_ch(char c)
{
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

static char *patch_twd_batch_glsl(GLuint sh, const char *src)
{
	if (!m32_twd_shadow_fix || !batch_enabled() || sh >= BATCH_SH_MAX || !src) return NULL;
	// Only patch foliage/micro-mesh shaders (ScenePreZAlphaTest & NormalMap3Lights)
	// so heavy character/shadow shaders (SceneShadowBuffer/HQ/PreZ) compile fast with zero bloat!
	if (strncmp(src, "//ScenePreZAlphaTest", 20) != 0 && strncmp(src, "//NormalMap3Lights", 18) != 0) return NULL;
	if (!strstr(src, "gl_Position")) return NULL;
	if (!strstr(src, "uniform mat4 V37;")) return NULL;
	if (strstr(src, "m32_batchBase") || strstr(src, "A15")) return NULL;
	const char *mainp = strstr(src, "void main");
	if (!mainp) return NULL;
	// Skip shaders that already declare uniform arrays (e.g. bone skinning) so we never exceed 4096 floats
	for (const char *p = src; p < mainp; p++) {
		if (*p == '[') return NULL;
	}
	const char *brace = strchr(mainp, '{');
	if (!brace) return NULL;

	int has_V52 = (strstr(src, "uniform vec4 V52;") != NULL);
	size_t slen = strlen(src);
	size_t cap = slen * 2 + 1024;
	char *out = malloc(cap);
	if (!out) return NULL;
	size_t olen = 0;

	// 1. Copy everything before `void main`
	size_t pre = (size_t)(mainp - src);
	memcpy(out + olen, src, pre); olen += pre;

	// 2. Inject batch attribute & uniform arrays (pure GLSL 120)
	const char *decl = has_V52
		? "attribute float m32_qid;\nuniform float m32_batchBase;\nuniform mat4 m32_V37[64];\nuniform vec4 m32_V52[64];\n"
		: "attribute float m32_qid;\nuniform float m32_batchBase;\nuniform mat4 m32_V37[64];\n";
	size_t dlen = strlen(decl);
	memcpy(out + olen, decl, dlen); olen += dlen;

	// 3. Copy `void main (...) {`
	size_t mhdr = (size_t)((brace + 1) - mainp);
	memcpy(out + olen, mainp, mhdr); olen += mhdr;

	// 4. Inject per-quad selector at top of main() (pure GLSL 120: no int clamp, no mat4 ternary)
	const char *init = has_V52
		? "\n  mat4 m32_mV37 = V37;\n"
		  "  vec4 m32_vV52 = V52;\n"
		  "  if (m32_batchBase > 0.5) {\n"
		  "    int m32_qi = int(clamp(m32_qid - m32_batchBase + 1.5, 0.0, 63.0));\n"
		  "    m32_mV37 = m32_V37[m32_qi];\n"
		  "    m32_vV52 = m32_V52[m32_qi];\n"
		  "  }\n"
		: "\n  mat4 m32_mV37 = V37;\n"
		  "  if (m32_batchBase > 0.5) {\n"
		  "    int m32_qi = int(clamp(m32_qid - m32_batchBase + 1.5, 0.0, 63.0));\n"
		  "    m32_mV37 = m32_V37[m32_qi];\n"
		  "  }\n";
	size_t ilen = strlen(init);
	memcpy(out + olen, init, ilen); olen += ilen;

	// 5. Copy body, replacing whole-word V37 -> m32_mV37 and V52 -> m32_vV52
	const char *p = brace + 1;
	while (*p) {
		if (olen + 32 > cap) {
			cap *= 2;
			char *tmp = realloc(out, cap);
			if (!tmp) { free(out); return NULL; }
			out = tmp;
		}
		int prev_ok = (p == brace + 1) || !is_ident_ch(p[-1]);
		if (prev_ok && p[0] == 'V' && p[1] == '3' && p[2] == '7' && !is_ident_ch(p[3])) {
			memcpy(out + olen, "m32_mV37", 8); olen += 8; p += 3;
			continue;
		}
		if (has_V52 && prev_ok && p[0] == 'V' && p[1] == '5' && p[2] == '2' && !is_ident_ch(p[3])) {
			memcpy(out + olen, "m32_vV52", 8); olen += 8; p += 3;
			continue;
		}
		out[olen++] = *p++;
	}
	out[olen] = '\0';
	s_sh_batch[sh] = has_V52 ? 2 : 1;
	return out;
}

static void batch_clear_shader(GLuint sh)
{
	if (sh < BATCH_SH_MAX) s_sh_batch[sh] = 0;
}

static void batch_reset_active(void)
{
	s_bprog = NULL;
	s_pV37_valid = 0; s_pV37_dirty = 0;
	s_pV52_valid = 0; s_pV52_dirty = 0;
}

static void batch_free_vao(GLuint vao)
{
	if (vao >= BATCH_VAO_MAX) return;
	struct vao_qid *v = &s_vq[vao];
	if (v->exp_vao) { glDeleteVertexArraysAPPLE(1, &v->exp_vao); v->exp_vao = 0; }
	if (v->exp_vbo) { glDeleteBuffers(1, &v->exp_vbo); v->exp_vbo = 0; }
	free(v->ents);
	memset(v, 0, sizeof *v);
	s_vao_ibo[vao] = 0;
	memset(s_vao_attr[vao], 0, sizeof s_vao_attr[vao]);
	s_vao_attr_known[vao] = 0;
}

static void batch_invalidate_buf(GLuint buf)
{
	if (!buf || !m32_telltale_mode) return;
	for (uint32_t i = 0; i < BATCH_VAO_MAX; i++) {
		struct vao_qid *v = &s_vq[i];
		if (!v->inited) continue;
		int hit = (v->ibo == buf);
		int vbo_hit = 0;
		for (uint8_t k = 0; k < v->nsrc_vbos && !hit; k++) {
			if (v->src_vbos[k] == buf) { hit = 1; vbo_hit = 1; }
		}
		if (!hit) continue;
		if (v->exp_vao) { glDeleteVertexArraysAPPLE(1, &v->exp_vao); v->exp_vao = 0; }
		if (v->exp_vbo) { glDeleteBuffers(1, &v->exp_vbo); v->exp_vbo = 0; }
		uint8_t prev_up = v->vbo_updates;
		if (vbo_hit) prev_up++;
		if (vbo_hit && prev_up > 2) {
			free(v->ents); v->ents = NULL;
			v->vbo_updates = prev_up;
			v->failed = 1;
			continue;
		}
		free(v->ents);
		memset(v, 0, sizeof *v);
		v->vbo_updates = prev_up;
	}
}

static uint32_t gl_type_bytes(GLenum t)
{
	switch (t) {
	case GL_BYTE: case GL_UNSIGNED_BYTE: return 1;
	case GL_SHORT: case GL_UNSIGNED_SHORT: case GL_HALF_FLOAT_ARB: return 2;
	case GL_INT: case GL_UNSIGNED_INT: case GL_FLOAT: return 4;
	default: return 0;
	}
}

static void batch_rebuild_vao(GLuint orig_vao, struct vao_qid *v)
{
	v->dirty = 0;
	if (v->seen_cnt < 4) return; // only expand VAOs with >= 4 micro-draws
	struct mapping *m = v->ibo ? find_buf(v->ibo) : NULL;
	if (!m || !m->ibo_copy) { v->failed = 1; return; }

	struct attr_info {
		GLuint idx;
		GLint size, type, norm, stride;
		GLuint buf;
		uintptr_t ptr;
		uint32_t bytes, eff_stride, dst_off;
		uint8_t *src_data;
		uint32_t src_len;
		int src_owned;
	} attrs[15];
	int nattr = 0;
	uint32_t exp_stride = 0;

	int use_cached = (orig_vao > 0 && orig_vao < BATCH_VAO_MAX && s_vao_attr_known[orig_vao]);
	for (GLuint a = 0; a < 15; a++) {
		GLint en = 0, sz = 0, ty = 0, nm = 0, st = 0, vb = 0;
		void *pt = NULL;
		if (use_cached) {
			const struct vao_attr_rec *ar = &s_vao_attr[orig_vao][a];
			if (!ar->enabled) continue;
			if (ar->has_ptr && ar->buf) {
				en = 1; sz = ar->size; ty = (GLint)ar->type; nm = ar->norm;
				st = ar->stride; vb = (GLint)ar->buf; pt = (void *)(uintptr_t)ar->ptr;
			} else {
				use_cached = 0; // fall back to GL query for incomplete cached state
			}
		}
		if (!use_cached) {
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &en);
			if (!en) continue;
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_SIZE, &sz);
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_TYPE, &ty);
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &nm);
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &st);
			glGetVertexAttribiv(a, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &vb);
			glGetVertexAttribPointerv(a, GL_VERTEX_ATTRIB_ARRAY_POINTER, &pt);
		}
		uint32_t eb = gl_type_bytes((GLenum)ty);
		if (!vb || !eb || sz < 1 || sz > 4) { v->failed = 1; return; }
		uint32_t ab = (uint32_t)sz * eb;
		attrs[nattr].idx = a;
		attrs[nattr].size = sz;
		attrs[nattr].type = ty;
		attrs[nattr].norm = nm;
		attrs[nattr].stride = st;
		attrs[nattr].buf = (GLuint)vb;
		attrs[nattr].ptr = (uintptr_t)pt;
		attrs[nattr].bytes = ab;
		attrs[nattr].eff_stride = st ? (uint32_t)st : ab;
		attrs[nattr].dst_off = exp_stride;
		attrs[nattr].src_data = NULL;
		attrs[nattr].src_len = 0;
		attrs[nattr].src_owned = 0;
		exp_stride = (exp_stride + ab + 3u) & ~3u;
		nattr++;
	}
	if (nattr == 0) { v->failed = 1; return; }
	uint32_t qid_off = exp_stride;
	exp_stride += 4u; // trailing float m32_qid

	GLuint prev_ab = s_bound_buf_valid[0] ? s_bound_buf[0] : 0;
	if (!s_bound_buf_valid[0]) {
		GLint ab = 0;
		glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &ab);
		prev_ab = (GLuint)ab;
	}

	// Read each unique source VBO once (prefer CPU shadow copy to avoid synchronous
	// glGetBufferSubData MT-GL queue drains during camera rotation!)
	int ok = 1;
	v->nsrc_vbos = 0;
	for (int i = 0; i < nattr && ok; i++) {
		int dup = -1;
		for (int j = 0; j < i; j++) if (attrs[j].buf == attrs[i].buf) { dup = j; break; }
		if (dup >= 0) {
			attrs[i].src_data = attrs[dup].src_data;
			attrs[i].src_len = attrs[dup].src_len;
			attrs[i].src_owned = 0;
		} else {
			if (v->nsrc_vbos < 8) v->src_vbos[v->nsrc_vbos++] = attrs[i].buf;
			struct mapping *vm = find_buf(attrs[i].buf);
			if (vm && vm->vbo_copy && vm->vbo_bytes > 0) {
				attrs[i].src_data = vm->vbo_copy;
				attrs[i].src_len = vm->vbo_bytes;
				attrs[i].src_owned = 0;
			} else {
				glBindBuffer(GL_ARRAY_BUFFER, attrs[i].buf);
				GLint bsz = 0;
				glGetBufferParameteriv(GL_ARRAY_BUFFER, GL_BUFFER_SIZE, &bsz);
				if (bsz <= 0 || bsz > 16 * 1024 * 1024) { ok = 0; break; }
				attrs[i].src_data = malloc((size_t)bsz);
				if (!attrs[i].src_data) { ok = 0; break; }
				attrs[i].src_len = (uint32_t)bsz;
				attrs[i].src_owned = 1;
				glGetBufferSubData(GL_ARRAY_BUFFER, 0, (GLsizeiptr)bsz, attrs[i].src_data);
			}
		}
	}

	size_t total_verts = 0;
	for (uint32_t sl = 0; sl < v->seen_cnt; sl++) {
		v->ents[sl].vstart = (uint32_t)total_verts;
		v->ents[sl].ready = 0;
		total_verts += v->ents[sl].cnt;
	}
	if (total_verts == 0 || total_verts > 65536) ok = 0;
	uint8_t *exp_buf = ok ? calloc(total_verts, exp_stride) : NULL;
	if (!exp_buf) ok = 0;

	if (ok) {
		for (uint32_t sl = 0; sl < v->seen_cnt; sl++) {
			struct vao_draw_ent *e = &v->ents[sl];
			if (e->off + (uint32_t)e->cnt * 2u > m->ibo_bytes) continue;
			const uint16_t *qi = (const uint16_t *)(m->ibo_copy + e->off);
			int qok = 1;
			for (uint32_t k = 0; k < e->cnt && qok; k++) {
				uint32_t vi = qi[k];
				uint8_t *dv = exp_buf + ((size_t)e->vstart + (size_t)k) * exp_stride;
				for (int ai = 0; ai < nattr; ai++) {
					size_t so = attrs[ai].ptr + (size_t)vi * attrs[ai].eff_stride;
					if (so + attrs[ai].bytes > attrs[ai].src_len) { qok = 0; break; }
					memcpy(dv + attrs[ai].dst_off, attrs[ai].src_data + so, attrs[ai].bytes);
				}
				float fq = (float)sl;
				memcpy(dv + qid_off, &fq, 4);
			}
			if (qok) e->ready = 1;
		}
		if (!v->exp_vao) glGenVertexArraysAPPLE(1, &v->exp_vao);
		if (!v->exp_vbo) glGenBuffers(1, &v->exp_vbo);
		glBindVertexArrayAPPLE(v->exp_vao);
		glBindBuffer(GL_ARRAY_BUFFER, v->exp_vbo);
		glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(total_verts * exp_stride), exp_buf, GL_STATIC_DRAW);
		for (int ai = 0; ai < nattr; ai++) {
			glVertexAttribPointer(attrs[ai].idx, attrs[ai].size, (GLenum)attrs[ai].type,
					      (GLboolean)attrs[ai].norm, (GLsizei)exp_stride,
					      (const GLvoid *)(uintptr_t)attrs[ai].dst_off);
			glEnableVertexAttribArray(attrs[ai].idx);
		}
		glVertexAttribPointer(BATCH_ATTRIB_LOC, 1, GL_FLOAT, GL_FALSE, (GLsizei)exp_stride,
				      (const GLvoid *)(uintptr_t)qid_off);
		glEnableVertexAttribArray(BATCH_ATTRIB_LOC);
		glBindVertexArrayAPPLE(orig_vao);
	}

	glBindBuffer(GL_ARRAY_BUFFER, prev_ab);
	free(exp_buf);
	for (int i = 0; i < nattr; i++) {
		if (attrs[i].src_owned) free(attrs[i].src_data);
	}
	if (!ok) v->failed = 1;
}

static uint32_t s_last_vao_rebuild_frame = 0;

static struct vao_qid *batch_ensure_vao(GLuint vao)
{
	if (vao == 0 || vao >= BATCH_VAO_MAX) return NULL;
	struct vao_qid *v = &s_vq[vao];
	if (v->failed) return NULL;
	if (!v->inited) {
		GLuint ibo = s_vao_ibo[vao];
		if (!ibo) {
			GLint bi = 0;
			glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &bi);
			ibo = (GLuint)bi;
			s_vao_ibo[vao] = ibo;
		}
		struct mapping *m = ibo ? find_buf(ibo) : NULL;
		if (!m || !m->ibo_copy || m->ibo_bytes < 24) { v->failed = 1; return NULL; }
		GLint en15 = 0;
		if (s_vao_attr_known[vao]) en15 = s_vao_attr[vao][BATCH_ATTRIB_LOC].enabled;
		else glGetVertexAttribiv(BATCH_ATTRIB_LOC, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &en15);
		if (en15 != 0) { v->failed = 1; return NULL; }
		v->ibo = ibo;
		v->inited = 1;
	}
	// Debounce rebuilds (wait 2 quiet frames + max 1 VAO rebuild per frame) so camera
	// pans revealing new frustum draws never bunch rebuild work into one frame.
	if (v->dirty && s_batch_frame >= v->dirty_frame + 2u && s_last_vao_rebuild_frame != s_batch_frame) {
		if (m32_gl_batch_pending) m32_gl_flush_batch();
		s_last_vao_rebuild_frame = s_batch_frame;
		batch_rebuild_vao(vao, v);
	}
	return v->failed ? NULL : v;
}

static int32_t batch_find_or_add(struct vao_qid *v, uint32_t off, uint16_t cnt)
{
	for (uint32_t i = 0; i < v->seen_cnt; i++) {
		if (v->ents[i].off == off && v->ents[i].cnt == cnt) return (int32_t)i;
	}
	if (v->seen_cnt >= BATCH_MAX_DRAWS_PER_VAO) return -1;
	if (v->seen_cnt == v->seen_cap) {
		uint32_t nc = v->seen_cap ? v->seen_cap * 2 : 64;
		if (nc > BATCH_MAX_DRAWS_PER_VAO) nc = BATCH_MAX_DRAWS_PER_VAO;
		struct vao_draw_ent *ne = realloc(v->ents, nc * sizeof *ne);
		if (!ne) return -1;
		v->ents = ne;
		v->seen_cap = nc;
	}
	uint32_t sl = v->seen_cnt++;
	v->ents[sl] = (struct vao_draw_ent){ off, cnt, 0, 0 };
	v->dirty = 1;
	v->dirty_frame = s_batch_frame;
	return -1; // draw normally on learning frame
}

void m32_gl_flush_batch(void)
{
	m32_gl_batch_pending = 0;
	struct batch_prog *p = s_bprog;
	if (!p || !p->ready) {
		s_b_cnt = 0; s_pV37_dirty = 0; s_pV52_dirty = 0;
		return;
	}
	if (s_b_cnt > 0) {
		int cnt = s_b_cnt;
		s_b_cnt = 0;
		if (cnt == 1) {
			glUniformMatrix4fv(p->loc_V37, 1, s_b_tr, s_b_V37);
			if (p->has_V52) glUniform4fv(p->loc_V52, 1, s_b_V52);
			glDrawRangeElements(GL_TRIANGLES, s_b_minV, s_b_maxV, (GLsizei)s_b_firstCnt, GL_UNSIGNED_SHORT, (const GLvoid *)s_b_baseOff);
		} else {
			glBindVertexArrayAPPLE(s_b_exp_vao);
			glUniform1f(p->loc_base, (GLfloat)(s_b_sl0 + 1u));
			glUniformMatrix4fv(p->loc_mV37, cnt, s_b_tr, s_b_V37);
			if (p->has_V52) glUniform4fv(p->loc_mV52, cnt, s_b_V52);
			glDrawArrays(GL_TRIANGLES, (GLint)s_b_vstart, (GLsizei)s_b_vcount);
			glUniform1f(p->loc_base, 0.0f);
			glBindVertexArrayAPPLE(s_cur_vao);
			if (!s_pV37_dirty) glUniformMatrix4fv(p->loc_V37, 1, s_b_tr, &s_b_V37[(cnt - 1) * 16]);
			if (p->has_V52 && !s_pV52_dirty) glUniform4fv(p->loc_V52, 1, &s_b_V52[(cnt - 1) * 4]);
		}
	}
	if (s_pV37_dirty) {
		glUniformMatrix4fv(p->loc_V37, 1, s_pV37_tr, s_pV37);
		s_pV37_dirty = 0;
	}
	if (s_pV52_dirty) {
		glUniform4fv(p->loc_V52, 1, s_pV52);
		s_pV52_dirty = 0;
	}
}

static int s_def_vp_w = 0, s_def_vp_h = 0;
static int s_last_def_vp_w = 0, s_last_def_vp_h = 0;
int m32_gl_ui_draws = 0;

void m32_gl_default_fb_vp(int *w, int *h)
{
	if (s_def_vp_w > 0 && s_def_vp_h > 0) {
		*w = s_def_vp_w; *h = s_def_vp_h;
	} else {
		*w = s_last_def_vp_w; *h = s_last_def_vp_h;
	}
}

void m32_gl_end_frame(void)
{
	s_batch_frame++;
	if (s_def_vp_w > 0 && s_def_vp_h > 0) {
		s_last_def_vp_w = s_def_vp_w;
		s_last_def_vp_h = s_def_vp_h;
	}
	s_def_vp_w = 0;
	s_def_vp_h = 0;
}

static void f_glAttachShader(uint32_t *a, struct hres *r)
{
	(void)r;
	if (a[0] < BATCH_SH_MAX && a[1] < BATCH_SH_MAX && s_sh_batch[a[1]])
		s_prog_bflag[a[0]] = s_sh_batch[a[1]];
	glAttachShader(a[0], a[1]);
}
static void f_glLinkProgram(uint32_t *a, struct hres *r)
{
	(void)r;
	GLuint prog = a[0];
	if (prog < BATCH_SH_MAX && s_prog_bflag[prog]) {
		glBindAttribLocation(prog, BATCH_ATTRIB_LOC, "m32_qid");
		glLinkProgram(prog);
		GLint ok = 0;
		glGetProgramiv(prog, GL_LINK_STATUS, &ok);
		if (ok) {
			struct batch_prog *bp = &s_bprogs[prog];
			bp->has_V52  = (s_prog_bflag[prog] == 2);
			bp->loc_base = glGetUniformLocation(prog, "m32_batchBase");
			bp->loc_V37  = glGetUniformLocation(prog, "V37");
			bp->loc_mV37 = glGetUniformLocation(prog, "m32_V37");
			bp->loc_V52  = bp->has_V52 ? glGetUniformLocation(prog, "V52") : -1;
			bp->loc_mV52 = bp->has_V52 ? glGetUniformLocation(prog, "m32_V52") : -1;
			bp->ready    = (bp->loc_base >= 0 && bp->loc_V37 >= 0 && bp->loc_mV37 >= 0 &&
					(!bp->has_V52 || (bp->loc_V52 >= 0 && bp->loc_mV52 >= 0)));
		} else {
			char ilog[512]; GLsizei ilen = 0;
			glGetProgramInfoLog(prog, sizeof ilog, &ilen, ilog);
			fprintf(stderr, "[batch] prog %u link failed: %s\n", prog, ilog);
		}
		return;
	}
	glLinkProgram(prog);
}

// Direct raw fast-paths for the hottest per-frame OpenGL calls (bypasses generic
// call_sig string parsing, stack zeroing, and host_invoke trampoline).
static void f_glDrawRangeElements(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_metal_in_ui_pass()) m32_gl_ui_draws++;
	struct batch_prog *p = s_bprog;
	if (!s_in_dlist && p && p->ready && a[0] == GL_TRIANGLES && a[3] >= 6 && a[3] <= BATCH_MAX_CNT && (a[3] % 3u) == 0 &&
	    a[4] == GL_UNSIGNED_SHORT && s_pV37_valid && (!p->has_V52 || s_pV52_valid) &&
	    s_cur_vao > 0 && s_cur_vao < BATCH_VAO_MAX) {
		uintptr_t off = (uintptr_t)a[5];
		struct vao_qid *vq = batch_ensure_vao(s_cur_vao);
		if (vq) {
			int32_t sl = batch_find_or_add(vq, (uint32_t)off, (uint16_t)a[3]);
			if (sl >= 0 && vq->ents[sl].ready && vq->exp_vao) {
				struct vao_draw_ent *e = &vq->ents[sl];
				if (s_b_cnt > 0 && (s_b_cnt >= BATCH_MAX || (uint32_t)sl != s_b_sl0 + (uint32_t)s_b_cnt ||
						    s_b_tr != s_pV37_tr || s_b_exp_vao != vq->exp_vao)) {
					int save37 = s_pV37_dirty, save52 = s_pV52_dirty;
					s_pV37_dirty = 0; s_pV52_dirty = 0;
					m32_gl_flush_batch();
					s_pV37_dirty = save37; s_pV52_dirty = save52;
				}
				if (s_b_cnt == 0) {
					s_b_sl0 = (uint32_t)sl;
					s_b_vstart = e->vstart;
					s_b_vcount = e->cnt;
					s_b_baseOff = off;
					s_b_firstCnt = e->cnt;
					s_b_minV = a[1];
					s_b_maxV = a[2];
					s_b_tr = s_pV37_tr;
					s_b_exp_vao = vq->exp_vao;
				} else {
					s_b_vcount += e->cnt;
					if (a[1] < s_b_minV) s_b_minV = a[1];
					if (a[2] > s_b_maxV) s_b_maxV = a[2];
				}
				memcpy(&s_b_V37[s_b_cnt * 16], s_pV37, 64);
				if (p->has_V52) memcpy(&s_b_V52[s_b_cnt * 4], s_pV52, 16);
				s_b_cnt++;
				s_pV37_dirty = 0;
				s_pV52_dirty = 0;
				m32_gl_batch_pending = 1;
				return;
			}
		}
	}
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	glDrawRangeElements(a[0], a[1], a[2], (GLsizei)a[3], a[4], (const GLvoid *)(uintptr_t)a[5]);
}
static void f_glDrawElements(uint32_t *a, struct hres *r) { (void)r; if (m32_metal_in_ui_pass()) m32_gl_ui_draws++; glDrawElements(a[0], (GLsizei)a[1], a[2], (const GLvoid *)(uintptr_t)a[3]); }
static void f_glDrawArrays(uint32_t *a, struct hres *r) { (void)r; if (m32_metal_in_ui_pass()) m32_gl_ui_draws++; glDrawArrays(a[0], (GLint)a[1], (GLsizei)a[2]); }
static void f_glBindTexture(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on() && a[0] == GL_TEXTURE_2D && s_cur_active_tex >= GL_TEXTURE0) {
		unsigned u = s_cur_active_tex - GL_TEXTURE0;
		if (u < 16) {
			if (s_cur_tex2d_valid[u] && s_cur_tex2d[u] == a[1]) return;
			s_cur_tex2d[u] = a[1];
			s_cur_tex2d_valid[u] = 1;
		}
	}
	glBindTexture(a[0], a[1]);
}
static void f_glDeleteTextures(uint32_t *a, struct hres *r)
{
	(void)r;
	memset(s_cur_tex2d_valid, 0, sizeof s_cur_tex2d_valid);
	glDeleteTextures((GLsizei)a[0], (const GLuint *)G2H(a[1]));
}
static void f_glActiveTexture(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		if (s_cur_active_tex == a[0]) return;
		s_cur_active_tex = a[0];
	}
	glActiveTexture(a[0]);
}
static void f_glBindBuffer(uint32_t *a, struct hres *r)
{
	(void)r;
	int ti = buf_target_idx(a[0]);
	if (m32_telltale_mode && ti == 1 && s_cur_vao > 0 && s_cur_vao < BATCH_VAO_MAX) {
		if (s_vq[s_cur_vao].inited && s_vq[s_cur_vao].ibo != a[1]) batch_free_vao(s_cur_vao);
		s_vao_ibo[s_cur_vao] = a[1];
	}
	if (gl_cache_on() && ti >= 0) {
		if (s_bound_buf_valid[ti] && s_bound_buf[ti] == a[1]) return;
		s_bound_buf[ti] = a[1];
		s_bound_buf_valid[ti] = 1;
	}
	glBindBuffer(a[0], a[1]);
}
static void f_glBufferData(uint32_t *a, struct hres *r)
{
	(void)r;
	struct mapping *m = m32_telltale_mode ? mapping_for(a[0], 1) : NULL;	// (names are per context: other programs may have several)
	if (m) {
		m->buf_size = a[1];
		m->has_buf_size = 1;
		if (m32_telltale_mode) {
			batch_invalidate_buf(m->buf);
			if (a[0] == GL_ELEMENT_ARRAY_BUFFER) {
				free(m->ibo_copy); m->ibo_copy = NULL; m->ibo_bytes = 0;
				if (a[1] > 0 && a[1] <= 524288) {
					m->ibo_copy = malloc(a[1]);
					if (m->ibo_copy) {
						m->ibo_bytes = a[1];
						if (a[2]) memcpy(m->ibo_copy, G2H(a[2]), a[1]);
						else memset(m->ibo_copy, 0, a[1]);
					}
				}
			} else if (a[0] == GL_ARRAY_BUFFER) {
				free(m->vbo_copy); m->vbo_copy = NULL; m->vbo_bytes = 0;
				if (a[1] > 0 && a[1] <= 2 * 1024 * 1024) {
					m->vbo_copy = malloc(a[1]);
					if (m->vbo_copy) {
						m->vbo_bytes = a[1];
						if (a[2]) memcpy(m->vbo_copy, G2H(a[2]), a[1]);
						else memset(m->vbo_copy, 0, a[1]);
					}
				}
			}
		}
	}
	glBufferData(a[0], (GLsizeiptr)a[1], a[2] ? G2H(a[2]) : NULL, a[3]);
}
static void f_glBufferSubData(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_telltale_mode && a[3]) {
		struct mapping *m = mapping_for(a[0], 0);
		if (m) {
			if (a[0] == GL_ELEMENT_ARRAY_BUFFER && m->ibo_copy && (uint64_t)a[1] + (uint64_t)a[2] <= m->ibo_bytes)
				memcpy(m->ibo_copy + a[1], G2H(a[3]), a[2]);
			if (a[0] == GL_ARRAY_BUFFER && m->vbo_copy && (uint64_t)a[1] + (uint64_t)a[2] <= m->vbo_bytes)
				memcpy(m->vbo_copy + a[1], G2H(a[3]), a[2]);
			batch_invalidate_buf(m->buf);
		}
	}
	glBufferSubData(a[0], (GLintptr)a[1], (GLsizeiptr)a[2], a[3] ? G2H(a[3]) : NULL);
}
static void f_glBufferParameteriAPPLE(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_telltale_mode && a[1] == GL_BUFFER_FLUSHING_UNMAP_APPLE) {
		struct mapping *m = mapping_for(a[0], 1);
		if (m) m->flushable = ((GLint)a[2] != GL_FALSE);
	}
	glBufferParameteriAPPLE(a[0], a[1], (GLint)a[2]);
}
static void f_glBindVertexArrayAPPLE(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on() && s_cur_vao == a[0]) return;
	if (m32_telltale_mode) {
		s_cur_vao = a[0];
		// VAO changes ELEMENT_ARRAY_BUFFER binding
		s_bound_buf_valid[1] = 0;
	}
	glBindVertexArrayAPPLE(a[0]);
}
static void f_glDeleteVertexArraysAPPLE(uint32_t *a, struct hres *r)
{
	(void)r;
	GLsizei n = (GLsizei)a[0];
	const GLuint *ids = (const GLuint *)G2H(a[1]);
	if (m32_telltale_mode) {
		for (GLsizei i = 0; i < n; i++) batch_free_vao(ids[i]);
		s_cur_vao = 0xffffffffu;
	}
	glDeleteVertexArraysAPPLE(n, ids);
}
static void f_glEnable(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		int sl = cap_slot(a[0]);
		if (sl >= 0) {
			if (s_cur_cap[sl] == 1) return;
			s_cur_cap[sl] = 1;
		}
	}
	glEnable(a[0]);
}
static void f_glDisable(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		int sl = cap_slot(a[0]);
		if (sl >= 0) {
			if (s_cur_cap[sl] == 0) return;
			s_cur_cap[sl] = 0;
		}
	}
	glDisable(a[0]);
}
static void f_glUseProgram(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on() && s_cur_prog == a[0]) return;
	if (m32_telltale_mode) {
		s_cur_prog = a[0];
		s_bprog = (a[0] < BATCH_SH_MAX && s_bprogs[a[0]].ready) ? &s_bprogs[a[0]] : NULL;
		s_pV37_valid = 0; s_pV37_dirty = 0;
		s_pV52_valid = 0; s_pV52_dirty = 0;
	}
	glUseProgram(a[0]);
}
static void f_glUniform4fv(uint32_t *a, struct hres *r)
{
	(void)r;
	struct batch_prog *p = s_bprog;
	if (!s_in_dlist && p && p->ready && p->has_V52 && (GLint)a[0] == p->loc_V52 && (GLsizei)a[1] == 1) {
		memcpy(s_pV52, (const void *)(uintptr_t)a[2], 16);
		s_pV52_valid = 1;
		s_pV52_dirty = 1;
		m32_gl_batch_pending = 1;
		return;
	}
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	glUniform4fv((GLint)a[0], (GLsizei)a[1], (const GLfloat *)(uintptr_t)a[2]);
}
static void f_glUniform3fv(uint32_t *a, struct hres *r) { (void)r; glUniform3fv((GLint)a[0], (GLsizei)a[1], (const GLfloat *)(uintptr_t)a[2]); }
static void f_glUniform2fv(uint32_t *a, struct hres *r) { (void)r; glUniform2fv((GLint)a[0], (GLsizei)a[1], (const GLfloat *)(uintptr_t)a[2]); }
static void f_glUniform1fv(uint32_t *a, struct hres *r) { (void)r; glUniform1fv((GLint)a[0], (GLsizei)a[1], (const GLfloat *)(uintptr_t)a[2]); }
static void f_glUniform1f(uint32_t *a, struct hres *r) { (void)r; float v; memcpy(&v, &a[1], 4); glUniform1f((GLint)a[0], v); }
static void f_glUniform1i(uint32_t *a, struct hres *r) { (void)r; glUniform1i((GLint)a[0], (GLint)a[1]); }
static void f_glUniformMatrix4fv(uint32_t *a, struct hres *r)
{
	(void)r;
	struct batch_prog *p = s_bprog;
	if (!s_in_dlist && p && p->ready && (GLint)a[0] == p->loc_V37 && (GLsizei)a[1] == 1) {
		memcpy(s_pV37, (const void *)(uintptr_t)a[3], 64);
		s_pV37_tr = (GLboolean)a[2];
		s_pV37_valid = 1;
		s_pV37_dirty = 1;
		m32_gl_batch_pending = 1;
		return;
	}
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	glUniformMatrix4fv((GLint)a[0], (GLsizei)a[1], (GLboolean)a[2], (const GLfloat *)(uintptr_t)a[3]);
}
static void f_glVertexAttribPointer(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_telltale_mode && s_cur_vao > 0 && s_cur_vao < BATCH_VAO_MAX && a[0] < 16) {
		struct vao_attr_rec *ar = &s_vao_attr[s_cur_vao][a[0]];
		ar->size    = (uint8_t)a[1];
		ar->type    = a[2];
		ar->norm    = (uint8_t)(a[3] != 0);
		ar->stride  = (GLsizei)a[4];
		ar->ptr     = a[5];
		ar->buf     = s_bound_buf_valid[0] ? s_bound_buf[0] : 0;
		ar->has_ptr = s_bound_buf_valid[0] ? 1 : 0;
		s_vao_attr_known[s_cur_vao] = 1;
	}
	glVertexAttribPointer(a[0], (GLint)a[1], a[2], (GLboolean)a[3], (GLsizei)a[4], (const GLvoid *)(uintptr_t)a[5]);
}
static void f_glEnableVertexAttribArray(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_telltale_mode && s_cur_vao > 0 && s_cur_vao < BATCH_VAO_MAX && a[0] < 16) {
		s_vao_attr[s_cur_vao][a[0]].enabled = 1;
		s_vao_attr_known[s_cur_vao] = 1;
	}
	glEnableVertexAttribArray(a[0]);
}
static void f_glDisableVertexAttribArray(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_telltale_mode && s_cur_vao > 0 && s_cur_vao < BATCH_VAO_MAX && a[0] < 16) {
		s_vao_attr[s_cur_vao][a[0]].enabled = 0;
		s_vao_attr_known[s_cur_vao] = 1;
	}
	glDisableVertexAttribArray(a[0]);
}
static void f_glViewport(uint32_t *a, struct hres *r)
{
	(void)r;
	GLint x = (GLint)a[0], y = (GLint)a[1], w = (GLint)a[2], h = (GLint)a[3];
	if (m32_telltale_mode && m32_gl_bound_fbo == 0 && w >= 320 && h >= 200) {
		int rx = (x > 0 ? (int)x : 0) + (int)w;
		int ry = (y > 0 ? (int)y : 0) + (int)h;
		if (rx > s_def_vp_w) s_def_vp_w = rx;
		if (ry > s_def_vp_h) s_def_vp_h = ry;
	}
	if (gl_cache_on()) {
		if (s_cur_vp_valid && s_cur_vp[0] == x && s_cur_vp[1] == y && s_cur_vp[2] == w && s_cur_vp[3] == h) return;
		s_cur_vp[0] = x; s_cur_vp[1] = y; s_cur_vp[2] = w; s_cur_vp[3] = h; s_cur_vp_valid = 1;
	}
	glViewport(x, y, (GLsizei)w, (GLsizei)h);
}
static void f_glScissor(uint32_t *a, struct hres *r)
{
	(void)r;
	GLint x = (GLint)a[0], y = (GLint)a[1], w = (GLint)a[2], h = (GLint)a[3];
	if (gl_cache_on()) {
		if (s_cur_sc_valid && s_cur_sc[0] == x && s_cur_sc[1] == y && s_cur_sc[2] == w && s_cur_sc[3] == h) return;
		s_cur_sc[0] = x; s_cur_sc[1] = y; s_cur_sc[2] = w; s_cur_sc[3] = h; s_cur_sc_valid = 1;
	}
	glScissor(x, y, (GLsizei)w, (GLsizei)h);
}
static void f_glDepthRange(uint32_t *a, struct hres *r)
{
	(void)r;
	double n, f;
	memcpy(&n, &a[0], 8);
	memcpy(&f, &a[2], 8);
	if (gl_cache_on()) {
		if (s_cur_dr_valid && s_cur_dr_n == n && s_cur_dr_f == f) return;
		s_cur_dr_n = n; s_cur_dr_f = f; s_cur_dr_valid = 1;
	}
	glDepthRange(n, f);
}
static void f_glDepthMask(uint32_t *a, struct hres *r)
{
	(void)r;
	int m = (a[0] != 0);
	if (gl_cache_on()) {
		if (s_cur_dmask == m) return;
		s_cur_dmask = m;
	}
	glDepthMask((GLboolean)m);
}
static void f_glDepthFunc(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		if (s_cur_dfunc == a[0]) return;
		s_cur_dfunc = a[0];
	}
	glDepthFunc(a[0]);
}
static void f_glCullFace(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		if (s_cur_cface == a[0]) return;
		s_cur_cface = a[0];
	}
	glCullFace(a[0]);
}
static void f_glFrontFace(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		if (s_cur_fface == a[0]) return;
		s_cur_fface = a[0];
	}
	glFrontFace(a[0]);
}
static void f_glStencilMask(uint32_t *a, struct hres *r)
{
	(void)r;
	if (gl_cache_on()) {
		if (s_cur_smask_valid && s_cur_smask == a[0]) return;
		s_cur_smask = a[0]; s_cur_smask_valid = 1;
	}
	glStencilMask(a[0]);
}
static void f_glStencilMaskSeparate(uint32_t *a, struct hres *r)
{
	(void)r;
	s_cur_smask_valid = 0;
	glStencilMaskSeparate(a[0], a[1]);
}
static void f_glClear(uint32_t *a, struct hres *r) { (void)r; glClear(a[0]); }
static void f_glClearColor(uint32_t *a, struct hres *r)
{
	(void)r;
	float c[4];
	memcpy(c, a, 16);
	glClearColor(c[0], c[1], c[2], c[3]);
}
static void f_glClearDepth(uint32_t *a, struct hres *r)
{
	(void)r;
	double d;
	memcpy(&d, a, 8);
	glClearDepth(d);
}
static void f_glPopAttrib(uint32_t *a, struct hres *r)
{
	(void)a; (void)r;
	m32_gl_invalidate_state_cache();
	glPopAttrib();
}
static void f_glPopClientAttrib(uint32_t *a, struct hres *r)
{
	(void)a; (void)r;
	m32_gl_invalidate_state_cache();
	glPopClientAttrib();
}
static void f_glNewList(uint32_t *a, struct hres *r)
{
	(void)r;
	m32_gl_invalidate_state_cache();
	s_in_dlist = 1;
	glNewList(a[0], a[1]);
}
static void f_glEndList(uint32_t *a, struct hres *r)
{
	(void)a; (void)r;
	glEndList();
	s_in_dlist = 0;
	m32_gl_invalidate_state_cache();
}
static void f_glCallList(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	glCallList(a[0]);
	m32_gl_invalidate_state_cache();
}
static void f_glCallLists(uint32_t *a, struct hres *r)
{
	(void)r;
	if (m32_gl_batch_pending) m32_gl_flush_batch();
	glCallLists((GLsizei)a[0], a[1], a[2] ? G2H(a[2]) : NULL);
	m32_gl_invalidate_state_cache();
}
static void f_glBindFramebufferEXT(uint32_t *a, struct hres *r)
{
	(void)r;
	if (a[0] == GL_FRAMEBUFFER_EXT || a[0] == GL_DRAW_FRAMEBUFFER_EXT) m32_gl_bound_fbo = a[1];
	glBindFramebufferEXT(a[0], a[1]);
}
static void f_glBindFramebuffer(uint32_t *a, struct hres *r)
{
	(void)r;
	if (a[0] == GL_FRAMEBUFFER_EXT || a[0] == GL_DRAW_FRAMEBUFFER_EXT) m32_gl_bound_fbo = a[1];
	glBindFramebuffer(a[0], a[1]);
}
static void f_glFramebufferTexture2DEXT(uint32_t *a, struct hres *r) { (void)r; glFramebufferTexture2DEXT(a[0], a[1], a[2], a[3], (GLint)a[4]); }
static void f_glFramebufferRenderbufferEXT(uint32_t *a, struct hres *r) { (void)r; glFramebufferRenderbufferEXT(a[0], a[1], a[2], a[3]); }
static void f_glAlphaFunc(uint32_t *a, struct hres *r)
{
	(void)r;
	float v; memcpy(&v, &a[1], 4);
	if (gl_cache_on()) {
		if (s_cur_af_valid && s_cur_af_fn == a[0] && s_cur_af_ref == v) return;
		s_cur_af_fn = a[0]; s_cur_af_ref = v; s_cur_af_valid = 1;
	}
	glAlphaFunc(a[0], v);
}
static void f_glBlendEquation(uint32_t *a, struct hres *r) { (void)r; glBlendEquation(a[0]); }
static void f_glStencilFunc(uint32_t *a, struct hres *r) { (void)r; glStencilFunc(a[0], (GLint)a[1], a[2]); }
static void f_glStencilOp(uint32_t *a, struct hres *r) { (void)r; glStencilOp(a[0], a[1], a[2]); }
static void f_glPolygonOffset(uint32_t *a, struct hres *r) { (void)r; float f, u; memcpy(&f, &a[0], 4); memcpy(&u, &a[1], 4); glPolygonOffset(f, u); }
static void f_glUniformMatrix3fv(uint32_t *a, struct hres *r) { (void)r; glUniformMatrix3fv((GLint)a[0], (GLsizei)a[1], (GLboolean)a[2], (const GLfloat *)(uintptr_t)a[3]); }
static void f_glUniform1iv(uint32_t *a, struct hres *r) { (void)r; glUniform1iv((GLint)a[0], (GLsizei)a[1], (const GLint *)(uintptr_t)a[2]); }
static void f_glTexParameteri(uint32_t *a, struct hres *r) { (void)r; glTexParameteri(a[0], a[1], (GLint)a[2]); }

static struct hfn gl_fast[] = {
	R("_glDrawRangeElements", f_glDrawRangeElements),
	R("_glDrawElements", f_glDrawElements),
	R("_glDrawArrays", f_glDrawArrays),
	R("_glBindTexture", f_glBindTexture),
	R("_glDeleteTextures", f_glDeleteTextures),
	R("_glActiveTexture", f_glActiveTexture), R("_glActiveTextureARB", f_glActiveTexture),
	R("_glBindBuffer", f_glBindBuffer), R("_glBindBufferARB", f_glBindBuffer),
	R("_glBufferData", f_glBufferData), R("_glBufferDataARB", f_glBufferData),
	R("_glBufferSubData", f_glBufferSubData), R("_glBufferSubDataARB", f_glBufferSubData),
	R("_glBufferParameteriAPPLE", f_glBufferParameteriAPPLE),
	R("_glBindVertexArrayAPPLE", f_glBindVertexArrayAPPLE),
	R("_glDeleteVertexArraysAPPLE", f_glDeleteVertexArraysAPPLE),
	R("_glEnable", f_glEnable),
	R("_glDisable", f_glDisable),
	R("_glUseProgram", f_glUseProgram), R("_glUseProgramObjectARB", f_glUseProgram),
	R("_glUniform4fv", f_glUniform4fv), R("_glUniform4fvARB", f_glUniform4fv),
	R("_glUniform3fv", f_glUniform3fv), R("_glUniform3fvARB", f_glUniform3fv),
	R("_glUniform2fv", f_glUniform2fv), R("_glUniform2fvARB", f_glUniform2fv),
	R("_glUniform1fv", f_glUniform1fv), R("_glUniform1fvARB", f_glUniform1fv),
	R("_glUniform1f", f_glUniform1f), R("_glUniform1fARB", f_glUniform1f),
	R("_glUniform1i", f_glUniform1i), R("_glUniform1iARB", f_glUniform1i),
	R("_glUniformMatrix4fv", f_glUniformMatrix4fv), R("_glUniformMatrix4fvARB", f_glUniformMatrix4fv),
	R("_glVertexAttribPointer", f_glVertexAttribPointer), R("_glVertexAttribPointerARB", f_glVertexAttribPointer),
	R("_glEnableVertexAttribArray", f_glEnableVertexAttribArray), R("_glEnableVertexAttribArrayARB", f_glEnableVertexAttribArray),
	R("_glDisableVertexAttribArray", f_glDisableVertexAttribArray), R("_glDisableVertexAttribArrayARB", f_glDisableVertexAttribArray),
	R("_glViewport", f_glViewport),
	R("_glScissor", f_glScissor),
	R("_glDepthRange", f_glDepthRange),
	R("_glDepthMask", f_glDepthMask),
	R("_glDepthFunc", f_glDepthFunc),
	R("_glCullFace", f_glCullFace),
	R("_glFrontFace", f_glFrontFace),
	R("_glStencilMask", f_glStencilMask),
	R("_glStencilMaskSeparate", f_glStencilMaskSeparate),
	R("_glClear", f_glClear),
	R("_glClearColor", f_glClearColor),
	R("_glClearDepth", f_glClearDepth),
	R("_glPopAttrib", f_glPopAttrib),
	R("_glPopClientAttrib", f_glPopClientAttrib),
	R("_glNewList", f_glNewList),
	R("_glEndList", f_glEndList),
	R("_glCallList", f_glCallList),
	R("_glCallLists", f_glCallLists),
	R("_glAttachShader", f_glAttachShader), R("_glAttachObjectARB", f_glAttachShader),
	R("_glLinkProgram", f_glLinkProgram), R("_glLinkProgramARB", f_glLinkProgram),
	R("_glBindFramebufferEXT", f_glBindFramebufferEXT), R("_glBindFramebuffer", f_glBindFramebuffer),
	R("_glFramebufferTexture2DEXT", f_glFramebufferTexture2DEXT),
	R("_glFramebufferRenderbufferEXT", f_glFramebufferRenderbufferEXT),
	R("_glAlphaFunc", f_glAlphaFunc),
	R("_glBlendEquation", f_glBlendEquation),
	R("_glStencilFunc", f_glStencilFunc),
	R("_glStencilOp", f_glStencilOp),
	R("_glPolygonOffset", f_glPolygonOffset),
	R("_glUniformMatrix3fv", f_glUniformMatrix3fv), R("_glUniformMatrix3fvARB", f_glUniformMatrix3fv),
	R("_glUniform1iv", f_glUniform1iv), R("_glUniform1ivARB", f_glUniform1iv),
	R("_glTexParameteri", f_glTexParameteri),
};

void thunks_gl_gen_init(void);
void thunks_gl_init(void)
{
	REGISTER(gls);
	thunks_gl_gen_init();
	OVERRIDE(gl_fast);
	thunk_override(&h_glBlendFunc_ui, 1);
	thunk_override(&h_glBlendFuncSeparate_ui, 1);
	thunk_override(&h_glColorMask_ui, 1);
}
