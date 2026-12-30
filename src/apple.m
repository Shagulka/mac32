// CoreFoundation, CoreGraphics, IOKit, Carbon and CGL for the guest.
// Opaque objects travel as handles ('o' in a signature, see objc.m).
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <IOKit/IOKitLib.h>
#import <OpenGL/OpenGL.h>
#import <ImageIO/ImageIO.h>
#import <CFNetwork/CFNetwork.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include "thunks.h"
#include <pthread.h>

#include "metal_present.h"

static int w_CGLFlushDrawable(CGLContextObj c) { return m32_metal_present_cgl(c); }

// Boolean / OSErr results: the host leaves junk above the low byte/half
static int w_CFBooleanGetValue(CFBooleanRef b) { return CFBooleanGetValue(b) ? 1 : 0; }
static int w_Gestalt(uint32_t sel, int32_t *resp)
{
	// 64-bit macOS has no QuickTime; quicktime.m stands in for its Movie Toolbox
	// (OpenTTD asks for 'qtim' before it plays music), so report a late 7.x version
	if (sel == 'qtim') { if (resp) *resp = 0x07608000; return 0; }
	SInt32 v = 0;
	OSErr e = Gestalt(sel, &v);
	if (resp) *resp = v;
	return e;
}
// Date conversions: LongDateTime is a 64-bit count of seconds since 1904,
// two stack slots when passed by value.
static void t_UCConvertCFAbsoluteTimeToLongDateTime(uint32_t *args, struct hres *r)
{
	double t;
	memcpy(&t, args, 8);
	LongDateTime out = 0;
	OSStatus rc = UCConvertCFAbsoluteTimeToLongDateTime(t, &out);
	if (!rc && A(2)) memcpy(G2H(A(2)), &out, 8);
	RET(rc);
}
static void t_UCConvertLongDateTimeToCFAbsoluteTime(uint32_t *args, struct hres *r)
{
	LongDateTime in;
	memcpy(&in, args, 8);
	CFAbsoluteTime out = 0;
	OSStatus rc = UCConvertLongDateTimeToCFAbsoluteTime(in, &out);
	if (!rc && A(2)) memcpy(G2H(A(2)), &out, 8);
	RET(rc);
}
static void t_UCConvertSecondsToCFAbsoluteTime(uint32_t *args, struct hres *r)
{
	CFAbsoluteTime out = 0;
	OSStatus rc = UCConvertSecondsToCFAbsoluteTime(A(0), &out);
	if (!rc && A(1)) memcpy(G2H(A(1)), &out, 8);
	RET(rc);
}
static CFStringRef w_CSCopyUserName(int short_name) { return CSCopyUserName(short_name != 0); }
// The launcher brings itself forward with the old Carbon call, which modern
// macOS ignores; ask AppKit as well.
static int w_SetFrontProcess(const ProcessSerialNumber *p)
{
	// the Carbon call, made this early, also keeps windows off the screen
	int self = p && !p->highLongOfPSN && p->lowLongOfPSN == kCurrentProcess;
	int rc = self ? 0 : SetFrontProcess(p);
	dispatch_async(dispatch_get_main_queue(), ^{
		[[NSRunningApplication currentApplication] activateWithOptions:NSApplicationActivateAllWindows];
	});
	return rc;
}
// Old SDL's main uses the private CPS calls to become a foreground app;
// both only ever name the current process.
void mac32_become_foreground(void);	// objc.m
static int w_CPSEnableForegroundOperation(void *psn) { (void)psn; mac32_become_foreground(); return 0; }
static int w_CPSSetFrontProcess(void *psn)
{
	ProcessSerialNumber me = { 0, kCurrentProcess };
	return w_SetFrontProcess(&me);
}
static int w_TransformProcessType(const ProcessSerialNumber *p, uint32_t t)
{
	LOG("TransformProcessType: psn {%u, %u} type %u\n", p ? p->highLongOfPSN : 0, p ? p->lowLongOfPSN : 0, t);
	// only the current process: become a foreground app through AppKit (objc.m)
	if (t == kProcessTransformToForegroundApplication && p && !p->highLongOfPSN && p->lowLongOfPSN == kCurrentProcess) {
		mac32_become_foreground();
		return 0;
	}
	// anything else goes to the host; it answers paramErr (-50) for a PSN it
	// does not know, so log that to tell this path from the one above
	int rc = TransformProcessType(p, t);
	LOG("TransformProcessType: host -> %d\n", rc);
	return rc;
}
static int w_SetSystemUIMode(uint32_t m, uint32_t o) { return SetSystemUIMode(m, o); }
// The launcher's mouseDown:/mouseUp: read the buttons here instead of from
// the event. Carbon defined it as the state as of the event being handled, so
// derive it from NSApp's current event (bit 0 left, 1 right, 2+ others), and
// add the live hardware state for everything else.
static uint32_t w_GetCurrentEventButtonState(void)
{
	uint32_t state = (uint32_t)[NSEvent pressedMouseButtons];
	NSEvent *e = [NSApp currentEvent];
	if (e) {
		switch (e.type) {
		case NSEventTypeLeftMouseDown: case NSEventTypeLeftMouseDragged: state |= 1; break;
		case NSEventTypeRightMouseDown: case NSEventTypeRightMouseDragged: state |= 2; break;
		case NSEventTypeOtherMouseDown: case NSEventTypeOtherMouseDragged: state |= 1u << e.buttonNumber; break;
		case NSEventTypeLeftMouseUp: state &= ~1u; break;
		case NSEventTypeRightMouseUp: state &= ~2u; break;
		case NSEventTypeOtherMouseUp: state &= ~(1u << e.buttonNumber); break;
		default: break;
		}
	}
	return state;
}
static int g_mouse_associated = 1;
static int w_CGAssociateMouseAndMouseCursorPosition(int associated)
{
	extern void mac32_cursor_mouse_associated(int);
	g_mouse_associated = (associated != 0);
	mac32_cursor_mouse_associated(associated);
	return CGAssociateMouseAndMouseCursorPosition(associated);
}
static int w_CGWarpMouseCursorPosition(float x, float y)
{
	double dx = x, dy = y;
	if (m32_fs_is_active()) {
		m32_fs_unmap_cg_point(&dx, &dy, 0);
		CGError e = CGWarpMouseCursorPosition(CGPointMake(dx, dy));
		CGAssociateMouseAndMouseCursorPosition(g_mouse_associated != 0);
		return e;
	}
	CGError e = CGWarpMouseCursorPosition(CGPointMake(dx, dy));
	if (m32_telltale_mode)
		CGAssociateMouseAndMouseCursorPosition(g_mouse_associated != 0);
	return e;
}
static int32_t w_CFArrayGetCount(CFArrayRef a) { return (int32_t)CFArrayGetCount(a); }
static const void *w_CFArrayGetValueAtIndex(CFArrayRef a, int32_t i) { return CFArrayGetValueAtIndex(a, i); }
static int32_t w_CFDataGetLength(CFDataRef d) { return (int32_t)CFDataGetLength(d); }
static int32_t w_CFStringGetLength(CFStringRef s) { return (int32_t)CFStringGetLength(s); }
static int w_CFStringGetCString(CFStringRef s, char *b, int32_t n, uint32_t e) { return CFStringGetCString(s, b, n, e) ? 1 : 0; }
static uint32_t w_CGDisplayPixelsWide(uint32_t d) { return (uint32_t)CGDisplayPixelsWide(d); }
static uint32_t w_CGDisplayPixelsHigh(uint32_t d) { return (uint32_t)CGDisplayPixelsHigh(d); }
static int w_CGCursorIsVisible(void) { return CGCursorIsVisible() ? 1 : 0; }
static uint32_t w_CGDisplayModeGetWidth(CGDisplayModeRef m) { return (uint32_t)CGDisplayModeGetWidth(m); }
static uint32_t w_CGDisplayModeGetHeight(CGDisplayModeRef m) { return (uint32_t)CGDisplayModeGetHeight(m); }
static int w_CGDisplayIsActive(uint32_t d) { return CGDisplayIsActive(d) ? 1 : 0; }

// the guest gets its own copy of CFData bytes (host memory is above 4 GB)
static void t_CFDataGetBytePtr(uint32_t *args, struct hres *r)
{
	CFDataRef d = hobj_unwrap(A(0));
	CFIndex n = CFDataGetLength(d);
	g32 g = gmalloc((uint32_t)n + 1);	// leaks with the CFData; fine for config blobs
	memcpy(G2H(g), CFDataGetBytePtr(d), (size_t)n);
	RET(g);
}

// i386 long/CFIndex/NSInteger are 32 bits and CGFloat is a float
static void t_CFNumberGetValue(uint32_t *args, struct hres *r)
{
	CFNumberType t = (CFNumberType)A(1);
	if (t == kCFNumberLongType || t == kCFNumberCFIndexType || t == kCFNumberNSIntegerType) t = kCFNumberSInt32Type;
	if (t == kCFNumberCGFloatType) t = kCFNumberFloat32Type;
	RET(CFNumberGetValue(hobj_unwrap(A(0)), t, G2H(A(2))) ? 1 : 0);
}
static void t_CFNumberCreate(uint32_t *args, struct hres *r)
{
	CFNumberType t = (CFNumberType)A(1);
	if (t == kCFNumberLongType || t == kCFNumberCFIndexType || t == kCFNumberNSIntegerType) t = kCFNumberSInt32Type;
	if (t == kCFNumberCGFloatType) t = kCFNumberFloat32Type;
	RET(hobj_wrap((void *)CFNumberCreate(NULL, t, G2H(A(2)))));
}

static void t_CFUserNotificationDisplayAlert(uint32_t *args, struct hres *r)
{
	// timeout (double: 2 slots) flags icon sound loc header message default alt other *response
	NSString *h = hobj_unwrap(A(6)), *m = hobj_unwrap(A(7));
	fprintf(stderr, "[mac32] alert: %s\n  %s\n", h.UTF8String ?: "", m.UTF8String ?: "");
	if (A(11)) *(uint32_t *)G2H(A(11)) = kCFUserNotificationDefaultResponse;
	RET(0);
}

// Display reconfiguration callbacks: the program's function is called from
// the host's. (From the DiRT 3 launcher by PipeKnight.)
struct display_callback {
	g32 function, context;
	struct display_callback *next;
};
static pthread_mutex_t display_callbacks_lock = PTHREAD_MUTEX_INITIALIZER;
static struct display_callback *display_callbacks;

static void display_changed(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *context)
{
	const struct display_callback *callback = context;
	gcall(callback->function, 3, display, flags, callback->context);
}

static CGError w_CGDisplayRegisterReconfigurationCallback(g32 function, g32 context)
{
	if (!function) return kCGErrorIllegalArgument;
	pthread_mutex_lock(&display_callbacks_lock);
	for (struct display_callback *it = display_callbacks; it; it = it->next) {
		if (it->function == function && it->context == context) {
			pthread_mutex_unlock(&display_callbacks_lock);
			return kCGErrorSuccess;
		}
	}
	struct display_callback *callback = malloc(sizeof *callback);
	if (!callback) {
		pthread_mutex_unlock(&display_callbacks_lock);
		return kCGErrorFailure;
	}
	*callback = (struct display_callback){ function, context, display_callbacks };
	CGError status = CGDisplayRegisterReconfigurationCallback(display_changed, callback);
	if (!status) display_callbacks = callback;
	else free(callback);
	pthread_mutex_unlock(&display_callbacks_lock);
	return status;
}

static CGError w_CGDisplayRemoveReconfigurationCallback(g32 function, g32 context)
{
	pthread_mutex_lock(&display_callbacks_lock);
	struct display_callback **slot = &display_callbacks;
	for (; *slot; slot = &(*slot)->next) {
		struct display_callback *callback = *slot;
		if (callback->function == function && callback->context == context) {
			CGError status = CGDisplayRemoveReconfigurationCallback(display_changed, callback);
			if (!status) {
				*slot = callback->next;
				free(callback);
			}
			pthread_mutex_unlock(&display_callbacks_lock);
			return status;
		}
	}
	pthread_mutex_unlock(&display_callbacks_lock);
	return kCGErrorIllegalArgument;
}

// CGL: object out-parameters become handles
static void t_CGLChoosePixelFormat(uint32_t *args, struct hres *r)
{
	CGLPixelFormatObj pix = NULL;
	GLint n = 0;
	CGLError e = CGLChoosePixelFormat(G2H(A(0)), &pix, &n);
	*(g32 *)G2H(A(1)) = hobj_wrap(pix);
	if (A(2)) *(int32_t *)G2H(A(2)) = n;
	RET(e);
}
static void t_CGLCreateContext(uint32_t *args, struct hres *r)
{
	CGLContextObj c = NULL;
	CGLError e = CGLCreateContext(hobj_unwrap(A(0)), hobj_unwrap(A(1)), &c);
	*(g32 *)G2H(A(2)) = hobj_wrap(c);
	RET(e);
}
static void t_CGLQueryRendererInfo(uint32_t *args, struct hres *r)
{
	CGLRendererInfoObj ri = NULL;
	GLint n = 0;
	CGLError e = CGLQueryRendererInfo(A(0), &ri, &n);
	*(g32 *)G2H(A(1)) = hobj_wrap(ri);
	if (A(2)) *(int32_t *)G2H(A(2)) = n;
	RET(e);
}

// CGDisplayAvailableModes/CurrentMode return dictionaries keyed by
// kCGDisplayWidth etc. If this macOS no longer builds them, make our own.
static CFDictionaryRef mode_dict(CGDisplayModeRef m)
{
	NSMutableDictionary *d = [NSMutableDictionary dictionary];
	d[@"Width"] = @(CGDisplayModeGetWidth(m));
	d[@"Height"] = @(CGDisplayModeGetHeight(m));
	d[@"BitsPerPixel"] = @32;
	d[@"BitsPerSample"] = @8;
	d[@"SamplesPerPixel"] = @3;
	d[@"RefreshRate"] = @(CGDisplayModeGetRefreshRate(m) ?: 60);
	d[@"Mode"] = @(CGDisplayModeGetIODisplayModeID(m));
	d[@"IOFlags"] = @(CGDisplayModeGetIOFlags(m));
	d[@"UsableForDesktopGUI"] = @(CGDisplayModeIsUsableForDesktopGUI(m));
	if (m32_telltale_mode) {
		d[@"SafeForHardware"] = @YES;
		d[@"Stretched"] = @NO;
	}
	return (CFDictionaryRef)CFBridgingRetain(d);
}
static void t_CGDisplayAvailableModes(uint32_t *args, struct hres *r)
{
	CFArrayRef a = CGDisplayAvailableModes(A(0));
	if (!a) {
		NSMutableArray *out = [NSMutableArray array];
		CGDisplayModeRef cur = CGDisplayCopyDisplayMode(A(0));
		size_t curW = cur ? CGDisplayModeGetWidth(cur) : 0;
		size_t curH = cur ? CGDisplayModeGetHeight(cur) : 0;
		int hasCur = 0;
		CFArrayRef ms = CGDisplayCopyAllDisplayModes(A(0), NULL);
		for (CFIndex i = 0; ms && i < CFArrayGetCount(ms); i++) {
			CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(ms, i);
			if (cur && CGDisplayModeGetWidth(m) == curW && CGDisplayModeGetHeight(m) == curH)
				hasCur = 1;
			[out addObject:(id)mode_dict(m)];
		}
		if (ms) CFRelease(ms);
		if (cur) {
			if (!hasCur && curW > 0 && curH > 0)
				[out addObject:(id)mode_dict(cur)];
			CGDisplayModeRelease(cur);
		}
		a = (CFArrayRef)CFBridgingRetain(out);
	}
	RET(hobj_wrap((void *)a));
}
static void t_CGDisplayCurrentMode(uint32_t *args, struct hres *r)
{
	CFDictionaryRef d = CGDisplayCurrentMode(A(0));
	if (!d) {
		CGDisplayModeRef m = CGDisplayCopyDisplayMode(A(0));
		d = mode_dict(m);
		CGDisplayModeRelease(m);
	}
	RET(hobj_wrap((void *)d));
}

static void init_zero(g32 a) { *(uint32_t *)G2H(a) = 0; }

// ---- more CoreFoundation ----------------------------------------------------------
// The guest passes &kCFTypeDictionaryKeyCallBacks etc.: our guest copies of
// those data symbols stand for the host's structs.
static g32 g_dkey, g_dval, g_arr, g_cskey, g_set;
static void init_cskey(g32 a) { g_cskey = a; }
static void init_dkey(g32 a) { g_dkey = a; }
static void init_dval(g32 a) { g_dval = a; }
static void init_arr(g32 a) { g_arr = a; }
static void init_set(g32 a) { g_set = a; }
static const void *cb_dict(g32 g)
{
	if (!g) return NULL;
	if (g == g_dkey) return &kCFTypeDictionaryKeyCallBacks;
	if (g == g_dval) return &kCFTypeDictionaryValueCallBacks;
	if (g == g_arr) return &kCFTypeArrayCallBacks;
	if (g == g_set) return &kCFTypeSetCallBacks;
	if (g == g_cskey) return &kCFCopyStringDictionaryKeyCallBacks;
	die("CF collection with custom callbacks (%#x) is not supported", g);
}
static void init_true(g32 a) { *(uint32_t *)G2H(a) = hobj_wrap((void *)kCFBooleanTrue); }
static void init_false(g32 a) { *(uint32_t *)G2H(a) = hobj_wrap((void *)kCFBooleanFalse); }
static void init_null(g32 a) { *(uint32_t *)G2H(a) = hobj_wrap((void *)kCFNull); }

static void t_CFDictionaryCreateMutable(uint32_t *args, struct hres *r)
{
	RET(hobj_wrap(CFDictionaryCreateMutable(NULL, (int32_t)A(1), cb_dict(A(2)), cb_dict(A(3)))));
}
static void t_CFSetCreateMutable(uint32_t *args, struct hres *r)
{
	RET(hobj_wrap(CFSetCreateMutable(NULL, (int32_t)A(1), cb_dict(A(2)))));
}
static void t_CFArrayCreateMutable(uint32_t *args, struct hres *r)
{
	RET(hobj_wrap(CFArrayCreateMutable(NULL, (int32_t)A(1), cb_dict(A(2)))));
}
// arrays of guest handles -> host arrays of objects
static const void **unwrap_list(g32 v, int32_t n)
{
	const void **h = malloc(sizeof *h * (size_t)(n > 0 ? n : 1));
	for (int32_t i = 0; i < n; i++) h[i] = hobj_unwrap(((g32 *)G2H(v))[i]);
	return h;
}
static void t_CFArrayCreate(uint32_t *args, struct hres *r)
{
	int32_t n = (int32_t)A(2);
	const void **v = unwrap_list(A(1), n);
	RET(hobj_wrap((void *)CFArrayCreate(NULL, v, n, cb_dict(A(3)))));
	free(v);
}
struct cf_sort_ctx { g32 fn, ctx; };
static CFComparisonResult cf_sort_tramp(const void *v1, const void *v2, void *p)
{
	struct cf_sort_ctx *c = p;
	return (CFComparisonResult)(int32_t)gcall(c->fn, 3, hobj_wrap((void *)v1), hobj_wrap((void *)v2), c->ctx);
}
static void t_CFArraySortValues(uint32_t *args, struct hres *r)
{
	(void)r;
	CFMutableArrayRef a = hobj_unwrap(A(0));
	CFRange rng = CFRangeMake((int32_t)A(1), (int32_t)A(2));
	struct cf_sort_ctx ctx = { A(3), A(4) };
	if (a && ctx.fn && rng.length > 1) CFArraySortValues(a, rng, cf_sort_tramp, &ctx);
}
static void t_CFArrayReplaceValues(uint32_t *args, struct hres *r)
{
	(void)r;
	CFMutableArrayRef a = hobj_unwrap(A(0));
	CFRange rng = CFRangeMake((int32_t)A(1), (int32_t)A(2));
	int32_t n = (int32_t)A(4);
	const void **v = (A(3) && n > 0) ? unwrap_list(A(3), n) : NULL;
	if (a) CFArrayReplaceValues(a, rng, v, v ? n : 0);
	free(v);
}
static void t_CFDictionaryCreate(uint32_t *args, struct hres *r)
{
	int32_t n = (int32_t)A(3);
	const void **k = unwrap_list(A(1), n), **v = unwrap_list(A(2), n);
	RET(hobj_wrap((void *)CFDictionaryCreate(NULL, k, v, n, cb_dict(A(4)), cb_dict(A(5)))));
	free(k); free(v);
}
// CFRange {CFIndex loc, len}: two words by value; returned in edx:eax
static void t_CFStringFind(uint32_t *args, struct hres *r)
{
	CFRange rg = CFStringFind(hobj_unwrap(A(0)), hobj_unwrap(A(1)), A(2));
	r->rax = (uint32_t)rg.location | (uint64_t)(uint32_t)rg.length << 32;
}
// ---- CFDictionary and CFSet: contents to the program ------------------------------
// (CFDictionaryGetKeysAndValues and CFDictionaryApplyFunction from the DiRT 3
// launcher by PipeKnight.)
struct dict_outputs { g32 *keys, *values; };
static void write_dict_entry(const void *key, const void *value, void *opaque)
{
	struct dict_outputs *outputs = opaque;
	if (outputs->keys) *outputs->keys++ = hobj_wrap((void *)key);
	if (outputs->values) *outputs->values++ = hobj_wrap((void *)value);
}
static void t_CFDictionaryGetKeysAndValues(uint32_t *args, struct hres *r)
{
	(void)r;
	struct dict_outputs outputs = { A(1) ? G2H(A(1)) : NULL, A(2) ? G2H(A(2)) : NULL };
	CFDictionaryApplyFunction(hobj_unwrap(A(0)), write_dict_entry, &outputs);
}

struct applier { g32 function, context; };
static void call_dict_applier(const void *key, const void *value, void *opaque)
{
	const struct applier *applier = opaque;
	gcall(applier->function, 3, hobj_wrap((void *)key), hobj_wrap((void *)value), applier->context);
}
static void t_CFDictionaryApplyFunction(uint32_t *args, struct hres *r)
{
	(void)r;
	struct applier applier = { A(1), A(2) };
	CFDictionaryApplyFunction(hobj_unwrap(A(0)), call_dict_applier, &applier);
}
static void call_set_applier(const void *value, void *opaque)
{
	const struct applier *applier = opaque;
	gcall(applier->function, 2, hobj_wrap((void *)value), applier->context);
}
static void t_CFSetApplyFunction(uint32_t *args, struct hres *r)
{
	(void)r;
	struct applier applier = { A(1), A(2) };
	CFSetApplyFunction(hobj_unwrap(A(0)), call_set_applier, &applier);
}

// ---- CFTree and CFXML ------------------------------------------------------
// (From the DiRT 3 launcher by PipeKnight.)
struct tree_applier { g32 function, context; };
static void call_cf_tree_applier(const void *child, void *opaque)
{
	const struct tree_applier *applier = opaque;
	gcall(applier->function, 2, hobj_wrap((void *)child), applier->context);
}
static void t_CFTreeApplyFunctionToChildren(uint32_t *args, struct hres *r)
{
	(void)r;
	struct tree_applier applier = { A(1), A(2) };
	CFTreeApplyFunctionToChildren(hobj_unwrap(A(0)), call_cf_tree_applier, &applier);
}

// A node's info is a small struct of object references that the program reads
// directly: it gets a copy in its own memory, with 4-byte handles, that
// lives as long as the node's own info does.
struct xml_element32 { g32 attributes, order; uint8_t empty, padding[3]; };

static void t_CFXMLNodeGetInfoPtr(uint32_t *args, struct hres *r)
{
	CFXMLNodeRef node = hobj_unwrap(A(0));
	const void *info = CFXMLNodeGetInfoPtr(node);
	g32 result = 0;
	if (info) switch (CFXMLNodeGetTypeCode(node)) {
	case kCFXMLNodeTypeElement: {
		const CFXMLElementInfo *host = info;
		g32 attributes = hobj_wrap((void *)host->attributes);
		result = hobj_wrap_block((void *)info, sizeof(struct xml_element32), attributes);
		*(struct xml_element32 *)G2H(result) = (struct xml_element32){
			attributes, hobj_wrap((void *)host->attributeOrder), host->isEmpty, {0}
		};
		break;
	}
	case kCFXMLNodeTypeDocument: {
		const CFXMLDocumentInfo *host = info;
		result = hobj_wrap_block((void *)info, sizeof(struct xml_element32), hobj_wrap((void *)host->sourceURL));
		((uint32_t *)G2H(result))[1] = host->encoding;
		break;
	}
	case kCFXMLNodeTypeProcessingInstruction: {
		const CFXMLProcessingInstructionInfo *host = info;
		result = hobj_wrap_block((void *)info, sizeof(struct xml_element32), hobj_wrap((void *)host->dataString));
		break;
	}
	default:
		break;
	}
	RET(result);
}

static void t_CFXMLNodeCreate(uint32_t *args, struct hres *r)
{
	// allocator, type, dataString, *info, version
	const uint32_t *guest = A(3) ? G2H(A(3)) : NULL;
	CFXMLElementInfo element;
	CFXMLDocumentInfo document;
	CFXMLProcessingInstructionInfo instruction;
	const void *info = NULL;
	if (guest) switch (A(1)) {
	case kCFXMLNodeTypeElement: {
		const struct xml_element32 *fields = (const void *)guest;
		element = (CFXMLElementInfo){ hobj_unwrap(fields->attributes), hobj_unwrap(fields->order), fields->empty, {0} };
		info = &element;
		break;
	}
	case kCFXMLNodeTypeDocument:
		document = (CFXMLDocumentInfo){ hobj_unwrap(guest[0]), guest[1] };
		info = &document;
		break;
	case kCFXMLNodeTypeProcessingInstruction:
		instruction = (CFXMLProcessingInstructionInfo){ hobj_unwrap(guest[0]) };
		info = &instruction;
		break;
	default:
		RET(0);
		return;
	}
	RET(hobj_wrap((void *)CFXMLNodeCreate(hobj_unwrap(A(0)), A(1),
		hobj_unwrap(A(2)), info, (int32_t)A(4))));
}

// the found range goes out through a pointer to two 4-byte words
// (from the DiRT 3 launcher by PipeKnight)
static void t_CFStringFindWithOptions(uint32_t *args, struct hres *r)
{
	CFRange result;
	Boolean found = CFStringFindWithOptions(hobj_unwrap(A(0)), hobj_unwrap(A(1)),
		CFRangeMake((int32_t)A(2), (int32_t)A(3)), A(4), &result);
	if (found && A(5)) {
		int32_t *out = G2H(A(5));
		out[0] = (int32_t)result.location;
		out[1] = (int32_t)result.length;
	}
	RET(found);
}
static void t_CFStringGetBytes(uint32_t *args, struct hres *r)
{
	// str, CFRange (2 words), enc, lossByte, isExternal, buf, maxLen, *usedLen
	CFIndex used = 0;
	CFIndex n = CFStringGetBytes(hobj_unwrap(A(0)), CFRangeMake((int32_t)A(1), (int32_t)A(2)), A(3),
				     (UInt8)A(4), A(5) & 0xff, A(6) ? G2H(A(6)) : NULL, (int32_t)A(7), &used);
	if (A(8)) *(int32_t *)G2H(A(8)) = (int32_t)used;
	RET(n);
}
static int32_t w_CFStringGetMaximumSizeForEncoding(int32_t n, uint32_t e) { return (int32_t)CFStringGetMaximumSizeForEncoding(n, e); }
static int32_t w_CFDictionaryGetCount(CFDictionaryRef d) { return (int32_t)CFDictionaryGetCount(d); }
static int w_CFDictionaryContainsKey(CFDictionaryRef d, const void *k) { return CFDictionaryContainsKey(d, k) ? 1 : 0; }
static int w_CFURLGetFileSystemRepresentation(CFURLRef u, uint32_t res, UInt8 *b, int32_t n) { return CFURLGetFileSystemRepresentation(u, res & 0xff, b, n) ? 1 : 0; }
static int w_CFPreferencesAppSynchronize(CFStringRef a) { return CFPreferencesAppSynchronize(a) ? 1 : 0; }
static int32_t w_CFRunLoopRunInMode(CFStringRef m, double s, uint32_t once) { return CFRunLoopRunInMode(m, s, once & 0xff); }
static CFStringRef w_CFStringCreateWithBytes(CFAllocatorRef a, const UInt8 *b, int32_t n, uint32_t e, uint32_t ext)
{ return CFStringCreateWithBytes(a, b, n, e, ext & 0xff); }
static CFStringRef w_CFStringCreateWithCharacters(CFAllocatorRef a, const UniChar *c, int32_t n) { return CFStringCreateWithCharacters(a, c, n); }
static void w_CFStringGetCharacters(CFStringRef s, int32_t loc, int32_t len, UniChar *b) { CFStringGetCharacters(s, CFRangeMake(loc, len), b); }
static int32_t w_CFStringCompare(CFStringRef a, CFStringRef b, uint32_t f) { return (int32_t)CFStringCompare(a, b, f); }
static CFMutableStringRef w_CFStringCreateMutable(CFAllocatorRef a, int32_t n) { return CFStringCreateMutable(a, n); }
static int32_t w_CFStringGetIntValue(CFStringRef s) { return CFStringGetIntValue(s); }
static CFCharacterSetRef w_CFCharacterSetGetPredefined(int32_t s) { return CFCharacterSetGetPredefined(s); }
static int w_CFCharacterSetIsCharacterMember(CFCharacterSetRef s, uint32_t c) { return CFCharacterSetIsCharacterMember(s, (UniChar)c) ? 1 : 0; }
static int w_CFCharacterSetIsLongCharacterMember(CFCharacterSetRef s, uint32_t c) { return CFCharacterSetIsLongCharacterMember(s, c) ? 1 : 0; }
static CFDataRef w_CFDataCreate(CFAllocatorRef a, const UInt8 *b, int32_t n) { return CFDataCreate(a, b, n); }

const char *describe_obj(g32 g);
void *guest_main_cfbundle(void);

// CFArrayApplyFunction(array, CFRange{loc,len}, applier, context): call the 32-bit applier
static void t_CFArrayApplyFunction(uint32_t *args, struct hres *r)
{
	(void)r;
	CFArrayRef a = hobj_unwrap(A(0));
	for (uint32_t i = A(1); i < A(1) + A(2); i++)
		gcall(A(3), 2, hobj_wrap((void *)CFArrayGetValueAtIndex(a, i)), A(4));
}
// CFUUIDBytes is 16 bytes: passed by value (4 words), returned through a hidden pointer
static void t_CFUUIDGetConstantUUIDWithBytes(uint32_t *args, struct hres *r)
{
	uint8_t *b = (uint8_t *)&args[1];
	RET(hobj_wrap((void *)CFUUIDGetConstantUUIDWithBytes(NULL, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
							       b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])));
}
// CFGregorianDate: 16 bytes with the same layout on both sides; returned
// through the hidden pointer (popped by the callee), passed in 4 stack slots.
_Static_assert(sizeof(CFGregorianDate) == 16, "CFGregorianDate is 16 bytes");
static void t_CFAbsoluteTimeGetGregorianDate(uint32_t *args, struct hres *r)
{
	double t;
	memcpy(&t, args + 1, 8);
	CFGregorianDate d = CFAbsoluteTimeGetGregorianDate(t, A(3) ? hobj_unwrap(A(3)) : NULL);
	memcpy(G2H(A(0)), &d, sizeof d);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void t_CFGregorianDateGetAbsoluteTime(uint32_t *args, struct hres *r)
{
	CFGregorianDate d;
	memcpy(&d, args, sizeof d);
	r->st0 = CFGregorianDateGetAbsoluteTime(d, A(4) ? hobj_unwrap(A(4)) : NULL);
	r->flags |= F_ST0;
}
static void t_CFUUIDGetUUIDBytes(uint32_t *args, struct hres *r)
{
	CFUUIDBytes u = CFUUIDGetUUIDBytes(hobj_unwrap(A(1)));
	memcpy(G2H(A(0)), &u, 16);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void t_IORegistryEntryCreateCFProperties(uint32_t *args, struct hres *r)
{
	CFMutableDictionaryRef d = NULL;
	kern_return_t k = IORegistryEntryCreateCFProperties(A(0), &d, NULL, A(3));
	*(g32 *)G2H(A(1)) = hobj_wrap(d);
	RET(k);
}
static uint32_t w_CFGetTypeID(CFTypeRef o) { return (uint32_t)CFGetTypeID(o); }
static uint32_t w_CFArrayGetTypeID(void) { return (uint32_t)CFArrayGetTypeID(); }
static uint32_t w_CFDictionaryGetTypeID(void) { return (uint32_t)CFDictionaryGetTypeID(); }
static uint32_t w_CFStringGetTypeID(void) { return (uint32_t)CFStringGetTypeID(); }
static uint32_t w_CFNumberGetTypeID(void) { return (uint32_t)CFNumberGetTypeID(); }
static uint32_t w_CFDataGetTypeID(void) { return (uint32_t)CFDataGetTypeID(); }
static void t_GetGlobalMouse(uint32_t *args, struct hres *r)
{
	(void)r;
	CGEventRef e = CGEventCreate(NULL);
	CGPoint p = CGEventGetLocation(e);
	CFRelease(e);
	int16_t *pt = G2H(A(0));	// Point {v, h}
	pt[0] = (int16_t)p.y;
	pt[1] = (int16_t)p.x;
}
static void t_io_unsupported(uint32_t *args, struct hres *r) { (void)args; RET(0xe00002c7); }	// kIOReturnUnsupported
static void t_ff_none(uint32_t *args, struct hres *r) { (void)args; RET(0x80040001); }		// FFERR_NOINTERFACE
static int w_CFEqual(CFTypeRef a, CFTypeRef b) { return CFEqual(a, b) ? 1 : 0; }
static CFURLRef w_CFURLCreateWithBytes(CFAllocatorRef a, const UInt8 *b, int32_t n, uint32_t enc, CFURLRef base)
{ return CFURLCreateWithBytes(a, b, n, enc, base); }
static void t_CFStringCreateWithFormat(uint32_t *args, struct hres *r)
{
	// alloc, formatOptions, format, ...: %@ handled by our formatter
	NSString *f = hobj_unwrap(A(2));
	int n;
	char *s = gvformat_objc(f.UTF8String, &args[3], &n, describe_obj);
	RET(hobj_wrap((void *)CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8)));
	free(s);
}
// CGRect return: four floats through the hidden pointer on i386
static void t_CGDisplayBounds(uint32_t *args, struct hres *r)
{
	CGRect b = CGDisplayBounds(A(1));
	float *g = G2H(A(0));
	g[0] = (float)b.origin.x; g[1] = (float)b.origin.y; g[2] = (float)b.size.width; g[3] = (float)b.size.height;
	r->rax = A(0);
	r->flags |= F_POP4;
}
static CFArrayRef w_CFNetworkCopyProxiesForURL(CFURLRef u, CFDictionaryRef s) { return CFNetworkCopyProxiesForURL(u, s); }
static CFArrayRef w_CFNetworkCopyProxiesForAutoConfigurationScript(CFStringRef s, CFURLRef u, uint32_t err)
{
	if (err) *(uint32_t *)G2H(err) = 0;
	return CFNetworkCopyProxiesForAutoConfigurationScript(s, u, NULL);
}
#define KEY(sym) static void init_##sym(g32 a) { *(uint32_t *)G2H(a) = hobj_wrap((void *)sym); }
KEY(kCFProxyAutoConfigurationURLKey) KEY(kCFProxyHostNameKey) KEY(kCFProxyPasswordKey)
KEY(kCFProxyPortNumberKey) KEY(kCFProxyTypeAutoConfigurationURL) KEY(kCFProxyTypeHTTP)
KEY(kCFProxyTypeKey) KEY(kCFProxyTypeNone) KEY(kCFProxyUsernameKey)
#define DKEY(sym) D("_" #sym, 4, init_##sym)

static int w_CGLSetCurrentContext(CGLContextObj c) { if (c) gl_note_context(c); return CGLSetCurrentContext(c); }

static struct hfn apple[] = {
	// CoreFoundation
	G("_CFArrayGetCount", w_CFArrayGetCount, "i:o"),
	G("_CFArrayGetValueAtIndex", w_CFArrayGetValueAtIndex, "o:oi"),
	G("_CFBooleanGetValue", w_CFBooleanGetValue, "i:o"),
	R("_CFDataGetBytePtr", t_CFDataGetBytePtr),
	G("_CFDataGetLength", w_CFDataGetLength, "i:o"),
	G("_CFDictionaryGetValue", CFDictionaryGetValue, "o:oo"),
	R("_CFNumberGetValue", t_CFNumberGetValue), R("_CFNumberCreate", t_CFNumberCreate),
	G("_CFRelease", CFRelease, "v:o"), G("_CFRetain", CFRetain, "o:o"),
	G("_CFStringCreateWithCString", CFStringCreateWithCString, "o:opu"),
	G("_CFStringGetSystemEncoding", CFStringGetSystemEncoding, "u:"),
	G("_CFStringGetLength", w_CFStringGetLength, "i:o"),
	G("_CFStringGetCString", w_CFStringGetCString, "i:opiu"),
	G("_CFURLCreateWithFileSystemPath", CFURLCreateWithFileSystemPath, "o:ooii"),
	R("_CFUserNotificationDisplayAlert", t_CFUserNotificationDisplayAlert),
	D("_kCFAllocatorDefault", 4, init_zero),
	D("_kCFTypeDictionaryKeyCallBacks", 32, init_dkey), D("_kCFTypeDictionaryValueCallBacks", 32, init_dval),
	D("_kCFTypeArrayCallBacks", 32, init_arr), D("_kCFTypeSetCallBacks", 32, init_set),
	R("_CFSetCreateMutable", t_CFSetCreateMutable),
	G("_CFSetAddValue", CFSetAddValue, "v:oo"), G("_CFSetContainsValue", CFSetContainsValue, "b:oo"), D("_kCFCopyStringDictionaryKeyCallBacks", 32, init_cskey),
	D("_kCFBooleanTrue", 4, init_true), D("_kCFBooleanFalse", 4, init_false), D("_kCFNull", 4, init_null),
	R("_CFDictionaryCreateMutable", t_CFDictionaryCreateMutable), R("_CFArrayCreateMutable", t_CFArrayCreateMutable),
	R("_CFArrayCreate", t_CFArrayCreate), R("_CFDictionaryCreate", t_CFDictionaryCreate),
	R("_CFArraySortValues", t_CFArraySortValues), R("_CFArrayReplaceValues", t_CFArrayReplaceValues),
	G("_CFDictionarySetValue", CFDictionarySetValue, "v:ooo"), G("_CFDictionaryAddValue", CFDictionaryAddValue, "v:ooo"),
	G("_CFDictionaryRemoveValue", CFDictionaryRemoveValue, "v:oo"),
	G("_CFDictionaryGetCount", w_CFDictionaryGetCount, "i:o"),
	G("_CFDictionaryContainsKey", w_CFDictionaryContainsKey, "i:oo"),
	G("_CFArrayAppendValue", CFArrayAppendValue, "v:oo"),
	G("_CFStringCompare", w_CFStringCompare, "i:oou"),
	G("_CFCharacterSetGetPredefined", w_CFCharacterSetGetPredefined, "o:i"),
	G("_CFCharacterSetIsCharacterMember", w_CFCharacterSetIsCharacterMember, "i:ou"),
	G("_CFCharacterSetIsLongCharacterMember", w_CFCharacterSetIsLongCharacterMember, "i:ou"),
	G("_CFDataCreate", w_CFDataCreate, "o:opi"),
	R("_CFTreeApplyFunctionToChildren", t_CFTreeApplyFunctionToChildren),
	R("_CFDictionaryGetKeysAndValues", t_CFDictionaryGetKeysAndValues),
	R("_CFDictionaryApplyFunction", t_CFDictionaryApplyFunction), R("_CFSetApplyFunction", t_CFSetApplyFunction),
	G("_CFDictionaryGetCountOfKey", CFDictionaryGetCountOfKey, "i:oo"),
	R("_CFXMLNodeGetInfoPtr", t_CFXMLNodeGetInfoPtr), R("_CFXMLNodeCreate", t_CFXMLNodeCreate),
	R("_CFStringFindWithOptions", t_CFStringFindWithOptions),
	R("_CFStringFind", t_CFStringFind), R("_CFStringGetBytes", t_CFStringGetBytes),
	G("_CFStringCreateWithBytes", w_CFStringCreateWithBytes, "o:opiuu"),
	G("_CFStringCreateWithCharacters", w_CFStringCreateWithCharacters, "o:opi"),
	G("_CFStringGetCharacters", w_CFStringGetCharacters, "v:oiip"),
	G("_CFStringCreateMutable", w_CFStringCreateMutable, "o:oi"),
	G("_CFStringAppend", CFStringAppend, "v:oo"),
	G("_CFStringAppendCString", CFStringAppendCString, "v:opu"),
	G("_CFStringCreateCopy", CFStringCreateCopy, "o:oo"),
	G("_CFStringGetCStringPtr", CFStringGetCStringPtr, "S:ou"),
	G("_CFStringGetMaximumSizeForEncoding", w_CFStringGetMaximumSizeForEncoding, "i:iu"),
	G("_CFStringGetIntValue", w_CFStringGetIntValue, "i:o"),
	G("_CFStringGetDoubleValue", CFStringGetDoubleValue, "d:o"),
	G("_CFStringLowercase", CFStringLowercase, "v:oo"), G("_CFStringUppercase", CFStringUppercase, "v:oo"),
	G("_CFCopyDescription", CFCopyDescription, "o:o"), G("_CFShow", CFShow, "v:o"),
	G("_CFBundleGetMainBundle", guest_main_cfbundle, "o:"),
	G("_CFBundleGetBundleWithIdentifier", CFBundleGetBundleWithIdentifier, "o:o"),
	G("_CFBundleGetIdentifier", CFBundleGetIdentifier, "o:o"),
	G("_CFBundleCopyResourcesDirectoryURL", CFBundleCopyResourcesDirectoryURL, "o:o"),
	G("_CFBundleCopyBundleURL", CFBundleCopyBundleURL, "o:o"),
	G("_CFBundleGetValueForInfoDictionaryKey", CFBundleGetValueForInfoDictionaryKey, "o:oo"),
	G("_CFURLGetFileSystemRepresentation", w_CFURLGetFileSystemRepresentation, "i:oupi"),
	G("_CFURLCopyFileSystemPath", CFURLCopyFileSystemPath, "o:oi"),
	G("_CFPreferencesCopyAppValue", CFPreferencesCopyAppValue, "o:oo"),
	G("_CFPreferencesSetAppValue", CFPreferencesSetAppValue, "v:ooo"),
	G("_CFPreferencesAppSynchronize", w_CFPreferencesAppSynchronize, "i:o"),
	G("_CFLocaleCopyCurrent", CFLocaleCopyCurrent, "o:"), G("_CFLocaleGetIdentifier", CFLocaleGetIdentifier, "o:o"),
	G("_CFLocaleCopyPreferredLanguages", CFLocaleCopyPreferredLanguages, "o:"),
	G("_CFAbsoluteTimeGetCurrent", CFAbsoluteTimeGetCurrent, "d:"),
	G("_CFRunLoopGetCurrent", CFRunLoopGetCurrent, "o:"), G("_CFRunLoopGetMain", CFRunLoopGetMain, "o:"),
	G("_CFRunLoopRunInMode", w_CFRunLoopRunInMode, "i:odu"),
	G("_CFUUIDCreate", CFUUIDCreate, "o:o"), G("_CFUUIDCreateString", CFUUIDCreateString, "o:oo"),
	G("_CFEqual", w_CFEqual, "i:oo"),
	R("_CFStringCreateWithFormat", t_CFStringCreateWithFormat),
	G("_CFURLCreateWithBytes", w_CFURLCreateWithBytes, "o:opiuo"),
	R("_CGDisplayBounds", t_CGDisplayBounds),
	R("_CFArrayApplyFunction", t_CFArrayApplyFunction),
	R("_CFUUIDGetConstantUUIDWithBytes", t_CFUUIDGetConstantUUIDWithBytes),
	R("_CFUUIDGetUUIDBytes", t_CFUUIDGetUUIDBytes),
	G("_CFGetTypeID", w_CFGetTypeID, "u:o"), G("_CFArrayGetTypeID", w_CFArrayGetTypeID, "u:"),
	G("_CFDictionaryGetTypeID", w_CFDictionaryGetTypeID, "u:"), G("_CFStringGetTypeID", w_CFStringGetTypeID, "u:"),
	G("_CFNumberGetTypeID", w_CFNumberGetTypeID, "u:"), G("_CFDataGetTypeID", w_CFDataGetTypeID, "u:"),
	G("_IOMasterPort", IOMasterPort, "i:up"),
	R("_IORegistryEntryCreateCFProperties", t_IORegistryEntryCreateCFProperties),
	R("_IOCreatePlugInInterfaceForService", t_io_unsupported),
	R("_FFIsForceFeedback", t_ff_none), R("_FFCreateDevice", t_ff_none),
	R("_FFReleaseDevice", t_ff_none), R("_FFDeviceEscape", t_ff_none),
	R("_GetGlobalMouse", t_GetGlobalMouse),
	G("_CGGetActiveDisplayList", CGGetActiveDisplayList, "i:upp"),
	G("_SCDynamicStoreCopyProxies", SCDynamicStoreCopyProxies, "o:o"),
	G("_CFNetworkCopyProxiesForURL", w_CFNetworkCopyProxiesForURL, "o:oo"),
	G("_CFNetworkCopyProxiesForAutoConfigurationScript", w_CFNetworkCopyProxiesForAutoConfigurationScript, "o:oop"),
	DKEY(kCFProxyAutoConfigurationURLKey), DKEY(kCFProxyHostNameKey), DKEY(kCFProxyPasswordKey),
	DKEY(kCFProxyPortNumberKey), DKEY(kCFProxyTypeAutoConfigurationURL), DKEY(kCFProxyTypeHTTP),
	DKEY(kCFProxyTypeKey), DKEY(kCFProxyTypeNone), DKEY(kCFProxyUsernameKey),
	// CoreGraphics
	G("_CGGetLastMouseDelta", CGGetLastMouseDelta, "v:pp"),
	R("_CGDisplayAvailableModes", t_CGDisplayAvailableModes),
	R("_CGDisplayCurrentMode", t_CGDisplayCurrentMode),
	G("_CGDisplayCopyDisplayMode", CGDisplayCopyDisplayMode, "o:u"),
	G("_CGDisplayCopyAllDisplayModes", CGDisplayCopyAllDisplayModes, "o:uo"),
	G("_CGDisplayModeGetWidth", w_CGDisplayModeGetWidth, "u:o"),
	G("_CGDisplayModeGetHeight", w_CGDisplayModeGetHeight, "u:o"),
	G("_CGDisplayModeGetRefreshRate", CGDisplayModeGetRefreshRate, "d:o"),
	G("_CGDisplayModeGetIODisplayModeID", CGDisplayModeGetIODisplayModeID, "i:o"),
	G("_CGDisplayModeRelease", CGDisplayModeRelease, "v:o"),
	G("_CGDisplayModeRetain", CGDisplayModeRetain, "o:o"),
	G("_CGDisplayHideCursor", CGDisplayHideCursor, "i:u"),
	G("_CGDisplayShowCursor", CGDisplayShowCursor, "i:u"),
	G("_CGCursorIsVisible", w_CGCursorIsVisible, "i:"),
	G("_CGWarpMouseCursorPosition", w_CGWarpMouseCursorPosition, "i:ff"),
	G("_CGAssociateMouseAndMouseCursorPosition", w_CGAssociateMouseAndMouseCursorPosition, "i:i"),
	G("_CGWindowLevelForKey", CGWindowLevelForKey, "i:i"),
	G("_CGDisplayIDToOpenGLDisplayMask", CGDisplayIDToOpenGLDisplayMask, "u:u"),
	G("_CGOpenGLDisplayMaskToDisplayID", CGOpenGLDisplayMaskToDisplayID, "u:u"),
	G("_CGDisplayIsActive", w_CGDisplayIsActive, "i:u"),
	G("_CGDisplayPixelsHigh", w_CGDisplayPixelsHigh, "u:u"),
	G("_CGDisplayPixelsWide", w_CGDisplayPixelsWide, "u:u"),
	G("_CGDisplayRegisterReconfigurationCallback", w_CGDisplayRegisterReconfigurationCallback, "i:uu"),
	G("_CGDisplayRemoveReconfigurationCallback", w_CGDisplayRemoveReconfigurationCallback, "i:uu"),
	G("_CGMainDisplayID", CGMainDisplayID, "u:"),
	G("_CGDisplayIOServicePort", CGDisplayIOServicePort, "u:u"),
	G("_CGSetDisplayTransferByTable", CGSetDisplayTransferByTable, "i:uuppp"),
	G("_CGImageSourceCreateWithURL", CGImageSourceCreateWithURL, "o:oo"),
	G("_CGImageSourceCreateImageAtIndex", CGImageSourceCreateImageAtIndex, "o:oio"),
	// IOKit (io_object_t are 32-bit Mach port names on both sides)
	D("_kIOMasterPortDefault", 4, init_zero),
	G("_IOServiceMatching", IOServiceMatching, "o:p"),
	G("_IOServiceGetMatchingServices", IOServiceGetMatchingServices, "i:uop"),
	G("_IOIteratorNext", IOIteratorNext, "u:u"),
	G("_IOObjectRelease", IOObjectRelease, "i:u"),
	G("_IORegistryEntryCreateCFProperty", IORegistryEntryCreateCFProperty, "o:uoou"),
	G("_IORegistryEntrySearchCFProperty", IORegistryEntrySearchCFProperty, "o:upoou"),
	G("_IORegistryEntryGetParentEntry", IORegistryEntryGetParentEntry, "i:upp"),
	G("_IORegistryEntryGetName", IORegistryEntryGetName, "i:up"), G("_IORegistryEntryFromPath", IORegistryEntryFromPath, "u:up"),
	G("_IORegistryEntryCreateIterator", IORegistryEntryCreateIterator, "i:upup"), G("_IOObjectConformsTo", IOObjectConformsTo, "i:up"),
	G("_IOServiceGetMatchingService", IOServiceGetMatchingService, "u:uo"), G("_IOServiceNameMatching", IOServiceNameMatching, "o:p"),
	G("_IOBSDNameMatching", IOBSDNameMatching, "o:uup"),
	// Carbon
	G("_Gestalt", w_Gestalt, "i:up"), G("_CSCopyUserName", w_CSCopyUserName, "o:i"),
	R("_UCConvertCFAbsoluteTimeToLongDateTime", t_UCConvertCFAbsoluteTimeToLongDateTime),
	R("_UCConvertLongDateTimeToCFAbsoluteTime", t_UCConvertLongDateTimeToCFAbsoluteTime),
	R("_UCConvertSecondsToCFAbsoluteTime", t_UCConvertSecondsToCFAbsoluteTime),
	R("_CFAbsoluteTimeGetGregorianDate", t_CFAbsoluteTimeGetGregorianDate), R("_CFGregorianDateGetAbsoluteTime", t_CFGregorianDateGetAbsoluteTime),
	G("_GetCurrentEventButtonState", w_GetCurrentEventButtonState, "u:"),
	G("_GetCurrentKeyModifiers", GetCurrentKeyModifiers, "u:"),
	G("_SetFrontProcess", w_SetFrontProcess, "i:p"),
	G("_TransformProcessType", w_TransformProcessType, "i:pu"),
	G("_CPSEnableForegroundOperation", w_CPSEnableForegroundOperation, "i:p"),
	G("_CPSSetFrontProcess", w_CPSSetFrontProcess, "i:p"),
	G("_SetSystemUIMode", w_SetSystemUIMode, "i:uu"),
	// CGL
	R("_CGLChoosePixelFormat", t_CGLChoosePixelFormat),
	R("_CGLCreateContext", t_CGLCreateContext),
	R("_CGLQueryRendererInfo", t_CGLQueryRendererInfo),
	G("_CGLDestroyContext", CGLDestroyContext, "i:o"),
	G("_CGLDestroyPixelFormat", CGLDestroyPixelFormat, "i:o"),
	G("_CGLDestroyRendererInfo", CGLDestroyRendererInfo, "i:o"),
	G("_CGLSetCurrentContext", w_CGLSetCurrentContext, "i:o"),
	G("_CGLGetCurrentContext", CGLGetCurrentContext, "o:"),
	G("_CGLEnable", CGLEnable, "i:ou"),
	G("_CGLDisable", CGLDisable, "i:ou"),
	G("_CGLSetParameter", CGLSetParameter, "i:oup"),
	G("_CGLGetParameter", CGLGetParameter, "i:oup"),
	G("_CGLDescribeRenderer", CGLDescribeRenderer, "i:oiup"),
	G("_CGLErrorString", CGLErrorString, "S:i"),
	G("_CGLFlushDrawable", w_CGLFlushDrawable, "i:o"),
	G("_CGLClearDrawable", CGLClearDrawable, "i:o"),
	G("_CGLGetShareGroup", CGLGetShareGroup, "o:o"),
	G("_CGLLockContext", CGLLockContext, "i:o"),
	G("_CGLUnlockContext", CGLUnlockContext, "i:o"),
};

void thunks_apple_init(void) { REGISTER(apple); }
