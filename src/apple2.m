// More of CoreFoundation, CoreGraphics, CoreVideo, IOKit, Carbon and AppKit:
// what SDL2 (GoldSrc's window and input layer) and the GoldSrc engine call.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreVideo/CoreVideo.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <IOKit/graphics/IOGraphicsLib.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <mach/mach.h>
#import <Security/Security.h>
#include <stdatomic.h>
#include "thunks.h"
#include "metal_present.h"

#define U32(a) (*(uint32_t *)G2H(a))
static float F32(uint32_t w) { float f; memcpy(&f, &w, 4); return f; }

// ---- CoreFoundation -----------------------------------------------------------
// A function found by name in a system bundle is 64-bit code the program
// cannot call. It gets the bridge for that function, if there is one and
// the bundle really has the function. (From the DiRT 3 launcher by PipeKnight.)
static g32 w_CFBundleGetFunctionPointerForName(CFBundleRef bundle, CFStringRef function)
{
	char symbol[512] = "_";
	if (!bundle || !function || !CFStringGetCString(function, symbol + 1, sizeof symbol - 1, kCFStringEncodingUTF8))
		return 0;
	g32 thunk = host_lookup(symbol);
	if (thunk && CFBundleGetFunctionPointerForName(bundle, function))
		return thunk;
	LOG("CFBundle: no guest-callable function %s\n", symbol + 1);
	return 0;
}

// CFAllocatorCreate: CoreFoundation gets host callbacks that call the
// program's own. The program's context is copied, since CoreFoundation
// keeps using it after the call returns. (From the DiRT 3 launcher by
// PipeKnight.)
struct allocator32 {
	uint32_t version;
	g32 info, retain, release, description, allocate, reallocate, deallocate, preferred;
};

struct allocator_bridge {
	struct allocator32 guest;
	atomic_uint references;
};

static const void *retain_allocator_info(const void *info)
{
	struct allocator_bridge *bridge = (void *)info;
	if (bridge->guest.retain)
		bridge->guest.info = (g32)gcall(bridge->guest.retain, 1, bridge->guest.info);
	atomic_fetch_add_explicit(&bridge->references, 1, memory_order_relaxed);
	return bridge;
}

static void drop_allocator_bridge(struct allocator_bridge *bridge)
{
	if (atomic_fetch_sub_explicit(&bridge->references, 1, memory_order_acq_rel) == 1)
		free(bridge);
}

static void release_allocator_info(const void *info)
{
	struct allocator_bridge *bridge = (void *)info;
	if (bridge->guest.release)
		gcall(bridge->guest.release, 1, bridge->guest.info);
	drop_allocator_bridge(bridge);
}

static CFStringRef describe_allocator_info(const void *info)
{
	const struct allocator_bridge *bridge = info;
	return hobj_unwrap((g32)gcall(bridge->guest.description, 1, bridge->guest.info));
}

static void *allocate_with_guest(CFIndex size, CFOptionFlags hint, void *info)
{
	const struct allocator_bridge *bridge = info;
	if (size < 0 || size > INT32_MAX) return NULL;
	g32 p = (g32)gcall(bridge->guest.allocate, 3, (uint32_t)size, (uint32_t)hint, bridge->guest.info);
	return p ? G2H(p) : NULL;
}

static void *reallocate_with_guest(void *ptr, CFIndex size, CFOptionFlags hint, void *info)
{
	const struct allocator_bridge *bridge = info;
	if ((uintptr_t)ptr >= LOW_END || size < 0 || size > INT32_MAX) return NULL;
	g32 p = (g32)gcall(bridge->guest.reallocate, 4, H2G(ptr), (uint32_t)size,
		(uint32_t)hint, bridge->guest.info);
	return p ? G2H(p) : NULL;
}

static void deallocate_with_guest(void *ptr, void *info)
{
	const struct allocator_bridge *bridge = info;
	if ((uintptr_t)ptr >= LOW_END) die("CFAllocator: pointer outside guest address space");
	gcall(bridge->guest.deallocate, 2, H2G(ptr), bridge->guest.info);
}

static CFIndex preferred_guest_size(CFIndex size, CFOptionFlags hint, void *info)
{
	const struct allocator_bridge *bridge = info;
	if (size < 0 || size > INT32_MAX) return size;
	return (int32_t)gcall(bridge->guest.preferred, 3, (uint32_t)size,
		(uint32_t)hint, bridge->guest.info);
}

static void t_CFAllocatorCreate(uint32_t *args, struct hres *r)
{
	const struct allocator32 *guest = A(1) ? G2H(A(1)) : NULL;
	if (!guest || guest->version != 0 || !guest->allocate) { RET(0); return; }
	struct allocator_bridge *bridge = malloc(sizeof *bridge);
	if (!bridge) { RET(0); return; }
	bridge->guest = *guest;
	atomic_init(&bridge->references, 1);
	CFAllocatorContext host = {
		.version = 0,
		.info = bridge,
		.retain = retain_allocator_info,
		.release = release_allocator_info,
		.copyDescription = guest->description ? describe_allocator_info : NULL,
		.allocate = allocate_with_guest,
		.reallocate = guest->reallocate ? reallocate_with_guest : NULL,
		.deallocate = guest->deallocate ? deallocate_with_guest : NULL,
		.preferredSize = guest->preferred ? preferred_guest_size : NULL,
	};
	CFAllocatorRef allocator = CFAllocatorCreate(hobj_unwrap(A(0)), &host);
	drop_allocator_bridge(bridge);
	RET(hobj_wrap((void *)allocator));
}

// Memory asked of an allocator directly must be below 4 GB. An allocator the
// program made already hands out its own memory; for the system ones, whose
// memory the program could not address, the guest heap stands in.
static int allocator_is_guest(CFAllocatorRef a)
{
	if (!a) a = CFAllocatorGetDefault();
	CFAllocatorContext c;
	CFAllocatorGetContext(a, &c);
	return c.allocate == allocate_with_guest;
}

static g32 w_CFAllocatorAllocate(CFAllocatorRef a, int32_t size, uint32_t hint)
{
	if (size <= 0) return 0;
	if (!allocator_is_guest(a)) return gmalloc((uint32_t)size);
	void *p = CFAllocatorAllocate(a, size, hint);
	return p ? H2G(p) : 0;
}

static g32 w_CFAllocatorReallocate(CFAllocatorRef a, g32 ptr, int32_t size, uint32_t hint)
{
	if (!allocator_is_guest(a)) {
		// CFAllocatorReallocate: no pointer allocates, no size frees
		if (ptr && size <= 0) { gfree(ptr); return 0; }
		if (size <= 0) return 0;
		return ptr ? grealloc(ptr, (uint32_t)size) : gmalloc((uint32_t)size);
	}
	void *p = CFAllocatorReallocate(a, ptr ? G2H(ptr) : NULL, size, hint);
	return p ? H2G(p) : 0;
}

static void w_CFAllocatorDeallocate(CFAllocatorRef a, g32 ptr)
{
	if (!ptr) return;
	if (!allocator_is_guest(a)) gfree(ptr);
	else CFAllocatorDeallocate(a, G2H(ptr));
}

static void t_CFDictionaryGetValueIfPresent(uint32_t *args, struct hres *r)
{
	const void *v = NULL;
	Boolean ok = CFDictionaryGetValueIfPresent(hobj_unwrap(A(0)), hobj_unwrap(A(1)), &v);
	if (A(2)) U32(A(2)) = ok ? hobj_wrap((void *)v) : 0;
	RET(ok);
}
static void t_CFPropertyListCreateFromXMLData(uint32_t *args, struct hres *r)
{
	CFStringRef err = NULL;
	CFPropertyListRef p = CFPropertyListCreateFromXMLData(NULL, hobj_unwrap(A(1)), A(2), &err);
	if (A(3)) U32(A(3)) = err ? hobj_wrap((void *)err) : 0;
	RET(hobj_wrap((void *)p));
}
static void t_CFSetGetValues(uint32_t *args, struct hres *r)
{
	(void)r;
	CFSetRef s = hobj_unwrap(A(0));
	CFIndex n = CFSetGetCount(s);
	const void **v = malloc(sizeof *v * (size_t)(n ? n : 1));
	CFSetGetValues(s, v);
	for (CFIndex i = 0; i < n; i++) ((g32 *)G2H(A(1)))[i] = hobj_wrap((void *)v[i]);
	free(v);
}
static void t_CFURLCreateDataAndPropertiesFromResource(uint32_t *args, struct hres *r)
{
	CFDataRef d = NULL;
	CFDictionaryRef props = NULL;
	SInt32 err = 0;
	Boolean ok = CFURLCreateDataAndPropertiesFromResource(NULL, hobj_unwrap(A(1)), A(2) ? &d : NULL,
							      A(3) ? &props : NULL, hobj_unwrap(A(4)), &err);
	if (A(2)) U32(A(2)) = hobj_wrap((void *)d);
	if (A(3)) U32(A(3)) = hobj_wrap((void *)props);
	if (A(5)) U32(A(5)) = (uint32_t)err;
	RET(ok);
}

// run loop sources with a guest perform callback
// i386 context: version info retain release copyDescription equal hash schedule cancel perform
struct gsource { g32 perform, info; };
static void source_perform(void *p) { struct gsource *s = p; gcall(s->perform, 1, s->info); }
static void t_CFRunLoopSourceCreate(uint32_t *args, struct hres *r)
{
	g32 c = A(2);
	if (U32(c)) die("CFRunLoopSourceCreate: version %u sources are not bridged", U32(c));
	struct gsource *s = malloc(sizeof *s);
	s->perform = U32(c + 36);
	s->info = U32(c + 4);
	CFRunLoopSourceContext hc = { .info = s, .perform = source_perform };
	RET(hobj_wrap(CFRunLoopSourceCreate(NULL, (CFIndex)(int32_t)A(1), &hc)));
}
// old SDL adds the (absent) notification port's source without checking it
static void t_CFRunLoopAddSource(uint32_t *args, struct hres *r)
{
	(void)r;
	if (A(1)) CFRunLoopAddSource(hobj_unwrap(A(0)), hobj_unwrap(A(1)), hobj_unwrap(A(2)));
}
static void silent_port(CFMachPortRef p, void *m, CFIndex n, void *i) { (void)p; (void)m; (void)n; (void)i; }
static void t_CGEventTapCreate(uint32_t *args, struct hres *r)
{
	(void)args;
	RET(getenv("MAC32_FAKE_EVENT_TAP") ? hobj_wrap(CFMachPortCreate(NULL, silent_port, NULL, NULL)) : 0);
}
static CFRunLoopSourceRef w_CFMachPortCreateRunLoopSource(void *a, CFMachPortRef p, int order) { (void)a; return CFMachPortCreateRunLoopSource(NULL, p, order); }
static void init_rlmode(g32 a) { U32(a) = hobj_wrap((void *)kCFRunLoopDefaultMode); }
static void init_rlcommon(g32 a) { U32(a) = hobj_wrap((void *)kCFRunLoopCommonModes); }

// ---- CoreGraphics displays --------------------------------------------------------
// Display capture and fades would take the user's screens over (and leave them
// black if the game died); the game gets a borderless window instead.
static void t_ok(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static void t_fade_reserve(uint32_t *args, struct hres *r) { if (A(1)) U32(A(1)) = 1; RET(0); }
static int w_CGDisplayIsMain(uint32_t d) { return CGDisplayIsMain(d); }
static uint32_t w_CGDisplayModeGetIOFlags(CGDisplayModeRef m) { return CGDisplayModeGetIOFlags(m); }
static int w_CGDisplayModeIsUsableForDesktopGUI(CGDisplayModeRef m) { return CGDisplayModeIsUsableForDesktopGUI(m); }
static CFStringRef w_CGDisplayModeCopyPixelEncoding(CGDisplayModeRef m)
{
	(void)m;
	return CFStringCreateCopy(NULL, CFSTR(IO32BitDirectPixels));	// what every mode reported on 32-bit macOS
}
static void t_CGDisplayMoveCursorToPoint(uint32_t *args, struct hres *r)
{
	double x = F32(A(1)), y = F32(A(2));
	if (m32_fs_is_active() && m32_fs_unmap_cg_point(&x, &y, 0)) {
		CGError e = CGWarpMouseCursorPosition(CGPointMake(x, y));
		CGAssociateMouseAndMouseCursorPosition(true);
		RET(e);
		return;
	}
	CGError e = CGDisplayMoveCursorToPoint(A(0), CGPointMake(x, y));
	if (m32_telltale_mode)
		CGAssociateMouseAndMouseCursorPosition(true);
	RET(e);
}
static void t_CGDisplayScreenSize(uint32_t *args, struct hres *r)
{
	CGSize s = CGDisplayScreenSize(A(0));
	float f[2] = { (float)s.width, (float)s.height };
	memcpy(&r->rax, f, 8);
}
static void t_CGRectIntersection(uint32_t *args, struct hres *r)
{
	CGRect a = CGRectMake(F32(A(1)), F32(A(2)), F32(A(3)), F32(A(4)));
	CGRect b = CGRectMake(F32(A(5)), F32(A(6)), F32(A(7)), F32(A(8)));
	CGRect c = CGRectIntersection(a, b);
	float *g = G2H(A(0));
	g[0] = (float)c.origin.x; g[1] = (float)c.origin.y; g[2] = (float)c.size.width; g[3] = (float)c.size.height;
	if (CGRectIsNull(c)) { g[0] = g[1] = INFINITY; g[2] = g[3] = 0; }
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void t_CGRectIsNull(uint32_t *args, struct hres *r)
{
	RET(CGRectIsNull(CGRectMake(F32(A(0)), F32(A(1)), F32(A(2)), F32(A(3)))));
}
static void init_dupmodes(g32 a) { U32(a) = hobj_wrap((void *)kCGDisplayShowDuplicateLowResolutionModes); }
static uint32_t w_CGDisplayModeGetPixelWidth(CGDisplayModeRef m) { return (uint32_t)CGDisplayModeGetPixelWidth(m); }
static uint32_t w_CGDisplayModeGetPixelHeight(CGDisplayModeRef m) { return (uint32_t)CGDisplayModeGetPixelHeight(m); }
static int w_CGShieldingWindowLevel(void) { return CGShieldingWindowLevel(); }
static void init_utfileurl(g32 a) { U32(a) = hobj_wrap((void *)kUTTypeFileURL); }
static void init_black(g32 a) { U32(a) = hobj_wrap((void *)kCGColorBlack); }
static CGColorRef w_CGColorGetConstantColor(CFStringRef n) { return CGColorGetConstantColor(n); }

// private WindowServer calls SDL uses to keep Cmd-Tab working in fullscreen
extern uint32_t _CGSDefaultConnection(void);
extern int CGSSetGlobalHotKeyOperatingMode(uint32_t conn, int mode);
static uint32_t w_CGSDefaultConnection(void) { return _CGSDefaultConnection(); }
static int w_CGSSetGlobalHotKeyOperatingMode(uint32_t c, int m) { return CGSSetGlobalHotKeyOperatingMode(c, m); }

// ---- CoreVideo ----------------------------------------------------------------------
static void t_CVDisplayLinkCreateWithCGDisplay(uint32_t *args, struct hres *r)
{
	CVDisplayLinkRef l = NULL;
	CVReturn rc = CVDisplayLinkCreateWithCGDisplay(A(0), &l);
	U32(A(1)) = hobj_wrap(l);
	RET(rc);
}
static void t_CVDisplayLinkGetNominalOutputVideoRefreshPeriod(uint32_t *args, struct hres *r)
{
	CVTime t = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(hobj_unwrap(A(1)));
	uint8_t *g = G2H(A(0));	// int64 timeValue, int32 timeScale, int32 flags
	memcpy(g, &t.timeValue, 8);
	memcpy(g + 8, &t.timeScale, 4);
	memcpy(g + 12, &t.flags, 4);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static void w_CVDisplayLinkRelease(CVDisplayLinkRef l) { CVDisplayLinkRelease(l); }

// ---- IOKit -----------------------------------------------------------------------------
// HID: a real manager that never reports devices, so SDL sees no game
// controllers (their callbacks are not bridged yet) and asks for no permission.
static IOHIDManagerRef w_IOHIDManagerCreate(void *alloc, uint32_t opts) { (void)alloc; return IOHIDManagerCreate(NULL, opts); }
static void w_IOHIDManagerSetDeviceMatchingMultiple(IOHIDManagerRef m, CFArrayRef a) { IOHIDManagerSetDeviceMatchingMultiple(m, a); }
static void t_nothing(uint32_t *args, struct hres *r) { (void)args; (void)r; }
static void t_zero(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static void t_IOServiceAddMatchingNotification(uint32_t *args, struct hres *r)
{
	if (A(4)) U32(A(4)) = 0;
	RET(kIOReturnUnsupported);
}
static void t_IOServiceAddInterestNotification(uint32_t *args, struct hres *r)
{
	if (A(5)) U32(A(5)) = 0;	// (port, service, type, callback, refcon, *notification)
	RET(kIOReturnUnsupported);
}
// mac32 hands out no notification ports, but SDL 1.2 adds the port's run-loop
// source and then CFReleases it whether or not registration worked: give it
// a fresh source that never fires (its release then balances).
static void quiet_perform(void *info) { (void)info; }
static void t_IONotificationPortGetRunLoopSource(uint32_t *args, struct hres *r)
{
	(void)args;
	CFRunLoopSourceContext c = { .perform = quiet_perform };
	RET(hobj_wrap((void *)CFRunLoopSourceCreate(NULL, 0, &c)));
}
static uint32_t w_IONotificationPortGetMachPort(IONotificationPortRef p) { return IONotificationPortGetMachPort(p); }
static int w_IOIteratorIsValid(uint32_t i) { return IOIteratorIsValid(i); }
static int w_IOObjectIsEqualTo(uint32_t a, uint32_t b) { return IOObjectIsEqualTo(a, b); }
static int w_IOObjectRetain(uint32_t o) { return IOObjectRetain(o); }
static CFDictionaryRef w_IODisplayCreateInfoDictionary(uint32_t s, uint32_t o) { return IODisplayCreateInfoDictionary(s, o); }
static void t_IOPMAssertionCreateWithDescription(uint32_t *args, struct hres *r)
{
	double timeout;
	memcpy(&timeout, &args[5], 8);
	IOPMAssertionID id = 0;
	IOReturn rc = IOPMAssertionCreateWithDescription(hobj_unwrap(A(0)), hobj_unwrap(A(1)), hobj_unwrap(A(2)),
							  hobj_unwrap(A(3)), hobj_unwrap(A(4)), timeout, hobj_unwrap(A(7)), &id);
	if (A(8)) U32(A(8)) = id;	// (type, name, details, reason, bundle, double timeout, timeoutAction, *id)
	RET(rc);
}
static int w_IOPMAssertionRelease(uint32_t id) { return IOPMAssertionRelease(id); }

// ---- keyboard layout ---------------------------------------------------------------------
// Text Input Sources must be asked on the main thread (on macOS 26 a call from
// another thread stops the process with SIGILL); the game asks from its own.
static void *tis_main(void *(^f)(void))
{
	if ([NSThread isMainThread]) return f();
	__block void *v;
	dispatch_sync(dispatch_get_main_queue(), ^{ v = f(); });
	return v;
}
static TISInputSourceRef w_TISCopyCurrentKeyboardLayoutInputSource(void) { return tis_main(^{ return (void *)TISCopyCurrentKeyboardLayoutInputSource(); }); }
static void *w_TISGetInputSourceProperty(TISInputSourceRef s, CFStringRef k) { return tis_main(^{ return TISGetInputSourceProperty(s, k); }); }
static void init_uchr(g32 a) { U32(a) = hobj_wrap((void *)kTISPropertyUnicodeKeyLayoutData); }
static void init_ascii_capable(g32 a) { U32(a) = hobj_wrap((void *)kTISPropertyInputSourceIsASCIICapable); }
static void init_source_changed(g32 a) { U32(a) = hobj_wrap((void *)kTISNotifySelectedKeyboardInputSourceChanged); }
static TISInputSourceRef w_TISCopyCurrentKeyboardInputSource(void) { return tis_main(^{ return (void *)TISCopyCurrentKeyboardInputSource(); }); }
static TISInputSourceRef w_TISCopyCurrentASCIICapableKeyboardInputSource(void)
{
	return tis_main(^{ return (void *)TISCopyCurrentASCIICapableKeyboardInputSource(); });
}
static TISInputSourceRef w_TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void)
{
	return tis_main(^{ return (void *)TISCopyCurrentASCIICapableKeyboardLayoutInputSource(); });
}
static OSStatus w_TISSelectInputSource(TISInputSourceRef source)
{
	return (OSStatus)(intptr_t)tis_main(^{ return (void *)(intptr_t)TISSelectInputSource(source); });
}
static void t_UCKeyTranslate(uint32_t *args, struct hres *r)
{
	UniCharCount len = 0;
	OSStatus rc = UCKeyTranslate(G2H(A(0)), (UInt16)A(1), (UInt16)A(2), A(3), A(4), A(5),
				     G2H(A(6)), A(7), &len, G2H(A(9)));
	U32(A(8)) = (uint32_t)len;
	RET(rc);
}
// Keyboard Layout Services (KL*), 32-bit only: the current layout is its
// Text Input Source, and its properties come from there. The uchr data is
// copied once into guest memory, where UCKeyTranslate can read it.
enum { kl_uchr_data = 1, kl_identifier = 2, kl_localized_name = 4, kl_name = 5, kl_kind = 7, kl_language_code = 9 };
static TISInputSourceRef kl_layout;
static g32 kl_layout_handle, kl_uchr;
static void t_KLGetCurrentKeyboardLayout(uint32_t *args, struct hres *r)
{
	if (!A(0)) { RET(paramErr); return; }
	TISInputSourceRef current = w_TISCopyCurrentKeyboardLayoutInputSource();
	if (!current) { RET(paramErr); return; }
	if (kl_layout && CFEqual(current, kl_layout)) CFRelease(current);
	else {	// a new layout: kept for the life of the program, as Carbon did
		kl_layout = current;
		kl_layout_handle = hobj_wrap((void *)current);
		kl_uchr = 0;
	}
	U32(A(0)) = kl_layout_handle;
	RET(noErr);
}
static void t_KLGetKeyboardLayoutProperty(uint32_t *args, struct hres *r)
{
	TISInputSourceRef layout = A(0) ? hobj_unwrap(A(0)) : NULL;
	if (!layout || !A(2)) { RET(paramErr); return; }
	g32 value = 0;
	switch (A(1)) {
	case kl_uchr_data: {
		CFDataRef data = w_TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData);
		if (!data) { RET(paramErr); return; }
		if (!kl_uchr || layout != kl_layout) {
			value = gmalloc((uint32_t)CFDataGetLength(data));
			memcpy(G2H(value), CFDataGetBytePtr(data), (size_t)CFDataGetLength(data));
			if (layout == kl_layout) kl_uchr = value;
		} else value = kl_uchr;
		break;
	}
	case kl_identifier: value = 0; break;		// no KCHR resource ID; 0 is U.S.
	case kl_kind: value = 2; break;			// kKLuchrKind
	case kl_localized_name: case kl_name:
		value = hobj_wrap(w_TISGetInputSourceProperty(layout, kTISPropertyLocalizedName));
		break;
	case kl_language_code: {
		CFArrayRef languages = w_TISGetInputSourceProperty(layout, kTISPropertyInputSourceLanguages);
		if (!languages || !CFArrayGetCount(languages)) { RET(paramErr); return; }
		value = hobj_wrap((void *)CFArrayGetValueAtIndex(languages, 0));
		break;
	}
	default: RET(paramErr); return;
	}
	U32(A(2)) = value;
	RET(noErr);
}
static uint32_t w_KBGetLayoutType(int t) { return KBGetLayoutType((SInt16)t); }
static uint32_t w_LMGetKbdType(void) { return LMGetKbdType(); }

// ---- AppKit and Launch Services ---------------------------------------------------------
// (from the DiRT 3 launcher by PipeKnight)
static void t_LSCopyDisplayNameForURL(uint32_t *args, struct hres *r)
{
	if (!A(1)) { RET(paramErr); return; }
	CFStringRef name = NULL;
	OSStatus status = LSCopyDisplayNameForURL(hobj_unwrap(A(0)), &name);
	if (!status) U32(A(1)) = hobj_wrap((void *)name);
	RET(status);
}

static void t_LSOpenCFURLRef(uint32_t *args, struct hres *r)
{
	if (A(1)) U32(A(1)) = 0;
	RET(LSOpenCFURLRef(hobj_unwrap(A(0)), NULL));
}
static void t_NSMouseInRect(uint32_t *args, struct hres *r)
{
	NSPoint p = NSMakePoint(F32(A(0)), F32(A(1)));
	NSRect rc = NSMakeRect(F32(A(2)), F32(A(3)), F32(A(4)), F32(A(5)));
	RET(NSMouseInRect(p, rc, (A(6) & 0xff) != 0));
}
static int w_CGSetLocalEventsSuppressionInterval(double s) { return CGSetLocalEventsSuppressionInterval(s); }
static int w_CGEventSourceKeyState(int st, uint32_t key)
{
	if (m32_telltale_mode && m32_is_key_down(key)) return 1;
	return CGEventSourceKeyState(st, (CGKeyCode)key);
}
static void t_HideMenuBar(uint32_t *args, struct hres *r) { (void)args; (void)r; [NSMenu setMenuBarVisible:NO]; }
static void t_ShowMenuBar(uint32_t *args, struct hres *r) { (void)args; (void)r; [NSMenu setMenuBarVisible:YES]; }
static void t_NSPointInRect(uint32_t *args, struct hres *r)
{
	RET(NSPointInRect(NSMakePoint(F32(A(0)), F32(A(1))), NSMakeRect(F32(A(2)), F32(A(3)), F32(A(4)), F32(A(5)))));
}
static void t_NSRectFill(uint32_t *args, struct hres *r)
{
	(void)r;
	NSRectFill(NSMakeRect(F32(A(0)), F32(A(1)), F32(A(2)), F32(A(3))));
}
static NSArray *w_NSSearchPathForDirectoriesInDomains(uint32_t d, uint32_t m, int expand)
{
	return NSSearchPathForDirectoriesInDomains(d, m, (expand & 0xff) != 0);
}

// ---- Carbon leftovers ------------------------------------------------------------------------
static void t_Microseconds(uint32_t *args, struct hres *r)
{
	(void)r;
	uint64_t us = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000;
	memcpy(G2H(A(0)), &us, 8);	// UnsignedWide on Intel: lo, hi
}
static void t_one(uint32_t *args, struct hres *r) { (void)args; RET(1); }
static int w_GetTextEncodingFromScriptInfo(int s, int l, int rgn, uint32_t *enc) { return GetTextEncodingFromScriptInfo((ScriptCode)s, (LangCode)l, (RegionCode)rgn, enc); }
static int w_FSPathMakeRef(const char *p, FSRef *ref, Boolean *dir) { return FSPathMakeRef((const UInt8 *)p, ref, dir); }

// ---- CoreAudio / mach ----------------------------------------------------------------------------
static int w_AudioObjectGetPropertyDataSize(uint32_t o, const AudioObjectPropertyAddress *a, uint32_t qs, const void *q, uint32_t *out)
{
	return AudioObjectGetPropertyDataSize(o, a, qs, q, out);
}
static void t_AudioQueueNewInput(uint32_t *args, struct hres *r) { (void)args; RET(kAudioQueueErr_InvalidDevice); }	// no microphone (voice chat) yet
static uint32_t w_mach_host_self(void) { return mach_host_self(); }
static void t_host_page_size(uint32_t *args, struct hres *r) { U32(A(1)) = 4096; RET(0); }
static int w_host_statistics(uint32_t h, int flavor, void *info, uint32_t *cnt)
{
	mach_msg_type_number_t c = *cnt;
	int rc = host_statistics(h, flavor, info, &c);
	*cnt = c;
	return rc;
}

// SDL 1.2's Quartz video still asks for the 10.0-era display calls. Palettes
// only mattered for 8-bit full screen, which macOS no longer has; the display
// cannot be drawn into directly (no base address), so SDL draws to a window.
extern CFDictionaryRef CGDisplayBestModeForParameters(CGDirectDisplayID, size_t, size_t, size_t, boolean_t *);
extern CGError CGGetDisplayTransferByFormula(CGDirectDisplayID, CGGammaValue *, CGGammaValue *, CGGammaValue *,
					     CGGammaValue *, CGGammaValue *, CGGammaValue *, CGGammaValue *,
					     CGGammaValue *, CGGammaValue *);
extern CGError CGDisplaySwitchToMode(CGDirectDisplayID, CFDictionaryRef);
static CFDictionaryRef w_CGDisplayBestModeForParameters(uint32_t d, uint32_t bpp, uint32_t w, uint32_t h, boolean_t *exact)
{
	if (!m32_telltale_mode) return CGDisplayBestModeForParameters(d, bpp, w, h, exact);
	// Always honor the exact resolution requested by the game rather than letting
	// deprecated CGDisplayBestModeForParameters snap to a 2x Retina mode (which
	// would mismatch the game's glViewport and shrink rendering to 1/4 of the frame).
	if (exact) *exact = 1;
	NSDictionary *dict = @{
		@"Width": @(w),
		@"Height": @(h),
		@"BitsPerPixel": @(bpp ? bpp : 32),
		@"BitsPerSample": @8,
		@"SamplesPerPixel": @3,
		@"RefreshRate": @60,
		@"SafeForHardware": @YES,
		@"UsableForDesktopGUI": @YES,
		@"Stretched": @NO,
	};
	return (CFDictionaryRef)CFBridgingRetain(dict);
}
static void t_CGDisplaySwitchToMode(uint32_t *args, struct hres *r)
{
	if (!m32_telltale_mode) {
		RET(CGDisplaySwitchToMode(A(0), hobj_unwrap(A(1))));
		return;
	}
	NSDictionary *d = hobj_unwrap(A(1));
	if ([d isKindOfClass:[NSDictionary class]]) {
		int w = [d[@"Width"] intValue];
		int h = [d[@"Height"] intValue];
		if (w > 0 && h > 0) m32_fs_set_requested_size(w, h);
	}
	RET(0);
}
static void t_CGDisplaySetDisplayMode(uint32_t *args, struct hres *r)
{
	CGDirectDisplayID disp = A(0);
	CGDisplayModeRef mode = hobj_unwrap(A(1));
	CFDictionaryRef opts = hobj_unwrap(A(2));
	if (!m32_telltale_mode) {
		RET(CGDisplaySetDisplayMode(disp, mode, opts));
		return;
	}
	if (mode) {
		int w = (int)CGDisplayModeGetWidth(mode);
		int h = (int)CGDisplayModeGetHeight(mode);
		CGRect cur = CGDisplayBounds(disp);
		if (w > 0 && h > 0 && (w != (int)cur.size.width || h != (int)cur.size.height))
			m32_fs_set_sdl_mode_size(w, h);
		else
			m32_fs_set_sdl_mode_size(0, 0);
	} else {
		m32_fs_set_sdl_mode_size(0, 0);
	}
	RET(0);
}
static void t_CGReleaseDisplays(uint32_t *args, struct hres *r)
{
	(void)args;
	if (m32_fs_is_active()) m32_fs_exit();
	RET(0);
}
static void t_nsvErr(uint32_t *args, struct hres *r) { (void)args; RET(-35); }
static void t_palette_new(uint32_t *args, struct hres *r) { (void)args; RET(hobj_wrap((void *)kCFNull)); }

// code signing: "self" is the program, not the mac32 process it runs in, so
// SecCodeCopySelf hands out the static code of the program's bundle (or
// executable), and validity checks on static code go to SecStaticCode
extern void *guest_main_cfbundle(void);
extern Boolean guest_has_bundle(void);
static OSStatus w_SecCodeCopySelf(uint32_t flags, SecStaticCodeRef *out)
{
	if (!out) return errSecCSInvalidObjectRef;
	CFURLRef url = NULL;
	if (guest_has_bundle()) url = CFBundleCopyBundleURL(guest_main_cfbundle());
	else {
		const char *path = macho_image_name(0);
		if (path) url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
	}
	if (!url) return SecCodeCopySelf(flags, (SecCodeRef *)out);
	OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, out);
	CFRelease(url);
	return status;
}
static OSStatus w_SecCodeCheckValidity(CFTypeRef code, uint32_t flags, SecRequirementRef requirement)
{
	if (code && CFGetTypeID(code) == SecStaticCodeGetTypeID())
		return SecStaticCodeCheckValidity((SecStaticCodeRef)code, flags, requirement);
	return SecCodeCheckValidity((SecCodeRef)code, flags, requirement);
}

static struct hfn apple2_fns[] = {
	G("_CFArrayExchangeValuesAtIndices", CFArrayExchangeValuesAtIndices, "v:oii"),
	R("_CFDictionaryGetValueIfPresent", t_CFDictionaryGetValueIfPresent),
	R("_CFPropertyListCreateFromXMLData", t_CFPropertyListCreateFromXMLData),
	G("_CFSetGetCount", CFSetGetCount, "i:o"), R("_CFSetGetValues", t_CFSetGetValues),
	R("_CFURLCreateDataAndPropertiesFromResource", t_CFURLCreateDataAndPropertiesFromResource),
	R("_CFRunLoopSourceCreate", t_CFRunLoopSourceCreate),
	R("_CFRunLoopAddSource", t_CFRunLoopAddSource), G("_CFRunLoopSourceSignal", CFRunLoopSourceSignal, "v:o"),
	G("_CFRunLoopStop", CFRunLoopStop, "v:o"), G("_CFRunLoopWakeUp", CFRunLoopWakeUp, "v:o"),
	D("_kCFRunLoopDefaultMode", 4, init_rlmode), D("_kCFRunLoopCommonModes", 4, init_rlcommon),
	G("_CFRunLoopRemoveSource", CFRunLoopRemoveSource, "v:ooo"),
	// code signing: the answers are about the program (see w_SecCodeCopySelf)
	G("_SecRequirementCreateWithString", SecRequirementCreateWithString, "i:ouO"),
	G("_SecRequirementCreateWithData", SecRequirementCreateWithData, "i:ouO"),
	G("_SecCodeCopySelf", w_SecCodeCopySelf, "i:uO"), G("_SecCodeCheckValidity", w_SecCodeCheckValidity, "i:ouo"),
	R("_CFAllocatorCreate", t_CFAllocatorCreate),
	G("_CFAllocatorAllocate", w_CFAllocatorAllocate, "u:oiu"),
	G("_CFAllocatorReallocate", w_CFAllocatorReallocate, "u:ouiu"),
	G("_CFAllocatorDeallocate", w_CFAllocatorDeallocate, "v:ou"),
	G("_CFBundleGetInfoDictionary", CFBundleGetInfoDictionary, "o:o"),
	G("_CFBundleGetFunctionPointerForName", w_CFBundleGetFunctionPointerForName, "u:oo"),
	G("_CFURLWriteBookmarkDataToFile", CFURLWriteBookmarkDataToFile, "b:oouO"),	// options: unsigned long
	// a real event tap needs the Accessibility permission, which mac32 does not
	// have: return no tap, as macOS does (SDL copes; VLC 1.1's media keys assert).
	// MAC32_FAKE_EVENT_TAP=1 hands out a port that never fires instead.
	R("_CGEventTapCreate", t_CGEventTapCreate), R("_CGEventTapEnable", t_nothing),
	G("_CFMachPortCreateRunLoopSource", w_CFMachPortCreateRunLoopSource, "o:ooi"),
	G("_CFRunLoopRun", CFRunLoopRun, "v:"),
	G("_CGSetLocalEventsSuppressionInterval", w_CGSetLocalEventsSuppressionInterval, "i:d"),
	G("_CGEventSourceKeyState", w_CGEventSourceKeyState, "i:iu"),
	R("_HideMenuBar", t_HideMenuBar), R("_ShowMenuBar", t_ShowMenuBar), R("_UpdateSystemActivity", t_zero),
	R("_NSPointInRect", t_NSPointInRect),

	// sleep/wake notices: report that registration failed (SDL 1.2 carries on)
	R("_IORegisterForSystemPower", t_zero), R("_IOAllowPowerChange", t_ok), R("_IODeregisterForSystemPower", t_ok),
	// 0 for every selector: Roman script, and no cached KCHR keyboard table, so
	// SDL 1.2 keeps its built-in key map
	R("_GetScriptManagerVariable", t_zero),
	// SDL 1.2 lists volumes to find audio CDs: report none (nsvErr)
	R("_FSGetVolumeInfo", t_nsvErr),
	R("_CGPaletteCreateDefaultColorPalette", t_palette_new), R("_CGPaletteCreateWithDisplay", t_palette_new),
	R("_CGPaletteRelease", t_nothing), R("_CGPaletteSetColorAtIndex", t_nothing),
	R("_CGDisplayCanSetPalette", t_zero), R("_CGDisplaySetPalette", t_ok),
	R("_CGDisplayBaseAddress", t_zero), R("_CGDisplayBytesPerRow", t_zero), R("_CGDisplayBeamPosition", t_zero),
	R("_CGDisplayWaitForBeamPositionOutsideLines", t_ok),
	G("_CGDisplayBestModeForParameters", w_CGDisplayBestModeForParameters, "o:uuuup"),
	R("_CGDisplaySwitchToMode", t_CGDisplaySwitchToMode),
	G("_CGGetDisplayTransferByFormula", CGGetDisplayTransferByFormula, "i:uppppppppp"),
	R("_CGAcquireDisplayFadeReservation", t_fade_reserve), R("_CGDisplayFade", t_ok),
	R("_CGReleaseDisplayFadeReservation", t_ok),
	R("_CGCaptureAllDisplays", t_ok), R("_CGDisplayCapture", t_ok),
	R("_CGDisplayRelease", t_CGReleaseDisplays), R("_CGReleaseAllDisplays", t_CGReleaseDisplays),
	G("_CGDisplayIsMain", w_CGDisplayIsMain, "i:u"), G("_CGDisplayMirrorsDisplay", CGDisplayMirrorsDisplay, "u:u"),
	G("_CGDisplayModeCopyPixelEncoding", w_CGDisplayModeCopyPixelEncoding, "o:o"),
	G("_CGDisplayModeGetIOFlags", w_CGDisplayModeGetIOFlags, "u:o"),
	G("_CGDisplayModeIsUsableForDesktopGUI", w_CGDisplayModeIsUsableForDesktopGUI, "i:o"),
	R("_CGDisplayMoveCursorToPoint", t_CGDisplayMoveCursorToPoint),
	R("_CGDisplayScreenSize", t_CGDisplayScreenSize),
	R("_CGDisplaySetDisplayMode", t_CGDisplaySetDisplayMode),
	G("_CGGetDisplayTransferByTable", CGGetDisplayTransferByTable, "i:uupppp"),
	G("_CGGetOnlineDisplayList", CGGetOnlineDisplayList, "i:upp"),
	D("_kCGDisplayShowDuplicateLowResolutionModes", 4, init_dupmodes),
	G("_CGDisplayModeGetPixelWidth", w_CGDisplayModeGetPixelWidth, "u:o"),
	G("_CGDisplayModeGetPixelHeight", w_CGDisplayModeGetPixelHeight, "u:o"),
	R("_CGRectIntersection", t_CGRectIntersection), R("_CGRectIsNull", t_CGRectIsNull),
	G("_CGShieldingWindowLevel", w_CGShieldingWindowLevel, "i:"),
	G("_CGColorGetConstantColor", w_CGColorGetConstantColor, "o:o"), D("_kCGColorBlack", 4, init_black),
	G("__CGSDefaultConnection", w_CGSDefaultConnection, "u:"),
	G("_CGSSetGlobalHotKeyOperatingMode", w_CGSSetGlobalHotKeyOperatingMode, "i:ui"),

	R("_CVDisplayLinkCreateWithCGDisplay", t_CVDisplayLinkCreateWithCGDisplay),
	R("_CVDisplayLinkGetNominalOutputVideoRefreshPeriod", t_CVDisplayLinkGetNominalOutputVideoRefreshPeriod),
	G("_CVDisplayLinkRelease", w_CVDisplayLinkRelease, "v:o"),

	G("_IOHIDManagerCreate", w_IOHIDManagerCreate, "o:pu"),
	// devices, elements and values: none reach the program (no devices are shown)
	// but the calls are bound, and type IDs answer CFGetTypeID comparisons
	G("_IOHIDManagerGetTypeID", IOHIDManagerGetTypeID, "u:"), G("_IOHIDDeviceGetProperty", IOHIDDeviceGetProperty, "o:oo"),
	G("_IOHIDDeviceUnscheduleFromRunLoop", IOHIDDeviceUnscheduleFromRunLoop, "v:ooo"),
	G("_IOHIDElementGetCookie", IOHIDElementGetCookie, "u:o"), G("_IOHIDElementGetDevice", IOHIDElementGetDevice, "o:o"),
	G("_IOHIDElementGetUsage", IOHIDElementGetUsage, "u:o"), G("_IOHIDElementGetUsagePage", IOHIDElementGetUsagePage, "u:o"),
	G("_IOHIDValueGetElement", IOHIDValueGetElement, "o:o"), G("_IOHIDValueGetIntegerValue", IOHIDValueGetIntegerValue, "i:o"),
	G("_IOHIDValueGetTimeStamp", IOHIDValueGetTimeStamp, "l:o"),
	G("_IOHIDManagerSetDeviceMatchingMultiple", w_IOHIDManagerSetDeviceMatchingMultiple, "v:oo"),
	R("_IOHIDManagerRegisterDeviceMatchingCallback", t_nothing),
	R("_IOHIDManagerRegisterDeviceRemovalCallback", t_nothing), R("_IOHIDManagerRegisterInputValueCallback", t_nothing),
	R("_IOHIDManagerScheduleWithRunLoop", t_nothing), R("_IOHIDManagerUnscheduleFromRunLoop", t_nothing),
	R("_IOHIDManagerOpen", t_zero), R("_IOHIDManagerClose", t_zero), R("_IOHIDManagerCopyDevices", t_zero),
	R("_IOServiceAddMatchingNotification", t_IOServiceAddMatchingNotification),
	// no notification ports: SDL's HID discovery then stays off (it also
	// destroys a port twice when matching fails)
	R("_IONotificationPortCreate", t_zero), R("_IONotificationPortDestroy", t_nothing),
	R("_IONotificationPortGetRunLoopSource", t_IONotificationPortGetRunLoopSource), R("_IOServiceAddInterestNotification", t_IOServiceAddInterestNotification),
	G("_IONotificationPortGetMachPort", w_IONotificationPortGetMachPort, "u:o"),
	R("_IODispatchCalloutFromMessage", t_nothing),
	G("_IOIteratorIsValid", w_IOIteratorIsValid, "i:u"), G("_IOObjectIsEqualTo", w_IOObjectIsEqualTo, "i:uu"),
	G("_IOObjectRetain", w_IOObjectRetain, "i:u"),
	G("_IODisplayCreateInfoDictionary", w_IODisplayCreateInfoDictionary, "o:uu"),
	R("_IOPSCopyPowerSourcesInfo", t_zero),		// "power state unknown"
	R("_IOPMAssertionCreateWithDescription", t_IOPMAssertionCreateWithDescription),
	G("_IOPMAssertionRelease", w_IOPMAssertionRelease, "i:u"),

	G("_TISCopyCurrentKeyboardLayoutInputSource", w_TISCopyCurrentKeyboardLayoutInputSource, "o:"),
	G("_TISGetInputSourceProperty", w_TISGetInputSourceProperty, "o:oo"),
	D("_kTISPropertyUnicodeKeyLayoutData", 4, init_uchr),
	D("_kTISPropertyInputSourceIsASCIICapable", 4, init_ascii_capable),
	D("_kTISNotifySelectedKeyboardInputSourceChanged", 4, init_source_changed),
	G("_TISCopyCurrentKeyboardInputSource", w_TISCopyCurrentKeyboardInputSource, "o:"),
	G("_TISCopyCurrentASCIICapableKeyboardInputSource", w_TISCopyCurrentASCIICapableKeyboardInputSource, "o:"),
	G("_TISCopyCurrentASCIICapableKeyboardLayoutInputSource", w_TISCopyCurrentASCIICapableKeyboardLayoutInputSource, "o:"),
	G("_TISSelectInputSource", w_TISSelectInputSource, "i:o"),
	G("_GetKeys", GetKeys, "v:p"),	// KeyMap: 16 bytes on both
	R("_UCKeyTranslate", t_UCKeyTranslate),
	// legacy KeyTranslate: "no character". Unreachable today (GetScriptManagerVariable
	// returns 0, so DOSBox and ScummVM take other paths), but they import it.
	R("_KeyTranslate", t_zero),
	R("_KLGetCurrentKeyboardLayout", t_KLGetCurrentKeyboardLayout), R("_KLGetKeyboardLayoutProperty", t_KLGetKeyboardLayoutProperty),
	G("_KBGetLayoutType", w_KBGetLayoutType, "u:i"), G("_LMGetKbdType", w_LMGetKbdType, "u:"),

	D("_kUTTypeFileURL", 4, init_utfileurl), R("_LSOpenCFURLRef", t_LSOpenCFURLRef), R("_LSCopyDisplayNameForURL", t_LSCopyDisplayNameForURL), R("_NSMouseInRect", t_NSMouseInRect), R("_NSRectFill", t_NSRectFill),
	G("_NSSearchPathForDirectoriesInDomains", w_NSSearchPathForDirectoriesInDomains, "o:uui"),

	R("_Microseconds", t_Microseconds), R("_NSUnLinkModule", t_one), R("_WaitNextEvent", t_zero),
	G("_GetTextEncodingFromScriptInfo", w_GetTextEncodingFromScriptInfo, "i:iiip"),
	G("_FSPathMakeRef", w_FSPathMakeRef, "i:ppp"),

	G("_AudioObjectGetPropertyDataSize", w_AudioObjectGetPropertyDataSize, "i:upupp"),
	R("_AudioQueueNewInput", t_AudioQueueNewInput),
	G("_mach_host_self", w_mach_host_self, "u:"), R("_host_page_size", t_host_page_size),
	G("_host_statistics", w_host_statistics, "i:uipp"),
};

void thunks_apple2_init(void) { REGISTER(apple2_fns); }
