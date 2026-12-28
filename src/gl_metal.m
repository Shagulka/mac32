// Direct Metal execution of the Telltale GL stream. One logical context,
// including calls made on the loading thread. Both the ring decoder and the
// unbuffered host dispatcher call the same hfn closure, in submission order.
#import "gl_metal.h"
#import <OpenGL/gl.h>
#import <OpenGL/glext.h>
#include "thunks.h"
#include <os/lock.h>
#include <string.h>
#include <sys/mman.h>

int gl_metal_enabled;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLCommandBuffer> command;
static id<MTLRenderCommandEncoder> encoder;
static unsigned frame, draws, passes, rejected;
static GLenum error;
static void unsupported(const char *what, unsigned value)
{
	if (rejected++ < 32) fprintf(stderr, "[gl-metal] unsupported %s (%#x)\n", what, value);
	error = GL_INVALID_OPERATION;
}

// Separate GL namespaces. Zero is the default object. Reuse deleted names,
// and bound every guest-provided index before touching a table.
#define LIMIT 16384
enum space { BUFFER, TEXTURE, VAO, FBO, RBO, SHADER, PROGRAM, SPACES };
static unsigned nextName[SPACES], recycled[SPACES][LIMIT], freeCount[SPACES];
static uint8_t exists[SPACES][LIMIT];
static unsigned generate(enum space space)
{
	unsigned n = freeCount[space] ? recycled[space][--freeCount[space]] : ++nextName[space];
	if (n >= LIMIT) die("gl-metal: object limit reached in namespace %d", space);
	exists[space][n] = 1;
	return n;
}

struct buffer {
	id<MTLBuffer> metal;
	g32 address;
	unsigned size;
	int shadow, used;
};
struct attribute {
	unsigned buffer, offset, stride;
	MTLVertexFormat format;
};
struct vao {
	struct attribute attr[GM_ATTRS];
	unsigned enabled, indices;
};
struct texture {
	id<MTLTexture> metal;
	id<MTLSamplerState> sampler;
	unsigned min, mag, wrapS, wrapT, maxLevel;
};
struct framebuffer {
	unsigned color, depth, depthTexture;
};
struct stage {
	struct gm_shader *shader;
	float data[GM_VECTORS][4];
	unsigned unit[GM_SAMPLERS];
};
struct program {
	unsigned shaders[2];
	struct stage stage[2];
	int linked;
};
static struct buffer buffers[LIMIT];
static struct vao vaos[LIMIT];
static struct texture textures[LIMIT];
static id<MTLTexture> renderbuffers[LIMIT];
static struct framebuffer fbos[LIMIT];
static struct gm_shader *shaders[LIMIT];
static int isFragment[LIMIT];
static struct program *programs[LIMIT];
static unsigned vao, array, unit, bound[GM_SAMPLERS], fbo, rbo, program;
static unsigned unpack = 4;
static int viewport[4], scissor[4];
static double depthRange[2] = {0, 1};
static int depthTest, writeDepth = 1, blend, culling, scissors, alphaTest;
static MTLBlendOperation equation = MTLBlendOperationAdd;
static GLenum depthFunc = GL_LESS, front = GL_CCW, cull = GL_BACK;
static GLenum srcFactor = GL_ONE, dstFactor = GL_ZERO, alphaFunc = GL_ALWAYS;
static float alphaRef, clearColor[4];
static double clearDepth = 1;
static unsigned writeMask = MTLColorWriteMaskAll;
static unsigned width, height, worldW, worldH, uiW, uiH;
static id<MTLTexture> world, overlay, backDepth;
static int ui;

unsigned gl_metal_binding(unsigned pname)
{
	os_unfair_lock_lock(&lock);
	unsigned value = pname == GL_ARRAY_BUFFER_BINDING ? array : vaos[vao].indices;
	os_unfair_lock_unlock(&lock);
	return value;
}

static struct buffer *binding(unsigned target)
{
	return &buffers[target == GL_ARRAY_BUFFER ? array : vaos[vao].indices];
}

static void dropBuffer(struct buffer *b)
{
	[b->metal release];
	if (b->shadow) low_free(b->address);
	*b = (struct buffer){0};
}

// The Metal deallocator owns the pages until all commands referencing them
// complete. Orphan an already submitted allocation before the next CPU write.
static void storage(struct buffer *b, unsigned size, const void *data)
{
	if (!size || size > 0x7fffffff) {
		dropBuffer(b);
		return;
	}
	unsigned length = (size + 4095) & ~4095u;
	g32 p = low_pages(length, PROT_READ | PROT_WRITE);
	if (data) memcpy(G2H(p), data, size);
	dropBuffer(b);
	b->size = size;
	b->address = p;
	b->metal = [device newBufferWithBytesNoCopy:G2H(p)
	                                     length:length
	                                    options:MTLResourceStorageModeShared
	                                deallocator:^(void *ptr, NSUInteger len) {
		                          low_free(H2G(ptr));
	                                }];
	if (!b->metal) {
		b->shadow = 1;
		b->metal = [device newBufferWithBytes:G2H(p) length:length options:MTLResourceStorageModeShared];
	}
	if (!b->metal) die("gl-metal: cannot allocate %u bytes", size);
}

static id<MTLTexture> target(MTLPixelFormat format, unsigned w, unsigned h)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
	                                                                             width:w
	                                                                            height:h
	                                                                         mipmapped:NO];
	d.storageMode = MTLStorageModePrivate;
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	id<MTLTexture> t = [device newTextureWithDescriptor:d];
	if (!t) die("gl-metal: cannot allocate render target %ux%u", w, h);
	return t;
}

static MTLPixelFormat depthFormat(unsigned gl)
{
	if (gl == GL_DEPTH24_STENCIL8_EXT)
		return device.isDepth24Stencil8PixelFormatSupported ? MTLPixelFormatDepth24Unorm_Stencil8
		                                                    : MTLPixelFormatDepth32Float_Stencil8;
	return MTLPixelFormatDepth32Float;
}

static MTLPixelFormat pixelFormat(unsigned internal, unsigned format)
{
	switch (internal) {
	case GL_COMPRESSED_RGB_S3TC_DXT1_EXT:
	case GL_COMPRESSED_RGBA_S3TC_DXT1_EXT:
		return MTLPixelFormatBC1_RGBA;
	case GL_COMPRESSED_RGBA_S3TC_DXT3_EXT:
		return MTLPixelFormatBC2_RGBA;
	case GL_COMPRESSED_RGBA_S3TC_DXT5_EXT:
		return MTLPixelFormatBC3_RGBA;
	case GL_LUMINANCE:
	case GL_LUMINANCE8:
	case GL_R8:
		return MTLPixelFormatR8Unorm;
	case GL_R32F:
		return MTLPixelFormatR32Float;
	case GL_DEPTH_COMPONENT24:
	case GL_DEPTH_COMPONENT32F:
	case GL_DEPTH24_STENCIL8_EXT:
		return depthFormat(internal);
	case GL_RGB:
	case GL_RGB8:
	case GL_RGBA:
	case GL_RGBA8:
		return format == GL_BGRA ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
	default:
		unsupported("internal format", internal);
		return MTLPixelFormatInvalid;
	}
}

static void endPass(void);

static void upload(struct texture *t, uint32_t *a, int compressed, int sub)
{
	unsigned level = a[1], internal = a[2], w = a[sub ? 4 : 3], h = a[sub ? 5 : 4];
	unsigned format = compressed ? 0 : a[6], type = compressed ? 0 : a[7];
	const uint8_t *bytes = G2H(a[compressed ? 7 : 8]);
	if (level > 14 || !w || !h || w > 16384 || h > 16384) {
		unsupported("texture extent", w);
		return;
	}
	if (!sub && !level) {
		MTLPixelFormat pf = pixelFormat(internal, format);
		if (!pf) return;
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
		                                                                             width:w
		                                                                            height:h
		                                                                         mipmapped:YES];
		d.usage = MTLTextureUsageShaderRead;
		d.storageMode = MTLStorageModeShared;
		int depth = pf == MTLPixelFormatDepth32Float_Stencil8 || pf == MTLPixelFormatDepth24Unorm_Stencil8 ||
		            pf == MTLPixelFormatDepth32Float;
		int swizzle = internal == GL_RGB || internal == GL_RGB8 || internal == GL_LUMINANCE ||
		              internal == GL_LUMINANCE8;
		if (depth || (!compressed && !bytes && !swizzle)) {
			d.usage |= MTLTextureUsageRenderTarget;
			d.storageMode = MTLStorageModePrivate;
		}
		if (internal == GL_LUMINANCE || internal == GL_LUMINANCE8)
			d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
			                                          MTLTextureSwizzleRed, MTLTextureSwizzleOne);
		else if (internal == GL_RGB8 || internal == GL_RGB)
			d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
			                                          MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
		[t->metal release];
		t->metal = [device newTextureWithDescriptor:d];
		if (!t->metal) {
			unsupported("Metal pixel format", (unsigned)pf);
			return;
		}
	}
	if (!bytes) return;
	// Packed depth/stencil has no direct shared upload layout on Apple GPUs.
	if (t->metal.pixelFormat == MTLPixelFormatDepth32Float ||
	    t->metal.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
	    t->metal.pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8) {
		unsupported("CPU depth/stencil upload", internal);
		return;
	}
	unsigned x = sub ? a[2] : 0, y = sub ? a[3] : 0;
	if (level >= t->metal.mipmapLevelCount || (uint64_t)x + w > MAX(1u, (unsigned)t->metal.width >> level) ||
	    (uint64_t)y + h > MAX(1u, (unsigned)t->metal.height >> level)) {
		unsupported("mip level", level);
		return;
	}
	unsigned row = w * 4;
	uint8_t *converted = NULL;
	if (compressed) {
		row = ((w + 3) / 4) * (t->metal.pixelFormat == MTLPixelFormatBC1_RGBA ? 8 : 16);
		if ((uint64_t)row * ((h + 3) / 4) > a[6]) {
			unsupported("compressed length", a[6]);
			return;
		}
	} else if (format == GL_RGB || type == GL_UNSIGNED_INT_8_8_8_8) {
		unsigned channels = format == GL_RGB ? 3 : 4;
		unsigned stride = (w * channels + unpack - 1) & ~(unpack - 1);
		converted = malloc(row * h);
		if (!converted) die("gl-metal: upload allocation");
		for (unsigned j = 0; j < h; j++)
			for (unsigned i = 0; i < w; i++) {
				const uint8_t *s = bytes + j * stride + i * channels;
				uint8_t *p = converted + j * row + i * 4;
				if (channels == 3) {
					memcpy(p, s, 3);
					p[3] = 255;
				} else {
					p[0] = s[3];
					p[1] = s[2];
					p[2] = s[1];
					p[3] = s[0];
				}
			}
		bytes = converted;
	} else if (t->metal.pixelFormat == MTLPixelFormatR8Unorm)
		row = (w + unpack - 1) & ~(unpack - 1);
	MTLRegion region = MTLRegionMake2D(x, y, w, h);
	if (t->metal.storageMode == MTLStorageModePrivate) {
		// A subimage into an initially empty render target requires staging.
		MTLTextureDescriptor *d =
		    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t->metal.pixelFormat
		                                                       width:w
		                                                      height:h
		                                                   mipmapped:NO];
		d.storageMode = MTLStorageModeShared;
		id<MTLTexture> src = [device newTextureWithDescriptor:d];
		[src replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
		endPass();
		if (!command) command = [[queue commandBuffer] retain];
		id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
		[blit copyFromTexture:src
		          sourceSlice:0
		          sourceLevel:0
		         sourceOrigin:MTLOriginMake(0, 0, 0)
		           sourceSize:region.size
		            toTexture:t->metal
		     destinationSlice:0
		     destinationLevel:level
		    destinationOrigin:region.origin];
		[blit endEncoding];
		[src release];
	} else
		[t->metal replaceRegion:region mipmapLevel:level withBytes:bytes bytesPerRow:row];
	free(converted);
}

static MTLSamplerAddressMode addressMode(unsigned mode)
{
	if (mode == GL_CLAMP_TO_BORDER) return MTLSamplerAddressModeClampToBorderColor;
	if (mode == GL_CLAMP || mode == GL_CLAMP_TO_EDGE) return MTLSamplerAddressModeClampToEdge;
	return MTLSamplerAddressModeRepeat;
}
static id<MTLSamplerState> sampler(struct texture *t)
{
	if (!t->sampler) {
		MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
		d.sAddressMode = addressMode(t->wrapS);
		d.tAddressMode = addressMode(t->wrapT);
		d.magFilter = t->mag == GL_NEAREST ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
		d.minFilter = t->min == GL_NEAREST ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
		if (t->min == GL_LINEAR_MIPMAP_LINEAR) d.mipFilter = MTLSamplerMipFilterLinear;
		d.lodMaxClamp = t->maxLevel;
		t->sampler = [device newSamplerStateWithDescriptor:d];
		[d release];
	}
	return t->sampler;
}

static id<MTLTexture> colorAttachment, depthAttachment;
static void endPass(void)
{
	[encoder endEncoding];
	[encoder release];
	encoder = nil;
}

static int beginPass(unsigned clear)
{
	if (encoder && !clear) return 1;
	endPass();
	int fresh = 0;
	if (fbo) {
		colorAttachment = textures[fbos[fbo].color].metal;
		depthAttachment =
		    fbos[fbo].depthTexture ? textures[fbos[fbo].depthTexture].metal : renderbuffers[fbos[fbo].depth];
	} else {
		if (!width || !height) {
			if (viewport[2] <= 0 || viewport[3] <= 0) return 0;
			width = worldW = uiW = viewport[2];
			height = worldH = uiH = viewport[3];
		}
		id<MTLTexture> *back = ui ? &overlay : &world;
		unsigned w = ui ? uiW : worldW, h = ui ? uiH : worldH;
		if (!*back) {
			*back = target(MTLPixelFormatBGRA8Unorm, w, h);
			fresh = 1;
		}
		if (backDepth.width != w || backDepth.height != h) {
			[backDepth release];
			backDepth = target(MTLPixelFormatDepth32Float, w, h);
		}
		colorAttachment = *back;
		depthAttachment = backDepth;
	}
	if (!colorAttachment) {
		unsupported("incomplete framebuffer", fbo);
		return 0;
	}
	if (!command) command = [[queue commandBuffer] retain];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[0];
	c.texture = colorAttachment;
	c.loadAction = (fresh || (clear & GL_COLOR_BUFFER_BIT)) ? MTLLoadActionClear : MTLLoadActionLoad;
	c.storeAction = MTLStoreActionStore;
	c.clearColor = (fresh && ui && !fbo)
	                   ? MTLClearColorMake(0, 0, 0, 0)
	                   : MTLClearColorMake(clearColor[0], clearColor[1], clearColor[2], clearColor[3]);
	if (depthAttachment) {
		d.depthAttachment.texture = depthAttachment;
		d.depthAttachment.loadAction =
		    (fresh || (clear & GL_DEPTH_BUFFER_BIT)) ? MTLLoadActionClear : MTLLoadActionLoad;
		d.depthAttachment.storeAction = MTLStoreActionStore;
		d.depthAttachment.clearDepth = clearDepth;
	}
	encoder = [[command renderCommandEncoderWithDescriptor:d] retain];
	passes++;
	return encoder != nil;
}

static void flushQuads(void);

void gl_metal_split(void)
{
	os_unfair_lock_lock(&lock);
	flushQuads();
	endPass();
	ui = 1;
	os_unfair_lock_unlock(&lock);
}

// Submit on the same queue as MetalFX. The presenter retains the two color
// textures through its asynchronous compositing work on the second queue.
void gl_metal_finish(int w, int h, int ww, int wh, int uw, int uh, id<MTLTexture> *out, id<MTLTexture> *hud)
{
	os_unfair_lock_lock(&lock);
	flushQuads();
	endPass();
	width = w;
	height = h;
	worldW = ww;
	worldH = wh;
	uiW = uw;
	uiH = uh;
	if (!world && device) {
		unsigned old = fbo;
		fbo = ui = 0;
		beginPass(GL_COLOR_BUFFER_BIT);
		endPass();
		fbo = old;
	}
	*out = [world autorelease];
	*hud = [overlay autorelease];
	world = overlay = nil;
	ui = 0;
	if (command) {
		unsigned n = frame++, count = draws, enc = passes;
		int log = verbose || !(n % 120);
		[command addCompletedHandler:^(id<MTLCommandBuffer> cb) {
		  if (!cb.error) m32_present_scene_time(1000.0 * (cb.GPUEndTime - cb.GPUStartTime));
		  if (cb.error)
			  fprintf(stderr, "[gl-metal] GPU error: %s\n", cb.error.localizedDescription.UTF8String);
		  else if (log)
			  fprintf(stderr, "[gl-metal] frame %u draws %u passes %u scene GPU %.3f ms\n", n, count, enc,
				  1000.0 * (cb.GPUEndTime - cb.GPUStartTime));
		}];
		[command commit];
		[command release];
		command = nil;
	}
	draws = passes = 0;
	os_unfair_lock_unlock(&lock);
}

static MTLBlendFactor factor(unsigned f)
{
	switch (f) {
	case GL_ZERO:
		return MTLBlendFactorZero;
	case GL_ONE:
		return MTLBlendFactorOne;
	case GL_SRC_ALPHA:
		return MTLBlendFactorSourceAlpha;
	case GL_ONE_MINUS_SRC_ALPHA:
		return MTLBlendFactorOneMinusSourceAlpha;
	default:
		unsupported("blend", f);
		return MTLBlendFactorOne;
	}
}

struct pipelineKey {
	unsigned program, color, depth, mask, blend, src, dst, ui, op;
	unsigned format[GM_ATTRS], stride[GM_ATTRS];
};
static id<MTLRenderPipelineState> pipeline(struct program *p)
{
	static NSMutableDictionary *cache;
	static struct pipelineKey last;
	static id<MTLRenderPipelineState> hot;
	struct pipelineKey k = {program,
	                        (unsigned)colorAttachment.pixelFormat,
	                        (unsigned)depthAttachment.pixelFormat,
	                        writeMask,
	                        blend,
	                        srcFactor,
	                        dstFactor,
	                        ui && !fbo,
	                        (unsigned)equation};
	unsigned attrs = p->stage[0].shader->attributes;
	for (unsigned bits = attrs; bits; bits &= bits - 1) {
		int i = __builtin_ctz(bits);
		struct attribute *a = &vaos[vao].attr[i];
		if (!a->format || !(vaos[vao].enabled & (1u << i)) || !buffers[a->buffer].metal) {
			unsupported("vertex attribute", i);
			return nil;
		}
		k.format[i] = (unsigned)a->format;
		k.stride[i] = a->stride;
	}
	if (hot && !memcmp(&k, &last, sizeof k)) return hot;
	if (!cache) cache = [NSMutableDictionary new];
	NSData *key = [NSData dataWithBytes:&k length:sizeof k];
	last = k;
	hot = [cache objectForKey:key];
	if (hot) return hot;
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = p->stage[0].shader->function;
	d.fragmentFunction = p->stage[1].shader->function;
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	for (unsigned bits = attrs; bits; bits &= bits - 1) {
		int i = __builtin_ctz(bits);
		vd.attributes[i].format = k.format[i];
		vd.attributes[i].bufferIndex = 2 + i;
		vd.layouts[2 + i].stride = k.stride[i];
	}
	d.vertexDescriptor = vd;
	d.depthAttachmentPixelFormat = k.depth;
	MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
	c.pixelFormat = k.color;
	c.writeMask = k.mask | ((k.ui && k.mask) ? MTLColorWriteMaskAlpha : 0);
	c.blendingEnabled = blend;
	if (blend) {
		c.rgbBlendOperation = k.op;
		c.alphaBlendOperation = k.op;
		c.sourceRGBBlendFactor = factor(k.src);
		c.destinationRGBBlendFactor = factor(k.dst);
		c.sourceAlphaBlendFactor = k.ui ? MTLBlendFactorOne : factor(k.src);
		c.destinationAlphaBlendFactor = factor(k.dst);
		if (k.ui && k.dst == GL_ONE) c.sourceAlphaBlendFactor = MTLBlendFactorZero;
	}
	NSError *err = nil;
	hot = [device newRenderPipelineStateWithDescriptor:d error:&err];
	[d release];
	if (!hot) {
		fprintf(stderr, "[gl-metal] pipeline %u error: %s\n", program, err.localizedDescription.UTF8String);
		return nil;
	}
	[cache setObject:hot forKey:key];
	[hot release];
	return hot;
}

static id<MTLDepthStencilState> depthState(void)
{
	static id<MTLDepthStencilState> cache[2][8];
	unsigned write = depthTest && writeDepth;
	unsigned cmp = depthTest ? (depthFunc - GL_NEVER) & 7 : MTLCompareFunctionAlways;
	if (!cache[write][cmp]) {
		MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
		d.depthCompareFunction = cmp;
		d.depthWriteEnabled = write;
		cache[write][cmp] = [device newDepthStencilStateWithDescriptor:d];
		[d release];
	}
	return cache[write][cmp];
}

static void draw(unsigned mode, unsigned first, unsigned count, unsigned type, unsigned offset);

// Foliage is drawn in runs of independently transformed six-index quads.
// Reuse the original vertex buffers. Each vertex ID looks up its own bank
// of vertex uniforms. A shared index across two draws ends the run because
// it cannot refer to two different banks. Fragment uniforms stay constant.
#define QUADS 256
#define BANK 16
static struct {
	unsigned count, high, generation;
	unsigned seen[65536];
	uint16_t slot[65536], indices[QUADS * 6];
	float constants[QUADS * BANK][4];
} batch;

static void flushQuads(void)
{
	if (!batch.count) return;
	draw(GL_TRIANGLES, 0, 6 * batch.count, GL_UNSIGNED_SHORT, 0);
	batch.count = batch.high = 0;
}

static void drawRange(uint32_t *a)
{
	struct program *p = programs[program];
	struct buffer *b = &buffers[vaos[vao].indices];
	if (!p || !p->linked || p->stage[0].shader->vectors > BANK || a[0] != GL_TRIANGLES || a[3] != 6 ||
	    a[4] != GL_UNSIGNED_SHORT || (a[5] & 1) || (uint64_t)a[5] + 12 > b->size) {
		flushQuads();
		draw(a[0], 0, a[3], a[4], a[5]);
		return;
	}
	const uint16_t *idx = G2H(b->address + a[5]);
	if (batch.count == QUADS) flushQuads();
	for (int i = 0; i < 6 && batch.count; i++)
		if (batch.seen[idx[i]] == batch.generation) flushQuads();
	if (!batch.count && !++batch.generation) {
		memset(batch.seen, 0, sizeof batch.seen);
		batch.generation = 1;
	}
	unsigned bank = batch.count * p->stage[0].shader->vectors;
	memcpy(batch.constants + bank, p->stage[0].data, p->stage[0].shader->vectors * 16);
	for (int i = 0; i < 6; i++) {
		unsigned j = idx[i];
		batch.seen[j] = batch.generation;
		batch.slot[j] = bank;
		batch.high = MAX(batch.high, j);
		batch.indices[batch.count * 6 + i] = j;
	}
	batch.count++;
}

static void draw(unsigned mode, unsigned first, unsigned count, unsigned type, unsigned offset)
{
	struct program *p = programs[program];
	if (!count) return;
	if (!p || !p->linked) {
		unsupported("draw program", program);
		return;
	}
	if (!beginPass(0)) return;
	id<MTLRenderPipelineState> state = pipeline(p);
	if (!state) return;
	// Offscreen textures must preserve GL's bottom row at v=0. The final
	// world and UI textures already have the top-left orientation of MetalFX.
	double w = colorAttachment.width, h = colorAttachment.height;
	double sx = fbo ? 1 : w / width, sy = fbo ? 1 : h / height;
	double y = fbo ? viewport[1] : height - (double)viewport[1] - viewport[3];
	[encoder setViewport:(MTLViewport){viewport[0] * sx, y * sy, viewport[2] * sx, viewport[3] * sy,
	                                   depthRange[0], depthRange[1]}];
	MTLScissorRect clip = {0, 0, w, h};
	if (scissors) {
		double top = fbo ? scissor[1] : height - (double)scissor[1] - scissor[3];
		double x0 = MAX(0, scissor[0] * sx), y0 = MAX(0, top * sy);
		double x1 = MIN(w, ((double)scissor[0] + scissor[2]) * sx), y1 = MIN(h, (top + scissor[3]) * sy);
		if (x1 - x0 < 1 || y1 - y0 < 1) return;
		clip = (MTLScissorRect){x0, y0, x1 - x0, y1 - y0};
	}
	[encoder setScissorRect:clip];
	[encoder setRenderPipelineState:state];
	[encoder setDepthStencilState:depthState()];
	[encoder setCullMode:!culling ? MTLCullModeNone : cull == GL_BACK ? MTLCullModeBack : MTLCullModeFront];
	[encoder
	    setFrontFacingWinding:((front == GL_CCW) ^ !!fbo) ? MTLWindingCounterClockwise : MTLWindingClockwise];
	float params[2] = {fbo ? -1 : 1, batch.count != 0};
	float test[2] = {alphaTest && alphaFunc != GL_ALWAYS, alphaFunc == GL_NEVER ? 1 : alphaRef};
	[encoder setVertexBytes:params length:8 atIndex:1];
	[encoder setFragmentBytes:test length:8 atIndex:1];
	struct stage *vs = &p->stage[0], *fs = &p->stage[1];
	if (batch.count) {
		unsigned banks = 16 * MAX(1, vs->shader->vectors) * batch.count;
		unsigned map = (batch.high + 1) * 2;
		id<MTLBuffer> data = [device newBufferWithLength:banks + map options:MTLResourceStorageModeShared];
		memcpy(data.contents, batch.constants, banks);
		memcpy((char *)data.contents + banks, batch.slot, map);
		[encoder setVertexBuffer:data offset:0 atIndex:0];
		[encoder setVertexBuffer:data offset:banks atIndex:18];
		[data release];
	} else {
		[encoder setVertexBytes:vs->data length:16 * MAX(1, vs->shader->vectors) atIndex:0];
		[encoder setVertexBytes:params length:8 atIndex:18];
	}
	[encoder setFragmentBytes:fs->data length:16 * MAX(1, fs->shader->vectors) atIndex:0];
	for (unsigned bits = vs->shader->attributes; bits; bits &= bits - 1) {
		int i = __builtin_ctz(bits);
		struct attribute *a = &vaos[vao].attr[i];
		struct buffer *b = &buffers[a->buffer];
		if (a->offset >= b->size) {
			unsupported("vertex offset", a->offset);
			return;
		}
		[encoder setVertexBuffer:b->metal offset:a->offset atIndex:2 + i];
		b->used = 1;
	}
	for (int i = 0; i < fs->shader->samplers; i++) {
		struct texture *t = &textures[bound[fs->unit[i]]];
		if (!t->metal || t->metal == colorAttachment) {
			unsupported("texture binding", fs->unit[i]);
			return;
		}
		[encoder setFragmentTexture:t->metal atIndex:i];
		[encoder setFragmentSamplerState:sampler(t) atIndex:i];
	}
	if (batch.count) {
		id<MTLBuffer> indices = [device newBufferWithBytes:batch.indices
		                                            length:count * 2
		                                           options:MTLResourceStorageModeShared];
		[encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
		                    indexCount:count
		                     indexType:MTLIndexTypeUInt16
		                   indexBuffer:indices
		             indexBufferOffset:0];
		[indices release];
	} else if (mode == GL_TRIANGLE_FAN && count == 4 && !type) {
		static id<MTLBuffer> quad;
		static const uint16_t indices[] = {0, 1, 2, 0, 2, 3};
		if (!quad)
			quad = [device newBufferWithBytes:indices
			                           length:sizeof indices
			                          options:MTLResourceStorageModeShared];
		[encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
		                    indexCount:6
		                     indexType:MTLIndexTypeUInt16
		                   indexBuffer:quad
		             indexBufferOffset:0
		                 instanceCount:1
		                    baseVertex:first
		                  baseInstance:0];
	} else if (mode == GL_TRIANGLES && type) {
		struct buffer *b = &buffers[vaos[vao].indices];
		if ((type != GL_UNSIGNED_SHORT && type != GL_UNSIGNED_INT) ||
		    offset + (uint64_t)count * (type == GL_UNSIGNED_SHORT ? 2 : 4) > b->size) {
			unsupported("index buffer", vaos[vao].indices);
			return;
		}
		[encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
		                    indexCount:count
		                     indexType:type == GL_UNSIGNED_SHORT ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32
		                   indexBuffer:b->metal
		             indexBufferOffset:offset];
		b->used = 1;
	} else if (mode == GL_TRIANGLES && !type)
		[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:first vertexCount:count];
	else {
		unsupported("primitive", mode);
		return;
	}
	draws++;
}

static void erase(enum space space, unsigned idn)
{
	if (!idn || idn >= LIMIT || !exists[space][idn]) return;
	exists[space][idn] = 0;
	recycled[space][freeCount[space]++] = idn;
	switch (space) {
	case BUFFER:
		dropBuffer(&buffers[idn]);
		if (array == idn) array = 0;
		if (vaos[vao].indices == idn) vaos[vao].indices = 0;
		break;
	case VAO:
		vaos[idn] = (struct vao){0};
		if (vao == idn) vao = 0;
		break;
	case TEXTURE:
		[textures[idn].metal release];
		[textures[idn].sampler release];
		textures[idn] = (struct texture){0};
		for (int i = 0; i < GM_SAMPLERS; i++)
			if (bound[i] == idn) bound[i] = 0;
		break;
	case RBO:
		[renderbuffers[idn] release];
		renderbuffers[idn] = nil;
		if (rbo == idn) rbo = 0;
		break;
	case FBO:
		fbos[idn] = (struct framebuffer){0};
		if (fbo == idn) {
			endPass();
			fbo = 0;
		}
		break;
	default:
		break;
	}
}

static MTLVertexFormat vertexFormat(unsigned n, unsigned type, unsigned norm)
{
	if (type == GL_FLOAT && n >= 1 && n <= 4) return MTLVertexFormatFloat + n - 1;
	if (type == GL_SHORT && norm && n >= 2 && n <= 4) return MTLVertexFormatShort2Normalized + n - 2;
	if (type == GL_UNSIGNED_BYTE && norm && n == 4) return MTLVertexFormatUChar4Normalized;
	unsupported("attribute type", type);
	return MTLVertexFormatInvalid;
}

static int location(struct program *p, const char *name)
{
	if (!p || !p->linked) return -1;
	for (int j = 0; j < 2; j++) {
		struct gm_shader *s = p->stage[j].shader;
		for (int i = 0; i < s->count; i++)
			if (!strcmp(s->uniforms[i].name, name)) return j * GM_UNIFORMS + i;
	}
	return -1;
}

static void shaderSource(struct gm_shader *s, uint32_t *a)
{
	if (!s || !a[2]) return;
	g32 *strings = G2H(a[2]);
	int *lens = G2H(a[3]);
	NSMutableData *src = [NSMutableData data];
	for (int i = 0; i < (int)a[1]; i++) {
		const char *str = G2H(strings[i]);
		if (str) [src appendBytes:str length:lens && lens[i] >= 0 ? (size_t)lens[i] : strlen(str)];
	}
	[src appendBytes:"" length:1];
	free(s->source);
	[s->function release];
	s->function = nil;
	s->source = strdup(src.bytes);
}

// clang-format off
#define COMMANDS(X) \
	X(ActiveTexture) X(AlphaFunc) X(AttachShader) X(BindAttribLocation) X(BindBuffer) \
	X(BindFramebufferEXT) X(BindRenderbufferEXT) X(BindTexture) X(BindVertexArrayAPPLE) X(BlendEquation) \
	X(BlendFunc) X(BufferData) X(Clear) X(ClearColor) X(ClearDepth) \
	X(ColorMask) X(CompileShader) X(CompressedTexImage2D) X(CreateProgram) X(CreateShader) \
	X(CullFace) X(DeleteBuffers) X(DeleteFramebuffersEXT) X(DeleteRenderbuffersEXT) X(DeleteTextures) \
	X(DeleteVertexArraysAPPLE) X(DepthFunc) X(DepthMask) X(DepthRange) X(Disable) \
	X(DisableVertexAttribArray) X(DrawArrays) X(DrawRangeElements) X(DrawElements) X(Enable) \
	X(EnableVertexAttribArray) X(FramebufferRenderbufferEXT) X(FramebufferTexture2DEXT) X(FrontFace) X(GenBuffers) \
	X(GenFramebuffersEXT) X(GenRenderbuffersEXT) X(GenTextures) X(GenVertexArraysAPPLE) X(GetError) \
	X(GetIntegerv) X(GetProgramiv) X(GetShaderiv) X(GetString) X(GetUniformLocation) \
	X(LinkProgram) X(MapBuffer) X(PixelStorei) X(RenderbufferStorageEXT) X(Scissor) \
	X(ShaderSource) X(StencilFunc) X(StencilMask) X(StencilOp) X(TexImage2D) \
	X(TexParameterf) X(TexParameterfv) X(TexParameteri) X(TexSubImage2D) X(Uniform1f) \
	X(Uniform1i) X(Uniform4fv) X(UniformMatrix4fv) X(UnmapBuffer) X(UseProgram) \
	X(VertexAttribPointer) X(Viewport)
// clang-format on
#define LABEL(name) OP_##name,
enum op { UNKNOWN, COMMANDS(LABEL) };
#define ENTRY(name) {"_gl" #name, OP_##name},
static const struct {
	const char *name;
	enum op op;
} names[] = {COMMANDS(ENTRY)};

static void execute(struct hfn *fn, uint32_t *a, struct hres *r)
{
	enum op op = (enum op)(uintptr_t)fn->ctx;
	struct texture *t = &textures[bound[unit]];
	struct vao *v = &vaos[vao];
	struct program *p = programs[program];
	r->rax = 0;
	if (batch.count && op != OP_DrawRangeElements &&
	    !((op == OP_Uniform4fv || op == OP_UniformMatrix4fv) && a[0] < GM_UNIFORMS))
		flushQuads();
	switch (op) {
#define OBJECTS(gen, del, space)                                                                                     \
	case OP_##gen:                                                                                               \
	case OP_##del:                                                                                               \
		for (int i = 0; i < (int)a[0]; i++) {                                                                \
			unsigned *ids = G2H(a[1]);                                                                   \
			if (op == OP_##gen)                                                                          \
				ids[i] = generate(space);                                                            \
			else                                                                                         \
				erase(space, ids[i]);                                                                \
		}                                                                                                    \
		break
		OBJECTS(GenBuffers, DeleteBuffers, BUFFER);
		OBJECTS(GenTextures, DeleteTextures, TEXTURE);
		OBJECTS(GenVertexArraysAPPLE, DeleteVertexArraysAPPLE, VAO);
		OBJECTS(GenFramebuffersEXT, DeleteFramebuffersEXT, FBO);
		OBJECTS(GenRenderbuffersEXT, DeleteRenderbuffersEXT, RBO);
#undef OBJECTS
	case OP_GetError:
		RET(error);
		error = 0;
		break;
	case OP_GetIntegerv: {
		int *out = G2H(a[1]);
		switch (a[0]) {
		case GL_MAX_VARYING_FLOATS:
			*out = 64;
			break;
		case GL_MAX_TEXTURE_UNITS:
			*out = 8;
			break;
		case GL_ARRAY_BUFFER_BINDING:
			*out = array;
			break;
		case GL_ELEMENT_ARRAY_BUFFER_BINDING:
			*out = v->indices;
			break;
		default:
			*out = 0;
			unsupported("GetIntegerv", a[0]);
		}
		break;
	}
	case OP_GetString: {
		static g32 version, language, renderer;
		if (!version) {
			version = gstrdup("2.1 mac32 Metal");
			language = gstrdup("1.20");
			renderer = gstrdup(device.name.UTF8String);
		}
		RET(a[0] == GL_VERSION ? version : a[0] == GL_RENDERER ? renderer : language);
		break;
	}
	case OP_BindBuffer:
		if (a[1] >= LIMIT) break;
		if (a[0] == GL_ARRAY_BUFFER)
			array = a[1];
		else
			v->indices = a[1];
		break;
	case OP_BindVertexArrayAPPLE:
		if (a[0] < LIMIT) vao = a[0];
		break;
	case OP_BufferData:
		storage(binding(a[0]), a[1], G2H(a[2]));
		break;
	case OP_MapBuffer: {
		struct buffer *b = binding(a[0]);
		if (b->used && a[1] != GL_READ_ONLY) storage(b, b->size, G2H(b->address));
		RET(b->address);
		break;
	}
	case OP_UnmapBuffer: {
		struct buffer *b = binding(a[0]);
		if (b->shadow) memcpy(b->metal.contents, G2H(b->address), b->size);
		RET(GL_TRUE);
		break;
	}
	case OP_VertexAttribPointer:
		if (a[0] < GM_ATTRS) {
			unsigned stride = a[4] ?: a[1] * (a[2] == GL_FLOAT ? 4 : a[2] == GL_SHORT ? 2 : 1);
			v->attr[a[0]] = (struct attribute){array, a[5], stride, vertexFormat(a[1], a[2], a[3])};
		}
		break;
	case OP_EnableVertexAttribArray:
		if (a[0] < GM_ATTRS) v->enabled |= 1u << a[0];
		break;
	case OP_DisableVertexAttribArray:
		if (a[0] < GM_ATTRS) v->enabled &= ~(1u << a[0]);
		break;
	case OP_ActiveTexture:
		if (a[0] - GL_TEXTURE0 < GM_SAMPLERS)
			unit = a[0] - GL_TEXTURE0;
		else
			unsupported("texture unit", a[0]);
		break;
	case OP_BindTexture:
		if (a[1] < LIMIT) bound[unit] = a[1];
		break;
	case OP_TexImage2D:
	case OP_CompressedTexImage2D:
	case OP_TexSubImage2D:
		upload(t, a, op == OP_CompressedTexImage2D, op == OP_TexSubImage2D);
		break;
	case OP_PixelStorei:
		if (a[0] == GL_UNPACK_ALIGNMENT && (a[1] == 1 || a[1] == 2 || a[1] == 4 || a[1] == 8)) unpack = a[1];
		break;
	case OP_TexParameteri:
		switch (a[1]) {
		case GL_TEXTURE_MIN_FILTER:
			t->min = a[2];
			break;
		case GL_TEXTURE_MAG_FILTER:
			t->mag = a[2];
			break;
		case GL_TEXTURE_WRAP_S:
			t->wrapS = a[2];
			break;
		case GL_TEXTURE_WRAP_T:
			t->wrapT = a[2];
			break;
		case GL_TEXTURE_MAX_LEVEL:
			t->maxLevel = a[2];
			break;
		default:
			unsupported("texture parameter", a[1]);
		}
		[t->sampler release];
		t->sampler = nil;
		break;
	case OP_TexParameterf:
	case OP_TexParameterfv: // anisotropy 1, transparent border
		break;
	case OP_BindFramebufferEXT:
		endPass();
		if (a[1] < LIMIT) fbo = a[1];
		break;
	case OP_BindRenderbufferEXT:
		if (a[1] < LIMIT) rbo = a[1];
		break;
	case OP_RenderbufferStorageEXT:
		[renderbuffers[rbo] release];
		renderbuffers[rbo] = target(depthFormat(a[1]), a[2], a[3]);
		break;
	case OP_FramebufferTexture2DEXT:
		endPass();
		if (a[3] >= LIMIT) break;
		if (a[1] == GL_COLOR_ATTACHMENT0_EXT)
			fbos[fbo].color = a[3];
		else if (a[1] == GL_DEPTH_ATTACHMENT_EXT) {
			fbos[fbo].depthTexture = a[3];
			fbos[fbo].depth = 0;
		} else
			unsupported("FBO texture attachment", a[1]);
		break;
	case OP_FramebufferRenderbufferEXT:
		endPass();
		if (a[3] >= LIMIT) break;
		if (a[1] == GL_DEPTH_ATTACHMENT_EXT) {
			fbos[fbo].depth = a[3];
			fbos[fbo].depthTexture = 0;
		} else
			unsupported("FBO renderbuffer attachment", a[1]);
		break;
	case OP_CreateShader: {
		unsigned name = generate(SHADER);
		isFragment[name] = a[0] == GL_FRAGMENT_SHADER;
		shaders[name] = calloc(1, sizeof(struct gm_shader));
		RET(name);
		break;
	}
	case OP_CreateProgram: {
		unsigned name = generate(PROGRAM);
		programs[name] = calloc(1, sizeof(struct program));
		RET(name);
		break;
	}
	case OP_ShaderSource:
		if (a[0] < LIMIT) shaderSource(shaders[a[0]], a);
		break;
	case OP_CompileShader:
		if (a[0] < LIMIT && shaders[a[0]]) gm_compile(device, shaders[a[0]], !isFragment[a[0]]);
		break;
	case OP_GetShaderiv:
		*(int *)G2H(a[2]) =
		    a[0] < LIMIT && shaders[a[0]] && shaders[a[0]]->function && a[1] == GL_COMPILE_STATUS;
		break;
	case OP_AttachShader:
		if (a[0] < LIMIT && programs[a[0]] && a[1] < LIMIT) programs[a[0]]->shaders[isFragment[a[1]]] = a[1];
		break;
	case OP_BindAttribLocation: {
		char *name = G2H(a[2]);
		if (!name || name[0] != 'A' || strtoul(name + 1, NULL, 16) != a[1])
			unsupported("attribute location", a[1]);
		break;
	}
	case OP_LinkProgram:
		if (a[0] < LIMIT && (p = programs[a[0]])) {
			p->linked = 1;
			for (int j = 0; j < 2; j++) {
				struct gm_shader *s = shaders[p->shaders[j]];
				p->stage[j].shader = s;
				if (!s || !s->function) p->linked = 0;
			}
		}
		break;
	case OP_GetProgramiv:
		*(int *)G2H(a[2]) =
		    a[0] < LIMIT && programs[a[0]] && programs[a[0]]->linked && a[1] == GL_LINK_STATUS;
		break;
	case OP_UseProgram:
		if (a[0] < LIMIT) program = a[0];
		break;
	case OP_GetUniformLocation:
		RET(a[0] < LIMIT ? location(programs[a[0]], G2H(a[1])) : -1);
		break;
	case OP_Uniform4fv:
	case OP_UniformMatrix4fv:
	case OP_Uniform1f:
	case OP_Uniform1i: {
		if (!p || !p->linked || a[0] >= 2 * GM_UNIFORMS) break;
		struct stage *st = &p->stage[a[0] / GM_UNIFORMS];
		int i = a[0] % GM_UNIFORMS;
		if (i >= st->shader->count) break;
		struct gm_uniform *u = &st->shader->uniforms[i];
		float *dst = st->data[u->offset];
		if (op == OP_Uniform1i) {
			if (u->sampler >= 0 && a[1] < GM_SAMPLERS) st->unit[u->sampler] = a[1];
		} else if (op == OP_Uniform1f)
			memcpy(dst, a + 1, 4);
		else {
			int matrix = op == OP_UniformMatrix4fv;
			unsigned len = matrix ? 4 : 1;
			if (a[1] > (unsigned)u->vectors / len || (matrix && (uint8_t)a[2])) {
				unsupported("uniform size or transpose", a[1]);
				break;
			}
			if (a[1]) memcpy(dst, G2H(a[matrix ? 3 : 2]), a[1] * len * 16);
		}
		break;
	}
	case OP_Enable:
	case OP_Disable: {
		int on = op == OP_Enable;
		switch (a[0]) {
		case GL_DEPTH_TEST:
			depthTest = on;
			break;
		case GL_ALPHA_TEST:
			alphaTest = on;
			break;
		case GL_CULL_FACE:
			culling = on;
			break;
		case GL_SCISSOR_TEST:
			scissors = on;
			break;
		case GL_BLEND:
			blend = on;
			break;
		default:
			if (on && a[0] != GL_TEXTURE_2D) unsupported("capability", a[0]);
		}
		break;
	}
	case OP_AlphaFunc:
		if (a[0] != GL_ALWAYS && a[0] != GL_NEVER && a[0] != GL_GREATER) unsupported("alpha test", a[0]);
		alphaFunc = a[0];
		memcpy(&alphaRef, a + 1, 4);
		break;
	case OP_CullFace:
		cull = a[0];
		break;
	case OP_FrontFace:
		front = a[0];
		break;
	case OP_DepthMask:
		writeDepth = (uint8_t)a[0] != 0;
		break;
	case OP_DepthFunc:
		depthFunc = a[0];
		break;
	case OP_DepthRange:
		memcpy(depthRange, a, sizeof depthRange);
		break;
	case OP_Viewport:
		memcpy(viewport, a, sizeof viewport);
		break;
	case OP_Scissor:
		memcpy(scissor, a, sizeof scissor);
		break;
	case OP_ColorMask:
		writeMask = 0;
		for (int i = 0; i < 4; i++)
			if ((uint8_t)a[i]) writeMask |= MTLColorWriteMaskRed >> i;
		break;
	case OP_StencilOp:
	case OP_StencilMask:
	case OP_StencilFunc:
		break; // stencil test disabled
	case OP_BlendEquation:
		if (a[0] == GL_FUNC_ADD)
			equation = MTLBlendOperationAdd;
		else if (a[0] == GL_FUNC_REVERSE_SUBTRACT)
			equation = MTLBlendOperationReverseSubtract;
		else
			unsupported("blend equation", a[0]);
		break;
	case OP_BlendFunc:
		srcFactor = a[0];
		dstFactor = a[1];
		break;
	case OP_ClearColor:
		memcpy(clearColor, a, sizeof clearColor);
		break;
	case OP_ClearDepth:
		memcpy(&clearDepth, a, sizeof clearDepth);
		break;
	case OP_Clear:
		beginPass(a[0]);
		break;
	case OP_DrawRangeElements:
		drawRange(a);
		break;
	case OP_DrawElements:
		draw(a[0], 0, a[1], a[2], a[3]);
		break;
	case OP_DrawArrays:
		draw(a[0], a[1], a[2], 0, 0);
		break;
	default:
		unsupported(fn->name, 0);
	}
}

static void dispatchMetal(struct hfn *h, uint32_t *args, struct hres *r)
{
	os_unfair_lock_lock(&lock);
	if (!device) {
		queue = m32_present_queue();
		device = queue.device;
		if (!device) die("gl-metal: Metal presenter unavailable");
		fprintf(stderr, "[gl-metal] direct renderer on %s\n", device.name.UTF8String);
	}
	// Avoid a pool push/pop per uniform. Drain temporary descriptors on
	// all other calls, including draws and resource creation.
	enum op op = (enum op)(uintptr_t)h->ctx;
	if ((op == OP_Uniform4fv || op == OP_UniformMatrix4fv) && (!batch.count || args[0] < GM_UNIFORMS))
		execute(h, args, r);
	else
		@autoreleasepool {
			execute(h, args, r);
		}
	os_unfair_lock_unlock(&lock);
}

static void install(struct hfn *h)
{
	if (!h->gl || h->name[3] < 'A' || h->name[3] > 'Z') return;
	h->kind = 'C';
	h->fn = dispatchMetal;
	h->ctx = NULL;
	for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
		if (!strcmp(names[i].name, h->name)) {
			h->ctx = (void *)(uintptr_t)names[i].op;
			break;
		}
	}
}

void gl_metal_init(void)
{
	const char *e = getenv("MAC32_GL_METAL");
	if (!e || strcmp(e, "1")) return;
	gl_metal_enabled = 1;
	thunk_each(install);
}
