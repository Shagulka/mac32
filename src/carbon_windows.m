// Carbon windows as Cocoa windows. 64-bit HIToolbox no longer makes Carbon
// windows reliably (ShowWindow on one traps on macOS 26), so a WindowRef here
// is an NSWindow: HIWindowCreate and CreateNewWindow make one, and
// -[NSWindow initWithWindowRef:] hands the same window back. Carbon global
// coordinates have their origin at the top left of the main display, y down.
// (Window classes, attributes, properties and event targets come from the
// mac32 patch of the DiRT 3 Apple Silicon launcher.)
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <objc/runtime.h>
#include <pthread.h>
#include "thunks.h"

// the windows made here: only these are treated as objects. A disposed one is
// kept (closed, not freed) in disposed: programs still pass its handle for a
// while (Deus Ex: Human Revolution does when it switches to fullscreen), and
// the calls then fail instead of sending to a freed window.
static CFMutableSetRef made, disposed;
static pthread_mutex_t made_lock = PTHREAD_MUTEX_INITIALIZER;
static int is_made(const void *handle)
{
	if (!handle) return 0;
	pthread_mutex_lock(&made_lock);
	int yes = made && CFSetContainsValue(made, handle);
	pthread_mutex_unlock(&made_lock);
	return yes;
}
static int is_disposed(const void *handle)
{
	pthread_mutex_lock(&made_lock);
	int yes = disposed && CFSetContainsValue(disposed, handle);
	pthread_mutex_unlock(&made_lock);
	return yes;
}
static NSWindow *cocoa_window(void *handle)
{
	if (is_made(handle)) return (NSWindow *)handle;
	if (is_disposed(handle)) {
		static int said;
		if (!said++) LOG("a window call on a disposed window (%p): it fails\n", handle);
		return nil;
	}
	id object = (id)handle;		// a window the program got from Cocoa
	return handle && [object isKindOfClass:[NSWindow class]] ? object : nil;
}

static void on_main(void (^block)(void))
{
	if ([NSThread isMainThread]) block();
	else dispatch_sync(dispatch_get_main_queue(), block);
}

static CGFloat main_height(void) { return NSScreen.screens.count ? NSScreen.screens[0].frame.size.height : 0; }
// an input-only guest HIRect (4 floats): the r code would write it back, and
// programs pass rectangles in read-only memory
static CGRect guest_rect(const float *f) { return CGRectMake(f[0], f[1], f[2], f[3]); }
static NSRect from_carbon(CGRect r) { return NSMakeRect(r.origin.x, main_height() - r.origin.y - r.size.height, r.size.width, r.size.height); }
static CGRect to_carbon(NSRect r) { return CGRectMake(r.origin.x, main_height() - r.origin.y - r.size.height, r.size.width, r.size.height); }

static NSWindowStyleMask style_for(WindowClass cls, uint32_t attributes)
{
	if (cls == kPlainWindowClass || cls == kOverlayWindowClass || (attributes & kWindowNoTitleBarAttribute))
		return NSWindowStyleMaskBorderless;
	NSWindowStyleMask style = NSWindowStyleMaskTitled;
	if (attributes & kWindowCloseBoxAttribute) style |= NSWindowStyleMaskClosable;
	if (attributes & kWindowCollapseBoxAttribute) style |= NSWindowStyleMaskMiniaturizable;
	if (attributes & kWindowResizableAttribute) style |= NSWindowStyleMaskResizable;
	return style;
}

static uint32_t attributes_of(NSWindow *window)
{
	NSWindowStyleMask style = window.styleMask;
	uint32_t attributes = kWindowCompositingAttribute;
	if (style & NSWindowStyleMaskClosable) attributes |= kWindowCloseBoxAttribute;
	if (style & NSWindowStyleMaskMiniaturizable) attributes |= kWindowCollapseBoxAttribute;
	if (style & NSWindowStyleMaskResizable) attributes |= kWindowResizableAttribute | kWindowFullZoomAttribute;
	if (!(style & NSWindowStyleMaskTitled)) attributes |= kWindowNoTitleBarAttribute;
	return attributes;
}

// DXHR sets a custom NSCursor (including a transparent one during play).
// AppKit can replace it with the arrow as the key window changes, *after*
// the program has set it. The request spans that handoff. Only remember
// guest -set messages, never the cursor AppKit sets on its own.
static NSCursor *carbon_cursor;	// protected by made_lock
// While the program holds the pointer still (mouse-look), where the pointer
// stands says nothing about the window it works in: its cursor applies
// everywhere, as it did on a 32-bit system, which changed no cursor without a
// pointer move.
static volatile int mouse_detached;
// After the application becomes active again, its cursor is set again for a
// short time even when AppKit already takes it for the current one: the
// window server may show another application's cursor until a set.
static CFAbsoluteTime reactivated_until;	// main thread
static int report_activation;			// main thread

static void update_cursor(void)
{
	if (!NSApp.active) return;
	NSWindow *w = NSApp.keyWindow;
	pthread_mutex_lock(&made_lock);
	NSCursor *requested = carbon_cursor && w && made && CFSetContainsValue(made, w) ? [carbon_cursor retain] : nil;
	pthread_mutex_unlock(&made_lock);
	if (!requested) return;
	NSView *view = w.contentView;
	NSPoint point = [view convertPoint:w.mouseLocationOutsideOfEventStream fromView:nil];
	int inside = NSPointInRect(point, view.visibleRect), detached = mouse_detached;
	NSCursor *cursor = inside || detached ? requested : NSCursor.arrowCursor;
	if (report_activation) {
		report_activation = 0;
		fprintf(stderr, "[mac32] cursor: active again; pointer %s the content, %s; the program's cursor %s AppKit's current one\n",
			inside ? "in" : "outside", detached ? "held by the program" : "free", NSCursor.currentCursor == requested ? "is" : "is not");
	}
	if (CFAbsoluteTimeGetCurrent() < reactivated_until || NSCursor.currentCursor != cursor) [cursor set];
	[requested release];
}

void mac32_cursor_mouse_associated(int associated)
{
	mouse_detached = !associated;
	dispatch_async(dispatch_get_main_queue(), ^{ update_cursor(); });
}

int mac32_carbon_set_cursor(NSCursor *cursor)
{
	// DXHR sends -set from a worker. Queue only the update, so a late
	// dispatch cannot overwrite a newer request. The request is kept while
	// there is no window: a program that makes a new window for a display
	// mode does not set its cursor again.
	pthread_mutex_lock(&made_lock);
	int has_windows = made && CFSetGetCount(made);
	NSCursor *old = carbon_cursor;
	carbon_cursor = [cursor retain];
	pthread_mutex_unlock(&made_lock);
	[old release];
	if (!has_windows) return 0;
	if (![NSThread isMainThread]) dispatch_async(dispatch_get_main_queue(), ^{ update_cursor(); });
	else {
		if (!is_made(NSApp.keyWindow)) return 0;
		update_cursor();
	}
	return 1;
}

// A Carbon window without a title bar can still be the active window
// (SelectWindow activates it). A borderless NSWindow refuses key and main
// status, so keys had no window to go to and the program was never told that
// its window was active (Deus Ex: Human Revolution, started in fullscreen).
@interface Mac32CarbonWindow : NSWindow
@end
@implementation Mac32CarbonWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

static NSWindow *make_window(WindowClass cls, uint32_t attributes, CGRect content)
{
	__block NSWindow *window = nil;
	on_main(^{
		window = [[Mac32CarbonWindow alloc] initWithContentRect:from_carbon(content) styleMask:style_for(cls, attributes)
						      backing:NSBackingStoreBuffered defer:NO];
		window.releasedWhenClosed = NO;
		// AppKit moves a new window with a title bar clear of the Dock; Carbon put it where it was told
		[window setFrameOrigin:[window frameRectForContentRect:from_carbon(content)].origin];
		if (cls == kFloatingWindowClass || cls == kUtilityWindowClass) window.level = NSFloatingWindowLevel;
	});
	pthread_mutex_lock(&made_lock);
	if (!made) made = CFSetCreateMutable(NULL, 0, NULL);
	CFSetAddValue(made, window);
	pthread_mutex_unlock(&made_lock);
	return window;
}

// HIWindowCreate's attributes are a 0-ended list of bit numbers (bit n is 1 << (n - 1))
static OSStatus w_HIWindowCreate(uint32_t cls, const int32_t *bits, const void *definition, uint32_t space,
				 const float *bounds, void **out)
{
	if (!bounds || !out) return paramErr;
	uint32_t attributes = 0;
	for (const int32_t *b = bits; b && *b; b++) if (*b > 0 && *b <= 32) attributes |= 1u << (*b - 1);
	*out = make_window(cls, attributes, guest_rect(bounds));
	return noErr;
}
static OSStatus w_CreateNewWindow(uint32_t cls, uint32_t attributes, const int16_t *rect, void **out)
{
	if (!rect || !out) return paramErr;	// Rect: top, left, bottom, right
	*out = make_window(cls, attributes, CGRectMake(rect[1], rect[0], rect[3] - rect[1], rect[2] - rect[0]));
	return noErr;
}
static void w_DisposeWindow(void *handle)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return;
	// Closing a key window queues a deactivation. Mark it disposed on
	// the same queue that delivers events, even for a worker's DisposeWindow.
	on_main(^{
		if (is_made(handle)) {
			pthread_mutex_lock(&made_lock);
			CFSetRemoveValue(made, handle);
			if (!disposed) disposed = CFSetCreateMutable(NULL, 0, NULL);
			CFSetAddValue(disposed, handle);	// the window stays allocated (see made)
			pthread_mutex_unlock(&made_lock);
		}
		[window orderOut:nil];
		[window close];
	});
}

// [[NSWindow alloc] initWithWindowRef:ref] is the window ref already is
static IMP original_init_with_window_ref;
static id init_with_window_ref(id self, SEL _cmd, void *ref)
{
	if (is_made(ref)) {
		[self release];
		return [(id)ref retain];
	}
	return original_init_with_window_ref ? ((id (*)(id, SEL, void *))original_init_with_window_ref)(self, _cmd, ref) : nil;
}

static void w_ShowWindow(void *handle) { NSWindow *w = cocoa_window(handle); on_main(^{ [w orderFront:nil]; }); }
static void w_HideWindow(void *handle) { NSWindow *w = cocoa_window(handle); on_main(^{ [w orderOut:nil]; }); }
static void w_SelectWindow(void *handle) { NSWindow *w = cocoa_window(handle); on_main(^{ [w makeKeyAndOrderFront:nil]; }); }
static int w_IsWindowVisible(void *handle) { return cocoa_window(handle).isVisible; }
static int w_IsWindowActive(void *handle) { return cocoa_window(handle).isKeyWindow; }
static int w_IsWindowCollapsed(void *handle) { return cocoa_window(handle).isMiniaturized; }
static int w_IsWindowCollapsable(void *handle) { return (cocoa_window(handle).styleMask & NSWindowStyleMaskMiniaturizable) != 0; }
static OSStatus w_SetWindowAlpha(void *handle, float alpha)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{ w.alphaValue = alpha; });
	return noErr;
}
static OSStatus w_SetWindowTitleWithCFString(void *handle, CFStringRef title)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{ w.title = title ? (NSString *)title : @""; });
	return noErr;
}

static OSStatus w_HIWindowGetBounds(void *handle, uint32_t region, uint32_t space, CGRect *out)
{
	NSWindow *w = cocoa_window(handle);
	if (!w || !out) return paramErr;
	NSRect frame = w.frame;
	*out = to_carbon(region == kWindowContentRgn ? [w contentRectForFrameRect:frame] : frame);
	if (space == kHICoordSpaceWindow) out->origin = CGPointZero;
	return noErr;
}
static OSStatus w_HIWindowSetBounds(void *handle, uint32_t region, uint32_t space, const float *bounds)
{
	NSWindow *w = cocoa_window(handle);
	if (!w || !bounds) return paramErr;
	CGRect b = guest_rect(bounds);
	on_main(^{
		NSRect r = from_carbon(b);
		[w setFrame:region == kWindowContentRgn ? [w frameRectForContentRect:r] : r display:YES];
	});
	return noErr;
}
// MoveWindow places the content's top left; MoveWindowStructure the frame's
static void w_MoveWindow(void *handle, int h, int v, int front)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return;
	on_main(^{
		NSRect content = [w contentRectForFrameRect:w.frame];
		[w setFrame:[w frameRectForContentRect:from_carbon(CGRectMake(h, v, content.size.width, content.size.height))] display:YES];
		if (front) [w makeKeyAndOrderFront:nil];
	});
}
static OSStatus w_MoveWindowStructure(void *handle, int h, int v)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{ [w setFrameTopLeftPoint:NSMakePoint(h, main_height() - v)]; });
	return noErr;
}
static OSStatus w_RepositionWindow(void *handle, void *parent, uint32_t method)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{ [w center]; });
	return noErr;
}
static OSStatus w_SetWindowResizeLimits(void *handle, const float *min, const float *max)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{
		if (min) w.contentMinSize = NSMakeSize(min[0], min[1]);
		if (max) w.contentMaxSize = NSMakeSize(max[0], max[1]);
	});
	return noErr;
}
static OSStatus w_GetWindowResizeLimits(void *handle, float *min, float *max)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	if (min) { min[0] = (float)w.contentMinSize.width; min[1] = (float)w.contentMinSize.height; }
	if (max) { max[0] = (float)w.contentMaxSize.width; max[1] = (float)w.contentMaxSize.height; }
	return noErr;
}

static void change_attributes(NSWindow *w, uint32_t on, uint32_t off)
{
	on_main(^{
		NSWindowStyleMask style = w.styleMask;
		if (on & kWindowResizableAttribute) style |= NSWindowStyleMaskResizable;
		if (off & kWindowResizableAttribute) style &= ~NSWindowStyleMaskResizable;
		if (on & kWindowCloseBoxAttribute) style |= NSWindowStyleMaskClosable;
		if (off & kWindowCloseBoxAttribute) style &= ~NSWindowStyleMaskClosable;
		if (on & kWindowCollapseBoxAttribute) style |= NSWindowStyleMaskMiniaturizable;
		if (off & kWindowCollapseBoxAttribute) style &= ~NSWindowStyleMaskMiniaturizable;
		if (on & kWindowNoTitleBarAttribute) style = NSWindowStyleMaskBorderless;
		if ((off & kWindowNoTitleBarAttribute) && style == NSWindowStyleMaskBorderless) style = NSWindowStyleMaskTitled;
		w.styleMask = style;
	});
}
static OSStatus w_ChangeWindowAttributes(void *handle, uint32_t on, uint32_t off)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	change_attributes(w, on, off);
	return noErr;
}
static OSStatus w_GetWindowAttributes(void *handle, uint32_t *out)
{
	NSWindow *w = cocoa_window(handle);
	if (!w || !out) return paramErr;
	*out = attributes_of(w);
	return noErr;
}
// RGBColor: three 16-bit components
static OSStatus w_SetWindowContentColor(void *handle, const uint16_t *rgb)
{
	NSWindow *w = cocoa_window(handle);
	if (!w || !rgb) return paramErr;
	NSColor *color = [NSColor colorWithSRGBRed:rgb[0] / 65535.0 green:rgb[1] / 65535.0 blue:rgb[2] / 65535.0 alpha:1];
	on_main(^{ w.backgroundColor = color; });
	return noErr;
}
static int w_HIWindowTestAttribute(void *handle, int bit)
{
	NSWindow *w = cocoa_window(handle);
	return w && bit > 0 && bit <= 32 && (attributes_of(w) & (1u << (bit - 1)));
}
static OSStatus w_HIWindowChangeAttributes(void *handle, const int32_t *set, const int32_t *clear)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	uint32_t on = 0, off = 0;
	for (const int32_t *b = set; b && *b; b++) if (*b > 0 && *b <= 32) on |= 1u << (*b - 1);
	for (const int32_t *b = clear; b && *b; b++) if (*b > 0 && *b <= 32) off |= 1u << (*b - 1);
	change_attributes(w, on, off);
	return noErr;
}
static OSStatus w_HIWindowChangeAvailability(void *handle, uint32_t set, uint32_t clear)
{
	return cocoa_window(handle) ? noErr : paramErr;	// Exposé and Spaces options: nothing to do
}

static OSStatus w_HIWindowGetGreatestAreaDisplay(void *handle, uint32_t region, uint32_t space, uint32_t *display, CGRect *bounds)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	NSScreen *screen = w.screen ?: NSScreen.mainScreen;
	CGDirectDisplayID id = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
	if (display) *display = id;
	if (bounds) *bounds = CGDisplayBounds(id);
	return noErr;
}
// start may be kFirstWindowOfClass, (WindowRef)-1: taken as a number, and the
// search always starts at the front
static OSStatus w_HIWindowFindAtLocation(const float *point, uint32_t space, uint32_t start, uint32_t options,
					 void **out, int16_t *part, float *local)
{
	if (!point) return paramErr;
	NSPoint p = NSMakePoint(point[0], main_height() - point[1]);
	NSInteger number = [NSWindow windowNumberAtPoint:p belowWindowWithWindowNumber:0];
	NSWindow *w = [NSApp windowWithWindowNumber:number];
	if (out) *out = w;
	if (!w) return errWindowNotFound;
	if (part) *part = NSPointInRect(p, [w contentRectForFrameRect:w.frame]) ? inContent : inStructure;
	if (local) {
		CGRect frame = to_carbon(w.frame);
		local[0] = (float)(point[0] - frame.origin.x);
		local[1] = (float)(point[1] - frame.origin.y);
	}
	return noErr;
}

static OSStatus w_HIWindowFlush(void *handle)
{
	NSWindow *w = cocoa_window(handle);
	if (!w) return paramErr;
	on_main(^{ [w displayIfNeeded]; });
	return noErr;
}
static NSView *w_HIViewGetRoot(void *handle) { return cocoa_window(handle).contentView; }
static NSView *view_of(id handle) { return [handle isKindOfClass:[NSView class]] ? handle : nil; }
static OSStatus w_HIViewSetNeedsDisplay(id handle, int yes)
{
	NSView *v = view_of(handle);
	if (!v) return paramErr;
	on_main(^{ v.needsDisplay = yes != 0; });
	return noErr;
}
static OSStatus w_HIViewSetNeedsDisplayInRegion(id handle, void *region, int yes) { return w_HIViewSetNeedsDisplay(handle, yes); }
static NSWindow *w_HIViewGetWindow(id handle) { return view_of(handle).window; }
static NSView *w_HIViewGetSuperview(id handle) { return view_of(handle).superview; }
// HIView coordinates have y down: flipped against the superview
static OSStatus w_HIViewGetBounds(id handle, CGRect *out)
{
	NSView *v = view_of(handle);
	if (!v || !out) return paramErr;
	*out = NSRectToCGRect(v.bounds);
	return noErr;
}
static OSStatus w_HIViewGetFrame(id handle, CGRect *out)
{
	NSView *v = view_of(handle);
	if (!v || !out) return paramErr;
	NSRect f = v.frame;
	NSView *up = v.superview;
	if (up && !up.isFlipped) f.origin.y = up.bounds.size.height - f.origin.y - f.size.height;
	*out = NSRectToCGRect(f);
	return noErr;
}
static void w_SetPortWindowPort(void *handle) {}	// QuickDraw ports: nothing draws through them
// ---- HIViews made from Cocoa views: an HIViewRef is the NSView ----
// HIViewID: {signature, id}, 8 bytes, passed by value in two stack slots
static const void *view_id_key = &view_id_key, *carbon_frame_key = &carbon_frame_key;
static uint64_t view_id(uint32_t signature, int32_t id) { return ((uint64_t)signature << 32) | (uint32_t)id; }

static OSStatus w_HICocoaViewCreate(id view, uint32_t options, void **out)
{
	if (!out) return paramErr;
	if (view && ![view isKindOfClass:[NSView class]]) return paramErr;
	if (!view) view = [[[NSView alloc] initWithFrame:NSZeroRect] autorelease];
	*out = view;
	return noErr;
}
static NSView *w_HICocoaViewGetView(id handle) { return view_of(handle); }	// the same view
static OSStatus w_HICocoaViewSetView(id handle, id view) { return view_of(handle) && view == handle ? noErr : paramErr; }
// a frame set before the view has a superview is in Carbon coordinates (y
// down from the parent's top) and is turned around when the view is added
static NSRect to_parent(NSView *parent, CGRect r)
{
	NSRect f = NSRectFromCGRect(r);
	if (parent && !parent.isFlipped) f.origin.y = parent.bounds.size.height - r.origin.y - r.size.height;
	return f;
}
static OSStatus w_HIViewSetFrame(id handle, const float *rect)
{
	NSView *v = view_of(handle);
	if (!v || !rect) return paramErr;
	CGRect r = guest_rect(rect);
	on_main(^{
		v.frame = to_parent(v.superview, r);
		objc_setAssociatedObject(v, carbon_frame_key, v.superview ? nil : @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	});
	return noErr;
}
static OSStatus w_HIViewAddSubview(id parent_handle, id child_handle)
{
	NSView *parent = view_of(parent_handle), *child = view_of(child_handle);
	if (!parent || !child) return paramErr;
	on_main(^{
		[parent addSubview:child];
		if (objc_getAssociatedObject(child, carbon_frame_key)) {
			child.frame = to_parent(parent, NSRectToCGRect(child.frame));
			objc_setAssociatedObject(child, carbon_frame_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
	});
	return noErr;
}
static OSStatus w_HIViewRemoveFromSuperview(id handle)
{
	NSView *v = view_of(handle);
	if (!v) return paramErr;
	on_main(^{ [v removeFromSuperview]; });
	return noErr;
}
static OSStatus w_HIViewSetID(id handle, uint32_t signature, int32_t id)
{
	NSView *v = view_of(handle);
	if (!v) return paramErr;
	objc_setAssociatedObject(v, view_id_key, @(view_id(signature, id)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return noErr;
}
static NSView *find_view(NSView *v, uint64_t want)
{
	NSNumber *mine = objc_getAssociatedObject(v, view_id_key);
	if (mine && mine.unsignedLongLongValue == want) return v;
	for (NSView *sub in v.subviews) {
		NSView *found = find_view(sub, want);
		if (found) return found;
	}
	return nil;
}
static OSStatus w_HIViewFindByID(id handle, uint32_t signature, int32_t id, void **out)
{
	NSView *start = view_of(handle);
	if (!start || !out) return paramErr;
	*out = NULL;
	if (signature == kHIViewWindowContentID.signature && id == kHIViewWindowContentID.id) *out = start.window.contentView;
	else *out = find_view(start, view_id(signature, id));
	return *out ? noErr : errUnknownControl;
}

// HILayoutInfo on i386, mac68k alignment: version, then the top, left, bottom
// and right bindings, 10 bytes each ({HIViewRef, HIBindingKind, CGFloat})
struct layout32 { uint32_t version; struct __attribute__((packed, aligned(2))) { g32 to; uint16_t kind; float offset; } side[4]; };
_Static_assert(__builtin_offsetof(struct layout32, side[3].kind) == 38, "HILayoutInfo bindings");
static const void *layout_key = &layout_key;
static OSStatus w_HIViewGetLayoutInfo(id handle, struct layout32 *info)
{
	NSView *v = view_of(handle);
	if (!v || !info) return paramErr;
	NSData *kinds = objc_getAssociatedObject(v, layout_key);
	for (int i = 0; i < 4; i++) {
		info->side[i].to = 0;			// the superview
		info->side[i].kind = kinds ? ((const uint16_t *)kinds.bytes)[i] : 0;
		info->side[i].offset = 0;
	}
	return noErr;
}
// bindings to the parent's edges become Cocoa autoresizing
static OSStatus w_HIViewSetLayoutInfo(id handle, const struct layout32 *info)
{
	NSView *v = view_of(handle);
	if (!v || !info) return paramErr;
	uint16_t k[4];
	for (int i = 0; i < 4; i++) k[i] = info->side[i].kind;
	objc_setAssociatedObject(v, layout_key, [NSData dataWithBytes:k length:sizeof k], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	int top = k[0] == kHILayoutBindTop, left = k[1] == kHILayoutBindLeft;
	int bottom = k[2] == kHILayoutBindBottom, right = k[3] == kHILayoutBindRight;
	NSAutoresizingMaskOptions mask = 0;
	if (left && right) mask |= NSViewWidthSizable;
	else if (right) mask |= NSViewMinXMargin;
	else mask |= NSViewMaxXMargin;
	if (top && bottom) mask |= NSViewHeightSizable;
	else if (bottom) mask |= NSViewMaxYMargin;	// Cocoa's y is up: the top margin flexes
	else mask |= NSViewMinYMargin;
	on_main(^{ v.autoresizingMask = mask; });
	return noErr;
}

// the guest copies of the view ID constants
static void init_content_id(g32 a) { memcpy(G2H(a), &kHIViewWindowContentID, 8); }
static void init_grow_box_id(g32 a) { memcpy(G2H(a), &kHIViewWindowGrowBoxID, 8); }

static OSStatus w_HIViewSetSubviewsNeedDisplayInShape(id view, void *shape)
{
	if (![view isKindOfClass:[NSView class]]) return paramErr;
	on_main(^{ [view setNeedsDisplay:YES]; });
	return noErr;
}
static OSStatus w_DisableScreenUpdates(void) { NSDisableScreenUpdates(); return noErr; }
static OSStatus w_EnableScreenUpdates(void) { NSEnableScreenUpdates(); return noErr; }

static OSStatus w_GetWindowClass(void *handle, uint32_t *result)
{
	NSWindow *window = cocoa_window(handle);
	if (!window || !result) return paramErr;
	if (window.sheetParent) *result = kSheetWindowClass;
	else if ([window isKindOfClass:[NSPanel class]]) *result = kUtilityWindowClass;
	else if (window.styleMask & NSWindowStyleMaskTitled) *result = kDocumentWindowClass;
	else *result = kPlainWindowClass;
	return noErr;
}
static NSWindow *active_nonfloating_window(void)
{
	NSWindow *key = NSApp.keyWindow;
	if (key && !([key isKindOfClass:[NSPanel class]] && [(NSPanel *)key isFloatingPanel])) return key;
	return NSApp.mainWindow;
}
static NSWindow *w_ActiveNonFloatingWindow(void)
{
	__block NSWindow *window;
	on_main(^{ window = active_nonfloating_window(); });
	return window;
}
static NSWindow *w_GetNextWindow(void *handle)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return nil;
	NSArray<NSWindow *> *windows = [NSApp orderedWindows];
	NSUInteger index = [windows indexOfObjectIdenticalTo:window];
	return index != NSNotFound && index + 1 < windows.count ? windows[index + 1] : nil;
}
static NSWindow *w_GetFrontWindowOfClass(uint32_t cls, int visible)
{
	for (NSWindow *w in [NSApp orderedWindows]) {
		uint32_t c = 0;
		if (visible && !w.isVisible) continue;
		if (cls == kAllWindowClasses || (!w_GetWindowClass(w, &c) && c == cls)) return w;
	}
	return nil;
}
static OSStatus w_SetThemeWindowBackground(void *handle, int32_t brush, int update)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return paramErr;
	CGColorRef color = NULL;
	OSStatus status = HIThemeBrushCreateCGColor((ThemeBrush)brush, &color);
	if (status == noErr && color) {
		on_main(^{
			window.backgroundColor = [NSColor colorWithCGColor:color];
			if (update) [window.contentView setNeedsDisplay:YES];
		});
		CGColorRelease(color);
	}
	return status;
}

static void w_BringToFront(void *handle) { NSWindow *w = cocoa_window(handle); on_main(^{ [w orderFront:nil]; }); }
static void w_SendBehind(void *handle, void *behind)
{
	NSWindow *w = cocoa_window(handle), *other = cocoa_window(behind);
	on_main(^{
		if (other) [w orderWindow:NSWindowBelow relativeTo:other.windowNumber];
		else [w orderBack:nil];
	});
}

// ---- window groups: a level that their windows share ----
@interface Mac32WindowGroup : NSObject
@property int level;
@property (retain) NSHashTable *windows;
@end
@implementation Mac32WindowGroup
@end
static const void *group_key = &group_key;
static OSStatus w_CreateWindowGroup(uint32_t attributes, void **out)
{
	if (!out) return paramErr;
	Mac32WindowGroup *g = [Mac32WindowGroup new];
	g.level = kCGNormalWindowLevel;
	g.windows = [NSHashTable weakObjectsHashTable];
	*out = g;
	return noErr;
}
static OSStatus w_SetWindowGroup(void *handle, id group)
{
	NSWindow *w = cocoa_window(handle);
	if (!w || ![group isKindOfClass:[Mac32WindowGroup class]]) return paramErr;
	Mac32WindowGroup *g = group, *old = objc_getAssociatedObject(w, group_key);
	[old.windows removeObject:w];
	[g.windows addObject:w];
	objc_setAssociatedObject(w, group_key, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	int level = g.level;
	on_main(^{ w.level = level; });
	return noErr;
}
static OSStatus w_SetWindowGroupLevel(id group, int level)
{
	if (![group isKindOfClass:[Mac32WindowGroup class]]) return paramErr;
	Mac32WindowGroup *g = group;
	g.level = level;
	NSArray *windows = g.windows.allObjects;
	on_main(^{ for (NSWindow *w in windows) w.level = level; });
	return noErr;
}
static id w_GetWindowGroup(void *handle) { return objc_getAssociatedObject(cocoa_window(handle), group_key); }

// app-modal state: Cocoa's modal sessions need a run loop the program does not run
static OSStatus w_BeginAppModalStateForWindow(void *handle) { return cocoa_window(handle) ? noErr : paramErr; }
static OSStatus w_EndAppModalStateForWindow(void *handle) { return cocoa_window(handle) ? noErr : paramErr; }

// HIGetMousePosition: global spaces have the top left origin; window space is
// the window structure, view space the view (both y down)
static OSStatus w_HIGetMousePosition(uint32_t space, id object, float *out)
{
	if (!out) return paramErr;
	__block NSPoint p;
	__block OSStatus status = noErr;
	on_main(^{
		p = [NSEvent mouseLocation];
		switch (space) {
		case kHICoordSpace72DPIGlobal: case kHICoordSpaceScreenPixel:
			p.y = main_height() - p.y;
			break;
		case kHICoordSpaceWindow: {
			NSWindow *w = cocoa_window((void *)object);
			if (!w) { status = paramErr; break; }
			NSRect frame = w.frame;
			p = NSMakePoint(p.x - frame.origin.x, NSMaxY(frame) - p.y);
			break;
		}
		case kHICoordSpaceView: {
			NSView *v = [object isKindOfClass:[NSView class]] ? object : nil;
			if (!v.window) { status = paramErr; break; }
			p = [v convertPoint:[v.window convertPointFromScreen:p] fromView:nil];
			if (!v.isFlipped) p.y = v.bounds.size.height - p.y;
			break;
		}
		default:
			status = paramErr;
		}
	});
	if (status) return status;
	out[0] = (float)p.x;
	out[1] = (float)p.y;
	return noErr;
}


// ---- Cocoa input as Carbon events ----
// 32-bit AppKit sent each mouse and key event through the Carbon event
// dispatcher, so handlers on a window's target (and then the application's)
// saw them; 64-bit AppKit does not. Once a window has a Carbon target, a local
// event monitor makes the Carbon event and sends it to the target of the
// window under the event (the key window for keys), then to the application
// target if the window did not handle it. A handled key event is not passed on.
static UInt32 carbon_modifiers(NSEventModifierFlags f)
{
	UInt32 m = 0;
	if (f & NSEventModifierFlagCommand) m |= cmdKey;
	if (f & NSEventModifierFlagShift) m |= shiftKey;
	if (f & NSEventModifierFlagCapsLock) m |= alphaLock;
	if (f & NSEventModifierFlagOption) m |= optionKey;
	if (f & NSEventModifierFlagControl) m |= controlKey;
	if (f & NSEventModifierFlagFunction) m |= kEventKeyModifierFnMask;
	return m;
}
static char target_key;
static OSStatus send_carbon(NSWindow *w, EventRef e)
{
	// The program may already have freed the window handler's user data.
	if (w && is_disposed(w)) return eventNotHandledErr;
	HIObjectRef object = w ? (HIObjectRef)objc_getAssociatedObject(w, &target_key) : NULL;
	OSStatus s = eventNotHandledErr;
	if (object) s = SendEventToEventTarget(e, HIObjectGetEventTarget(object));
	if (s == eventNotHandledErr) s = SendEventToEventTarget(e, GetApplicationEventTarget());
	return s;
}
static EventRef make_mouse_event(NSEvent *ev, NSWindow *w, UInt32 kind)
{
	EventRef e = NULL;
	if (CreateEvent(NULL, kEventClassMouse, kind, GetCurrentEventTime(), kEventAttributeUserEvent, &e)) return NULL;
	NSPoint p = [NSEvent mouseLocation];
	HIPoint global = { p.x, main_height() - p.y };
	SetEventParameter(e, kEventParamMouseLocation, typeHIPoint, sizeof global, &global);
	if (w) {
		NSRect frame = w.frame;
		HIPoint local = { p.x - frame.origin.x, NSMaxY(frame) - p.y };
		SetEventParameter(e, kEventParamWindowMouseLocation, typeHIPoint, sizeof local, &local);
		WindowRef ref = (WindowRef)w;
		SetEventParameter(e, kEventParamWindowRef, typeWindowRef, sizeof ref, &ref);
	}
	UInt32 mods = carbon_modifiers(ev.modifierFlags);
	SetEventParameter(e, kEventParamKeyModifiers, typeUInt32, sizeof mods, &mods);
	switch (ev.type) {
	case NSEventTypeScrollWheel: {
		CGFloat dy = ev.scrollingDeltaY, dx = ev.scrollingDeltaX;
		if (kind == kEventMouseWheelMoved) {
			EventMouseWheelAxis axis = fabs(dx) > fabs(dy) ? kEventMouseWheelAxisX : kEventMouseWheelAxisY;
			SInt32 d = (SInt32)lround(axis == kEventMouseWheelAxisY ? dy : dx);
			if (!d) d = (axis == kEventMouseWheelAxisY ? dy : dx) > 0 ? 1 : -1;
			SetEventParameter(e, kEventParamMouseWheelAxis, typeMouseWheelAxis, sizeof axis, &axis);
			SetEventParameter(e, kEventParamMouseWheelDelta, typeSInt32, sizeof d, &d);
		} else {
			SInt32 v = (SInt32)lround(dy), h = (SInt32)lround(dx);
			SetEventParameter(e, kEventParamMouseWheelSmoothVerticalDelta, typeSInt32, sizeof v, &v);
			SetEventParameter(e, kEventParamMouseWheelSmoothHorizontalDelta, typeSInt32, sizeof h, &h);
		}
		break;
	}
	default: {
		EventMouseButton button = ev.type == NSEventTypeLeftMouseDown || ev.type == NSEventTypeLeftMouseUp ||
					  ev.type == NSEventTypeLeftMouseDragged ? kEventMouseButtonPrimary
					: ev.type == NSEventTypeRightMouseDown || ev.type == NSEventTypeRightMouseUp ||
					  ev.type == NSEventTypeRightMouseDragged ? kEventMouseButtonSecondary
					: ev.type == NSEventTypeMouseMoved ? 0 : (EventMouseButton)(ev.buttonNumber + 1);
		if (button) SetEventParameter(e, kEventParamMouseButton, typeMouseButton, sizeof button, &button);
		UInt32 chord = (UInt32)NSEvent.pressedMouseButtons;
		SetEventParameter(e, kEventParamMouseChord, typeUInt32, sizeof chord, &chord);
		if (ev.type != NSEventTypeMouseMoved && kind != kEventMouseDragged) {
			UInt32 clicks = (UInt32)ev.clickCount;
			SetEventParameter(e, kEventParamClickCount, typeUInt32, sizeof clicks, &clicks);
		}
		HIPoint delta = { ev.deltaX, ev.deltaY };
		SetEventParameter(e, kEventParamMouseDelta, typeHIPoint, sizeof delta, &delta);
	}
	}
	return e;
}
static EventRef make_key_event(NSEvent *ev, UInt32 kind)
{
	EventRef e = NULL;
	if (CreateEvent(NULL, kEventClassKeyboard, kind, GetCurrentEventTime(), kEventAttributeUserEvent, &e)) return NULL;
	UInt32 mods = carbon_modifiers(ev.modifierFlags), code = ev.keyCode, kbd = LMGetKbdType();
	SetEventParameter(e, kEventParamKeyModifiers, typeUInt32, sizeof mods, &mods);
	if (kind != kEventRawKeyModifiersChanged) {
		SetEventParameter(e, kEventParamKeyCode, typeUInt32, sizeof code, &code);
		SetEventParameter(e, kEventParamKeyboardType, typeUInt32, sizeof kbd, &kbd);
		NSString *s = ev.charactersIgnoringModifiers.length ? ev.charactersIgnoringModifiers : ev.characters;
		unichar u = s.length ? [s characterAtIndex:0] : 0;
		// kEventParamKeyMacCharCodes: the character in Mac Roman (ASCII and control codes as is)
		char c = u < 0x80 ? (char)u : 0;
		if (u >= 0x80) {
			CFStringRef one = CFStringCreateWithCharacters(NULL, &u, 1);
			CFIndex used = 0;
			UInt8 b = 0;
			if (one) CFStringGetBytes(one, CFRangeMake(0, 1), kCFStringEncodingMacRoman, 0, false, &b, 1, &used);
			if (one) CFRelease(one);
			c = (char)b;
		}
		// function keys: Cocoa gives private-use characters, Carbon the function-key code
		if (u >= 0xF700 && u <= 0xF8FF) c = kFunctionKeyCharCode;
		SetEventParameter(e, kEventParamKeyMacCharCodes, typeChar, 1, &c);
		if (ev.characters.length) {
			UniChar buf[8];
			NSUInteger n = MIN(ev.characters.length, (NSUInteger)8);
			[ev.characters getCharacters:buf range:NSMakeRange(0, n)];
			SetEventParameter(e, kEventParamKeyUnicodes, typeUnicodeText, n * sizeof(UniChar), buf);
		}
	}
	return e;
}
static NSEvent *event_to_carbon(NSEvent *ev)
{
	NSWindow *w = ev.window;
	UInt32 kind = 0;
	EventRef e = NULL;
	switch (ev.type) {
	case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown: kind = kEventMouseDown; break;
	case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseUp: kind = kEventMouseUp; break;
	case NSEventTypeMouseMoved: kind = kEventMouseMoved; break;
	case NSEventTypeLeftMouseDragged: case NSEventTypeRightMouseDragged: case NSEventTypeOtherMouseDragged: kind = kEventMouseDragged; break;
	case NSEventTypeScrollWheel: kind = kEventMouseWheelMoved; break;
	case NSEventTypeKeyDown: kind = ev.isARepeat ? kEventRawKeyRepeat : kEventRawKeyDown; break;
	case NSEventTypeKeyUp: kind = kEventRawKeyUp; break;
	case NSEventTypeFlagsChanged: kind = kEventRawKeyModifiersChanged; break;
	default: return ev;
	}
	int key = ev.type == NSEventTypeKeyDown || ev.type == NSEventTypeKeyUp || ev.type == NSEventTypeFlagsChanged;
	if (key) w = NSApp.keyWindow ? NSApp.keyWindow : w;
	if (!w || !objc_getAssociatedObject(w, &target_key)) return ev;	// not a window of the program's Carbon code
	e = key ? make_key_event(ev, kind) : make_mouse_event(ev, w, kind);
	if (!e) return ev;
	OSStatus s = send_carbon(w, e);
	if (ev.type == NSEventTypeScrollWheel) {	// the smooth form too, as on a Mac
		EventRef smooth = make_mouse_event(ev, w, kEventMouseScroll);
		if (smooth) { send_carbon(w, smooth); ReleaseEvent(smooth); }
	}
	ReleaseEvent(e);
	return key && s == noErr ? nil : ev;
}
// Carbon sent a window's handlers kEventWindowBoundsChanged when it moved or
// changed size, whoever moved it, and kEventWindowActivated/Deactivated with
// the key state. Programs keep their own copy of the window's place from these
// (Deus Ex: Human Revolution turns pointer positions into window positions with
// it). They are sent after the call that caused them has returned: the
// program's thread may be waiting in that call.
static void send_window_event(NSWindow *w, UInt32 kind, UInt32 attributes)
{
	if (![w isKindOfClass:[NSWindow class]] || !objc_getAssociatedObject(w, &target_key)) return;
	[w retain];
	dispatch_async(dispatch_get_main_queue(), ^{
		EventRef e = NULL;
		if (objc_getAssociatedObject(w, &target_key) &&
		    !CreateEvent(NULL, kEventClassWindow, kind, GetCurrentEventTime(), kEventAttributeUserEvent, &e)) {
			WindowRef ref = (WindowRef)w;
			SetEventParameter(e, kEventParamDirectObject, typeWindowRef, sizeof ref, &ref);
			if (kind == kEventWindowBoundsChanged) {
				CGRect c = to_carbon(w.frame);
				Rect r = { (short)c.origin.y, (short)c.origin.x, (short)CGRectGetMaxY(c), (short)CGRectGetMaxX(c) };
				SetEventParameter(e, kEventParamAttributes, typeUInt32, sizeof attributes, &attributes);
				SetEventParameter(e, kEventParamCurrentBounds, typeQDRectangle, sizeof r, &r);
			}
			send_carbon(w, e);
			ReleaseEvent(e);
		}
		[w release];
	});
}
static void watch_windows(void)
{
	NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
	[center addObserverForName:NSWindowDidMoveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		send_window_event(n.object, kEventWindowBoundsChanged, kWindowBoundsChangeOriginChanged);
	}];
	[center addObserverForName:NSWindowDidResizeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		send_window_event(n.object, kEventWindowBoundsChanged, kWindowBoundsChangeSizeChanged | kWindowBoundsChangeOriginChanged);
	}];
	[center addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		send_window_event(n.object, kEventWindowActivated, 0);
	}];
	[center addObserverForName:NSWindowDidResignKeyNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		send_window_event(n.object, kEventWindowDeactivated, 0);
	}];
	[center addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		reactivated_until = CFAbsoluteTimeGetCurrent() + 0.5;
		report_activation = 1;
		update_cursor();
	}];
}
static void watch_input(NSWindow *w)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		void (^install)(void) = ^{
			[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
				NSEventMaskRightMouseDown | NSEventMaskRightMouseUp | NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp |
				NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
				NSEventMaskOtherMouseDragged | NSEventMaskScrollWheel | NSEventMaskKeyDown | NSEventMaskKeyUp |
				NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *ev) { return event_to_carbon(ev); }];
		};
		if ([NSThread isMainThread]) install();
		else dispatch_async(dispatch_get_main_queue(), install);
		watch_windows();
	});
	if ([w isKindOfClass:[NSWindow class]]) {
		if ([NSThread isMainThread]) w.acceptsMouseMovedEvents = YES;
		else dispatch_async(dispatch_get_main_queue(), ^{ w.acceptsMouseMovedEvents = YES; });
	}
}

// Wait for and dispatch one Cocoa event on the main thread: what a Carbon
// program waiting in ReceiveNextEvent gets from 32-bit AppKit, where the event
// goes through the Carbon dispatcher (event_to_carbon here). Returns 1 if an
// event came, 0 if none came in time, -1 off the main thread (nothing done).
int mac32_dispatch_cocoa_event(double timeout)
{
	if (![NSThread isMainThread]) return -1;
	@autoreleasepool {
		NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:timeout]
						    inMode:NSDefaultRunLoopMode dequeue:YES];
		if (ev) [NSApp sendEvent:ev];
		// nextEvent can process focus changes even when it returns nil.
		update_cursor();
		return ev != nil;
	}
}

// ---- event targets: HIObjects that stand for a window or view ----
static OSStatus target_lifecycle(EventHandlerCallRef call, EventRef event, void *context)
{
	if (GetEventKind(event) == kEventHIObjectConstruct)
		return SetEventParameter(event, kEventParamHIObjectInstance, typeVoidPtr, sizeof context, &context);
	return noErr;
}
static EventTargetRef carbon_target(id owner)
{
	if (!owner) return NULL;
	HIObjectRef object = (HIObjectRef)objc_getAssociatedObject(owner, &target_key);
	if (!object) {
		static dispatch_once_t once;
		static OSStatus status;
		CFStringRef class_id = CFSTR("com.khesin.mac32.CarbonWindowTarget");
		dispatch_once(&once, ^{
			const EventTypeSpec types[] = {
				{kEventClassHIObject, kEventHIObjectConstruct},
				{kEventClassHIObject, kEventHIObjectDestruct},
			};
			status = HIObjectRegisterSubclass(class_id, NULL, 0, target_lifecycle, 2, types, NULL, NULL);
		});
		if (status != noErr || HIObjectCreate(class_id, NULL, &object) != noErr) return NULL;
		objc_setAssociatedObject(owner, &target_key, (id)object, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		CFRelease(object);
		if ([owner isKindOfClass:[NSWindow class]]) watch_input(owner);
	}
	return HIObjectGetEventTarget(object);
}
static EventTargetRef w_GetWindowEventTarget(void *handle) { return carbon_target(cocoa_window(handle)); }
static EventTargetRef w_GetControlEventTarget(id control)
{
	return [control isKindOfClass:[NSView class]] ? carbon_target(control) : NULL;
}

// ---- window properties ----
static NSMutableDictionary *properties(id owner)
{
	static char key;
	NSMutableDictionary *values = objc_getAssociatedObject(owner, &key);
	if (!values) {
		values = [NSMutableDictionary dictionary];
		objc_setAssociatedObject(owner, &key, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return values;
}
static NSNumber *property_id(uint32_t creator, uint32_t tag) { return @(((uint64_t)creator << 32) | tag); }
static OSStatus w_SetWindowProperty(void *handle, uint32_t creator, uint32_t tag, uint32_t size, const void *data)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return paramErr;
	if (size && !data) return paramErr;
	properties(window)[property_id(creator, tag)] = [NSData dataWithBytes:data length:size];
	return noErr;
}
static OSStatus w_GetWindowProperty(void *handle, uint32_t creator, uint32_t tag, uint32_t capacity,
				    uint32_t *size, void *data)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return paramErr;
	NSData *value = properties(window)[property_id(creator, tag)];
	if (!value) return errWindowPropertyNotFound;
	if (size) *size = (uint32_t)value.length;
	if (!capacity) return data && value.length ? paramErr : noErr;
	if (!data) return paramErr;
	size_t count = capacity < value.length ? capacity : value.length;
	if (count) memcpy(data, value.bytes, count);
	return noErr;
}
static OSStatus w_GetWindowPropertySize(void *handle, uint32_t creator, uint32_t tag, uint32_t *size)
{
	if (!size) return paramErr;
	return w_GetWindowProperty(handle, creator, tag, 0, size, NULL);
}
static OSStatus w_RemoveWindowProperty(void *handle, uint32_t creator, uint32_t tag)
{
	NSWindow *window = cocoa_window(handle);
	if (!window) return paramErr;
	[properties(window) removeObjectForKey:property_id(creator, tag)];
	return noErr;
}

static struct hfn carbon_windows_fns[] = {
	G("_HIWindowCreate", w_HIWindowCreate, "i:uppupO"), G("_CreateNewWindow", w_CreateNewWindow, "i:uupO"),
	G("_DisposeWindow", w_DisposeWindow, "v:o"),
	G("_ShowWindow", w_ShowWindow, "v:o"), G("_HideWindow", w_HideWindow, "v:o"), G("_SelectWindow", w_SelectWindow, "v:o"),
	G("_IsWindowVisible", w_IsWindowVisible, "b:o"), G("_IsWindowActive", w_IsWindowActive, "b:o"),
	G("_IsWindowCollapsed", w_IsWindowCollapsed, "b:o"), G("_IsWindowCollapsable", w_IsWindowCollapsable, "b:o"),
	G("_SetWindowAlpha", w_SetWindowAlpha, "i:of"), G("_SetWindowTitleWithCFString", w_SetWindowTitleWithCFString, "i:oo"),
	G("_HIWindowGetBounds", w_HIWindowGetBounds, "i:ouur"), G("_HIWindowSetBounds", w_HIWindowSetBounds, "i:ouup"),
	G("_MoveWindow", w_MoveWindow, "v:oiiB"), G("_MoveWindowStructure", w_MoveWindowStructure, "i:oii"),
	G("_RepositionWindow", w_RepositionWindow, "i:oou"),
	G("_SetWindowResizeLimits", w_SetWindowResizeLimits, "i:opp"), G("_GetWindowResizeLimits", w_GetWindowResizeLimits, "i:opp"),
	G("_HIWindowTestAttribute", w_HIWindowTestAttribute, "b:oi"),
	G("_HIWindowChangeAttributes", w_HIWindowChangeAttributes, "i:opp"),
	G("_ChangeWindowAttributes", w_ChangeWindowAttributes, "i:ouu"), G("_GetWindowAttributes", w_GetWindowAttributes, "i:op"),
	G("_SetWindowContentColor", w_SetWindowContentColor, "i:op"), G("_SetPortWindowPort", w_SetPortWindowPort, "v:o"),
	G("_HIViewSetNeedsDisplay", w_HIViewSetNeedsDisplay, "i:oB"), G("_HIViewSetNeedsDisplayInRegion", w_HIViewSetNeedsDisplayInRegion, "i:opB"),
	G("_HIViewGetWindow", w_HIViewGetWindow, "o:o"), G("_HIViewGetSuperview", w_HIViewGetSuperview, "o:o"),
	G("_HIViewGetBounds", w_HIViewGetBounds, "i:or"), G("_HIViewGetFrame", w_HIViewGetFrame, "i:or"),
	G("_BringToFront", w_BringToFront, "v:o"), G("_SendBehind", w_SendBehind, "v:oo"),
	G("_CreateWindowGroup", w_CreateWindowGroup, "i:uO"), G("_SetWindowGroup", w_SetWindowGroup, "i:oo"),
	G("_SetWindowGroupLevel", w_SetWindowGroupLevel, "i:oi"), G("_GetWindowGroup", w_GetWindowGroup, "o:o"),
	G("_BeginAppModalStateForWindow", w_BeginAppModalStateForWindow, "i:o"),
	G("_EndAppModalStateForWindow", w_EndAppModalStateForWindow, "i:o"),
	G("_HIGetMousePosition", w_HIGetMousePosition, "i:uop"),
	G("_HICocoaViewCreate", w_HICocoaViewCreate, "i:ouO"),
	G("_HICocoaViewGetView", w_HICocoaViewGetView, "o:o"), G("_HICocoaViewSetView", w_HICocoaViewSetView, "i:oo"), G("_HIViewSetFrame", w_HIViewSetFrame, "i:op"),
	G("_HIViewAddSubview", w_HIViewAddSubview, "i:oo"), G("_HIViewRemoveFromSuperview", w_HIViewRemoveFromSuperview, "i:o"),
	G("_HIViewSetID", w_HIViewSetID, "i:oui"), G("_HIViewFindByID", w_HIViewFindByID, "i:ouiO"),
	G("_HIViewGetLayoutInfo", w_HIViewGetLayoutInfo, "i:op"), G("_HIViewSetLayoutInfo", w_HIViewSetLayoutInfo, "i:op"),
	D("_kHIViewWindowContentID", 8, init_content_id), D("_kHIViewWindowGrowBoxID", 8, init_grow_box_id),
	G("_HIWindowChangeAvailability", w_HIWindowChangeAvailability, "i:ouu"),
	G("_HIWindowGetGreatestAreaDisplay", w_HIWindowGetGreatestAreaDisplay, "i:ouupr"),
	G("_HIWindowFindAtLocation", w_HIWindowFindAtLocation, "i:puuuOpp"),
	G("_HIWindowFlush", w_HIWindowFlush, "i:o"), G("_HIViewGetRoot", w_HIViewGetRoot, "o:o"),
	G("_HIViewSetSubviewsNeedDisplayInShape", w_HIViewSetSubviewsNeedDisplayInShape, "i:oo"),
	G("_DisableScreenUpdates", w_DisableScreenUpdates, "i:"), G("_EnableScreenUpdates", w_EnableScreenUpdates, "i:"),
	G("_GetWindowClass", w_GetWindowClass, "i:op"), G("_ActiveNonFloatingWindow", w_ActiveNonFloatingWindow, "o:"),
	G("_GetNextWindow", w_GetNextWindow, "o:o"), G("_GetFrontWindowOfClass", w_GetFrontWindowOfClass, "o:uB"),
	G("_SetThemeWindowBackground", w_SetThemeWindowBackground, "i:oiB"),
	G("_GetWindowEventTarget", w_GetWindowEventTarget, "o:o"), G("_GetControlEventTarget", w_GetControlEventTarget, "o:o"),
	G("_SetWindowProperty", w_SetWindowProperty, "i:ouuup"), G("_GetWindowProperty", w_GetWindowProperty, "i:ouuupp"),
	G("_GetWindowPropertySize", w_GetWindowPropertySize, "i:ouup"), G("_RemoveWindowProperty", w_RemoveWindowProperty, "i:ouu"),
};

void thunks_carbon_windows_init(void)
{
	REGISTER(carbon_windows_fns);
	SEL sel = sel_registerName("initWithWindowRef:");
	Method m = class_getInstanceMethod([NSWindow class], sel);
	if (m) original_init_with_window_ref = method_setImplementation(m, (IMP)init_with_window_ref);
	else class_addMethod([NSWindow class], sel, (IMP)init_with_window_ref, "@@:^v");
}
