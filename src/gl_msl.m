// Telltale hlsl2glsl output is a sequence of declarations and a straight-line
// main. Parse the interface, then let the Metal compiler check the expression
// grammar. Each stage has its own bank of float4 registers and sampler slots.
#import "gl_metal.h"
#include <string.h>
#include <ctype.h>

static int translate(struct gm_shader *s, int vertex, NSMutableString *msl)
{
	const char *src = s->source, *main = strstr(src, "void main");
	const char *body = main ? strchr(main, '{') : NULL, *end = strrchr(src, '}');
	if (!body || !end || end <= body) return 0;
	NSMutableString *input = [NSMutableString string], *vary = [NSMutableString string];
	NSMutableString *args = [NSMutableString string], *locals = [NSMutableString string];
	NSMutableString *outputs = [NSMutableString string];
	for (const char *p = src; p < main;) {
		while (p < main && isspace((unsigned char)*p))
			p++;
		if (p == main) break;
		if (!strncmp(p, "//", 2) || !strncmp(p, "#version", 8)) {
			p = strchr(p, '\n');
			if (!p) return 0;
			continue;
		}
		char kind[16], type[16], name[32];
		int n = 0, count = 1;
		if (sscanf(p, "%15s %15s %31[a-zA-Z0-9_] %n", kind, type, name, &n) != 3) return 0;
		p += n;
		if (*p == '[') {
			n = 0;
			if (sscanf(p, "[%d] %n", &count, &n) != 1 || !n || count < 1 || count > GM_VECTORS) return 0;
			p += n;
		}
		if (*p++ != ';') return 0;
		if (!strcmp(kind, "attribute")) {
			// The engine binds A0..AF to the corresponding hex index.
			if (!vertex || name[0] != 'A' || !isxdigit(name[1]) || name[2]) return 0;
			unsigned a = (unsigned)strtoul(name + 1, NULL, 16);
			s->attributes |= 1u << a;
			[input appendFormat:@"%s %s [[attribute(%u)]];\n", type, name, a];
			[locals appendFormat:@"auto %s = in.%s;\n", name, name];
		} else if (!strcmp(kind, "varying")) {
			[vary appendFormat:@"%s %s [[user(v%s)]];\n", type, name, name];
			if (vertex) {
				[locals appendFormat:@"%s %s = {};\n", type, name];
				[outputs appendFormat:@"out.%s = %s;\n", name, name];
			} else
				[locals appendFormat:@"auto %s = in.%s;\n", name, name];
		} else if (!strcmp(kind, "uniform")) {
			if (s->count >= GM_UNIFORMS) return 0;
			struct gm_uniform *u = &s->uniforms[s->count++];
			strcpy(u->name, name);
			u->offset = s->vectors;
			u->sampler = -1;
			if (!strcmp(type, "sampler2D")) {
				if (vertex || s->samplers >= GM_SAMPLERS) return 0;
				int t = u->sampler = s->samplers++;
				[args appendFormat:
				          @", texture2d<float> %s [[texture(%d)]], sampler %s_s [[sampler(%d)]]",
				          name, t, name, t];
				continue;
			}
			int i = u->offset;
			if (!strcmp(type, "mat4") && count == 1) {
				[locals appendFormat:@"float4x4 %s(U[%d],U[%d],U[%d],U[%d]);\n", name, i, i + 1,
				                     i + 2, i + 3];
				count = 4;
			} else if (!strcmp(type, "vec4")) {
				if (count == 1)
					[locals appendFormat:@"auto %s = U[%d];\n", name, i];
				else
					[locals appendFormat:@"const device float4 *%s = U + %d;\n", name, i];
			} else if (!strcmp(type, "float") && count == 1)
				[locals appendFormat:@"float %s = U[%d].x;\n", name, i];
			else
				return 0;
			u->vectors = count;
			s->vectors += count;
			if (s->vectors > GM_VECTORS) return 0;
		} else
			return 0;
	}
	[msl appendString:@"#include <metal_stdlib>\nusing namespace metal;\n"
	                   "typedef float2 vec2; typedef float3 vec3; typedef float4 vec4; typedef float4x4 mat4;\n"
	                   "#define inversesqrt rsqrt\n#define texture2D(t,uv) t.sample(t##_s,uv)\n"
	                   "#define gl_FragColor gl_FragData[0]\n"];
	[msl appendFormat:@"struct Vary {float4 pos [[position]]; %@};\n", vary];
	if (vertex)
		[msl appendFormat:@"struct Input {%@};\nvertex Vary vs(Input in [[stage_in]], const device float4 "
		                  @"*regs [[buffer(0)]], constant float2 &params [[buffer(1)]], "
		                   "const device ushort *slots [[buffer(18)]], uint vid [[vertex_id]], uint iid [[instance_id]]) {\n"
		                   "const device float4 *U = regs + (params.y > 0 ? slots[vid] : iid * uint(-params.y)); float flip = "
				   "params.x;\nVary out = {}; float4 gl_Position;\n",
		                  input];
	else
		[msl appendFormat:@"fragment float4 fs(Vary in [[stage_in]], const device float4 *U [[buffer(0)]], "
		                  @"constant float2 &test [[buffer(1)]]%@) {\nfloat4 gl_FragData[1] = {};\n",
		                  args];
	[msl appendString:locals];
	NSString *code = [[NSString alloc] initWithBytes:body + 1
	                                          length:end - body - 1
	                                        encoding:NSUTF8StringEncoding];
	if (!code) return 0;
	[msl appendString:code];
	[code release];
	if (vertex) {
		[msl appendString:outputs];
		[msl appendString:@"out.pos = gl_Position; out.pos.z = (out.pos.z + out.pos.w)*0.5; out.pos.y *= "
		                  @"flip; return out;}"];
	} else
		[msl
		    appendString:
		        @"if (test.x > 0 && gl_FragData[0].a <= test.y) discard_fragment(); return gl_FragData[0];}"];
	return 1;
}

int gm_compile(id<MTLDevice> device, struct gm_shader *s, int vertex)
{
	static NSMutableDictionary *cache;
	if (s->function) return 1;
	NSMutableString *msl = [NSMutableString string];
	s->vectors = s->count = s->samplers = s->attributes = 0;
	if (!s->source || !translate(s, vertex, msl)) {
		fprintf(stderr, "[gl-metal] unsupported GLSL interface: %.100s\n", s->source ?: "(null)");
		return 0;
	}
	if (!cache) cache = [NSMutableDictionary new];
	s->function = [[cache objectForKey:msl] retain];
	if (!s->function) {
		NSError *err = nil;
		id<MTLLibrary> lib = [device newLibraryWithSource:msl options:nil error:&err];
		s->function = [lib newFunctionWithName:vertex ? @"vs" : @"fs"];
		[lib release];
		if (!s->function) {
			fprintf(stderr, "[gl-metal] MSL error %.48s: %s\n", s->source,
			        err.localizedDescription.UTF8String);
			return 0;
		}
		[cache setObject:s->function forKey:msl];
	}
	fprintf(stderr, "[gl-metal] compiled %s (%lu distinct MSL functions) %.*s\n", vertex ? "VS" : "FS",
	        (unsigned long)cache.count, (int)strcspn(s->source, "\n"), s->source);
	return 1;
}
