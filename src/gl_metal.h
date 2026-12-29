#pragma once

// Optional single-context renderer for Telltale's programmable GL 2.1 subset.
extern int gl_metal_enabled;
void gl_metal_init(void);
unsigned gl_metal_binding(unsigned pname);
struct hfn;
void gl_metal_run(unsigned *p, unsigned *end, struct hfn *const *ops);

#ifdef __OBJC__
#import <Metal/Metal.h>
id<MTLCommandQueue> m32_present_queue(void);
void gl_metal_split(void);
void m32_present_scene_time(double ms);
void gl_metal_finish(int width, int height, int worldW, int worldH, int uiW, int uiH, id<MTLTexture> *world,
                     id<MTLTexture> *ui);

#define GM_ATTRS 16
#define GM_UNIFORMS 64
#define GM_SAMPLERS 16
#define GM_VECTORS 256
struct gm_uniform {
	char name[32];
	int offset, vectors, sampler;
};
struct gm_shader {
	char *source;
	id<MTLFunction> function;
	unsigned attributes;
	int count, vectors, samplers;
	struct gm_uniform uniforms[GM_UNIFORMS];
};
int gm_compile(id<MTLDevice> device, struct gm_shader *shader, int vertex);
#endif
