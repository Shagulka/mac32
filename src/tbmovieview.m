// NSMovie and NSMovieView, which AppKit dropped with 32-bit QuickTime, on top
// of a guest copy of QuickTime 7 (see toolbox.c). The movie and its controller
// draw into an offscreen port of ours; the view shows that port's pixels.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include "toolbox.h"

uint32_t tb_port_make(int w, int h);
void tb_port_resize(g32 tok, int w, int h);
CGImageRef tb_port_image(g32 tok);
uint32_t tb_port_gen(g32 tok);
void tb_port_free(g32 tok);
void tb_mouse_in(NSView *v, g32 port);	// where GetMouse measures from

// a routine of the guest's QuickTime
static uint32_t qt(const char *name, int n, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e)
{
	g32 f = macho_find_any(name);
	if (!f) { LOG("QuickTime lacks %s\n", name); return 0; }
	return gcall(f, n, a, b, c, d, e);
}
#define QT(name, n, ...) qt(name, n, (uint32_t[5]){ __VA_ARGS__ }[0], (uint32_t[5]){ __VA_ARGS__ }[1], (uint32_t[5]){ __VA_ARGS__ }[2], (uint32_t[5]){ __VA_ARGS__ }[3], (uint32_t[5]){ __VA_ARGS__ }[4])

@interface M32MovieBox : NSObject { @public uint32_t movie; BOOL own; }
@end
@implementation M32MovieBox
- (void)dealloc { if (own && movie) QT("_DisposeMovie", 1, movie); [super dealloc]; }
@end

static char box_key;
static M32MovieBox *box(NSMovie *m)
{
	M32MovieBox *b = m ? objc_getAssociatedObject(m, &box_key) : nil;
	if (m && !b) { b = [[M32MovieBox new] autorelease]; objc_setAssociatedObject(m, &box_key, b, OBJC_ASSOCIATION_RETAIN); }
	return b;
}
// The class is still in AppKit, hollow. Pointers to a guest Movie go through
// as plain numbers, so nothing wraps them.
#pragma clang diagnostic ignored "-Wobjc-protocol-method-implementation"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@implementation NSMovie (M32)
- (id)initWithMovie:(unsigned)movie
{
	self = ((id (*)(id, SEL))class_getMethodImplementation(NSObject.class, @selector(init)))(self, @selector(init));
	M32MovieBox *b = box(self);
	b->movie = movie;
	b->own = YES;
	return self;
}
- (unsigned)QTMovie { return box(self)->movie; }
- (NSURL *)URL { return nil; }
+ (BOOL)canInitWithPasteboard:(NSPasteboard *)p { (void)p; return NO; }
@end

// One port to a window, as Mac OS had it: a program may ask for the window's
// port and place the controller in it by itself (MPEG Streamclip does).
static char port_key;
@interface M32Port : NSObject { @public uint32_t tok; }
@end
@implementation M32Port
- (void)dealloc { tb_port_free(tok); [super dealloc]; }
@end
static uint32_t window_port(NSWindow *w, BOOL make)
{
	M32Port *p = w ? objc_getAssociatedObject(w, &port_key) : nil;
	if (!p && w && make) {
		p = [[M32Port new] autorelease];
		p->tok = tb_port_make(16, 16);
		objc_setAssociatedObject(w, &port_key, p, OBJC_ASSOCIATION_RETAIN);
	}
	return p ? p->tok : 0;
}
static void t_GetWindowPort(uint32_t *args, struct hres *r)
{
	for (NSWindow *w in NSApp.windows) {
		uint32_t t = window_port(w, NO);
		if (t && (hobj_wrap(w.windowRef) == A(0) || A(0) == t)) { RET(t); return; }
	}
	RET(0);
}
// The movie controller asks for its port's window and draws its bar only if
// there is one. The port's own number stands for the window.
static NSWindow *port_window(uint32_t t)
{
	for (NSWindow *w in NSApp.windows)
		if (t && window_port(w, NO) == t) return w;
	return nil;
}
static void t_GetWindowFromPort(uint32_t *args, struct hres *r) { RET(port_window(A(0)) ? A(0) : 0); }
static void t_IsValidWindowPtr(uint32_t *args, struct hres *r) { RET(port_window(A(0)) != nil); }
static void t_IsWindowVisible(uint32_t *args, struct hres *r) { RET(port_window(A(0)).visible); }
static void t_IsWindowHilited(uint32_t *args, struct hres *r) { RET(port_window(A(0)).keyWindow); }
static void t_FrontWindow(uint32_t *args, struct hres *r) { (void)args; RET(window_port(NSApp.keyWindow, NO)); }
static void t_GetWindowRegion(uint32_t *args, struct hres *r)		// (window, which, region): the whole port
{
	extern void tb_port_region(g32 tok, g32 rgn);
	tb_port_region(A(0), A(2));
	RET(0);
}
static void t_SetPortWindowPort(uint32_t *args, struct hres *r) { extern void tb_set_port(g32 tok); (void)r; tb_set_port(A(0)); }
static void t_none(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static struct hfn tbmovieview[] = {
	R("_SetPortWindowPort", t_SetPortWindowPort), R("_BeginUpdate", t_none), R("_EndUpdate", t_none),
	R("_GetWindowRegion", t_GetWindowRegion), R("_InvalWindowRgn", t_none), R("_ValidWindowRgn", t_none), R("_InvalWindowRect", t_none), R("_ValidWindowRect", t_none),
	R("_InstallReceiveHandler", t_none), R("_InstallTrackingHandler", t_none), R("_RemoveReceiveHandler", t_none), R("_RemoveTrackingHandler", t_none),
	R("_GetWindowPort", t_GetWindowPort), R("_GetWindowFromPort", t_GetWindowFromPort), R("_IsValidWindowPtr", t_IsValidWindowPtr),
	R("_IsWindowVisible", t_IsWindowVisible), R("_IsWindowHilited", t_IsWindowHilited), R("_FrontWindow", t_FrontWindow),
	R("_FrontNonFloatingWindow", t_FrontWindow), R("_ActiveNonFloatingWindow", t_FrontWindow),
};

@interface NSMovieView : NSView
{
	NSView *_pane;
	NSRect _at;
	NSMovie *_movie;
	uint32_t _mc, _port, _gen;
	NSTimer *_timer;
	BOOL _shows, _editable, _tracking;
	float _volume;
	int _loop;
}
- (void)m32show:(NSView *)v;
@end

// QuickTime painted on the window itself, over whatever the view had drawn, and
// a program may replace drawRect:. So the picture sits in a pane above the view.
@interface M32Pane : NSView
@end
@implementation M32Pane
- (NSView *)hitTest:(NSPoint)p { (void)p; return nil; }
- (void)drawRect:(NSRect)r { (void)r; [(NSMovieView *)self.superview m32show:self]; }
@end

@implementation NSMovieView
- (void)m32start
{
	_shows = YES;
	_volume = 1;
	_pane = [[M32Pane alloc] initWithFrame:self.bounds];
	_pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	[self addSubview:_pane];
	[_pane release];
}
- (id)initWithFrame:(NSRect)f { if ((self = [super initWithFrame:f])) [self m32start]; return self; }
- (id)initWithCoder:(NSCoder *)c
{
	if ((self = [super initWithCoder:c])) {
		[self m32start];
		if ([c containsValueForKey:@"NSControllerVisible"]) _shows = [c decodeBoolForKey:@"NSControllerVisible"];
	}
	return self;
}
- (void)m32drop
{
	[_timer invalidate];
	_timer = nil;
	if (_mc) QT("_DisposeMovieController", 1, _mc);
	_mc = 0;
}
- (void)dealloc
{
	[self m32drop];
	[_movie release];
	[super dealloc];
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isOpaque { return NO; }

// the view's place in the window's port, from the top left
- (NSRect)m32where
{
	NSView *c = self.window.contentView;
	NSRect r = [self convertRect:self.bounds toView:c];
	if (!c.isFlipped) r.origin.y = NSHeight(c.bounds) - NSMaxY(r);
	return NSIntegralRect(r);
}
- (g32)m32rect			// as a Rect the guest can read
{
	NSRect r = [self m32where];
	g32 q = gcalloc(1, 8);
	P16(q) = (uint16_t)(int16_t)r.origin.y;
	P16(q + 2) = (uint16_t)(int16_t)r.origin.x;
	P16(q + 4) = (uint16_t)(int16_t)NSMaxY(r);
	P16(q + 6) = (uint16_t)(int16_t)NSMaxX(r);
	return q;
}
- (void)m32fit
{
	_port = window_port(self.window, YES);
	if (!_port) return;
	NSSize s = self.window.contentView.frame.size;
	tb_port_resize(_port, MAX((int)s.width, 1), MAX((int)s.height, 1));
	_at = [self m32where];
	if (!_mc) return;
	g32 q = [self m32rect];
	QT("_MCSetControllerPort", 2, _mc, _port);
	QT("_MCSetControllerBoundsRect", 2, _mc, q);
	gfree(q);
	QT("_MCDraw", 2, _mc, 0);
	self.needsDisplay = YES;
	_pane.needsDisplay = YES;
}
- (void)m32tick:(NSTimer *)t
{
	(void)t;
	if (!_mc) return;
	if (!NSEqualRects(_at, [self m32where]) || _port != window_port(self.window, NO)) [self m32fit];
	QT("_MCIdle", 1, _mc);
	// codecs write straight into the port, so the movie time counts too
	uint32_t g = tb_port_gen(_port) + QT("_GetMovieTime", 2, box(_movie)->movie, 0) * 31;
	if (g != _gen) { _gen = g; _pane.needsDisplay = YES; }
}
- (void)setMovie:(NSMovie *)m
{
	[m retain];
	[self m32drop];
	[_movie release];
	_movie = m;
	uint32_t movie = m ? box(m)->movie : 0;
	if (movie) {
		extern void tb_set_port(g32 tok);
		[self m32fit];
		tb_set_port(_port);
		QT("_SetMovieGWorld", 3, movie, _port, 0);
		QT("_SetMovieActive", 2, movie, 1);
		g32 q = [self m32rect];
		_mc = QT("_NewMovieController", 3, movie, q, 1 | 2 | (_shows ? 0 : 8));	// top left, scaled to fit
		gfree(q);
		LOG("NSMovieView: movie %#x, controller %#x\n", movie, _mc);
		if (_mc) {
			if (_editable) QT("_MCEnableEditing", 2, _mc, 1);
			_timer = [NSTimer timerWithTimeInterval:1 / 60.0 target:self selector:@selector(m32tick:) userInfo:nil repeats:YES];
			[NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
		}
	}
	[self m32fit];
}
- (NSMovie *)movie { return _movie; }
- (unsigned)movieController { return _mc; }
- (NSRect)movieRect
{
	NSRect b = self.bounds;
	if (_shows) { b.origin.y += 16; b.size.height -= 16; }
	return b;
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; if (_port) [self m32fit]; }
- (void)drawRect:(NSRect)r { (void)r; if (_mc) QT("_MCDraw", 2, _mc, 0); }
- (void)m32show:(NSView *)v		// the pane: the port's picture where the controller is
{
	CGImageRef im = _mc ? tb_port_image(_port) : NULL;
	if (!im) return;
	g32 q = gcalloc(1, 8);
	QT("_MCGetControllerBoundsRect", 2, _mc, q);
	CGRect c = CGRectMake((int16_t)P16(q + 2), (int16_t)P16(q), (int16_t)P16(q + 6) - (int16_t)P16(q + 2), (int16_t)P16(q + 4) - (int16_t)P16(q));
	gfree(q);
	CGRect at = NSRectToCGRect([self m32where]);
	c = CGRectIntersection(c, at);
	CGImageRef part = CGRectIsEmpty(c) ? NULL : CGImageCreateWithImageInRect(im, c);
	if (part) CGContextDrawImage(NSGraphicsContext.currentContext.CGContext, CGRectMake(c.origin.x - at.origin.x, CGRectGetMaxY(at) - CGRectGetMaxY(c), c.size.width, c.size.height), part);
	CGImageRelease(part);
	CGImageRelease(im);
}
- (uint32_t)m32do:(int)action with:(uint32_t)p { return _mc ? QT("_MCDoAction", 3, _mc, (uint32_t)action, p) : 0; }
- (BOOL)m32get:(int)action		// a Boolean the controller keeps
{
	g32 q = gcalloc(1, 4);
	[self m32do:action with:q];
	BOOL b = P8(q) != 0;
	gfree(q);
	return b;
}
- (float)rate
{
	return _movie && box(_movie)->movie ? (int32_t)QT("_GetMovieRate", 1, box(_movie)->movie) / 65536.0f : 0;
}
- (void)setRate:(float)f { [self m32do:8 with:(uint32_t)(int32_t)(f * 65536)]; }		// mcActionPlay
- (void)start:(id)s { (void)s; [self m32do:8 with:0x10000]; }
- (void)stop:(id)s { (void)s; [self m32do:8 with:0]; }
- (BOOL)isPlaying { return self.rate != 0; }
- (void)m32go:(const char *)f { if (_mc) { [self stop:nil]; QT(f, 1, box(_movie)->movie); QT("_MCMovieChanged", 2, _mc, box(_movie)->movie); } }
- (void)gotoBeginning:(id)s { (void)s; [self m32go:"_GoToBeginningOfMovie"]; }
- (void)gotoEnd:(id)s { (void)s; [self m32go:"_GoToEndOfMovie"]; }
- (void)gotoPosterFrame:(id)s { [self gotoBeginning:s]; }
- (void)stepForward:(id)s { (void)s; [self m32do:18 with:1]; }				// mcActionStep
- (void)stepBack:(id)s { (void)s; [self m32do:18 with:(uint32_t)-1]; }
- (float)volume { return _volume; }
- (void)setVolume:(float)v { _volume = v; [self m32do:14 with:(uint32_t)(int32_t)(v * 256)]; }	// mcActionSetVolume
- (BOOL)isMuted { return _volume < 0; }
- (void)setMuted:(BOOL)m { if (m != self.isMuted) self.volume = -_volume; }
- (int)loopMode { return _loop; }
- (void)setLoopMode:(int)m { _loop = m; [self m32do:21 with:m != 0]; [self m32do:23 with:m == 2]; }
- (void)setPlaysSelectionOnly:(BOOL)f { [self m32do:32 with:f]; }
- (BOOL)playsSelectionOnly { return [self m32get:33]; }
- (void)setPlaysEveryFrame:(BOOL)f { [self m32do:38 with:f]; }
- (BOOL)playsEveryFrame { return [self m32get:39]; }
- (void)setEditable:(BOOL)e { _editable = e; if (_mc) QT("_MCEnableEditing", 2, _mc, e); }
- (BOOL)isEditable { return _editable; }
- (BOOL)isControllerVisible { return _shows; }
- (void)showController:(BOOL)on adjustingSize:(BOOL)adj
{
	if (adj && on != _shows) [super setFrameSize:NSMakeSize(NSWidth(self.frame), NSHeight(self.frame) + (on ? 16 : -16))];
	_shows = on;
	if (_mc) QT("_MCSetVisible", 2, _mc, on);
	[self m32fit];
}
- (NSSize)sizeForMagnification:(float)m
{
	g32 q = gcalloc(1, 8);
	if (_movie) QT("_GetMovieNaturalBoundsRect", 2, box(_movie)->movie, q);
	NSSize s = NSMakeSize((int16_t)P16(q + 6) * m, (int16_t)P16(q + 4) * m + (_shows ? 16 : 0));
	gfree(q);
	return s;
}
- (void)resizeWithMagnification:(float)m { [self setFrameSize:[self sizeForMagnification:m]]; }
- (void)m32edit:(const char *)f { if (_mc) { uint32_t cut = QT(f, 1, _mc); if (cut) QT("_PutMovieOnScrap", 2, cut, 0); if (cut) QT("_DisposeMovie", 1, cut); } }
- (void)cut:(id)s { (void)s; [self m32edit:"_MCCut"]; }
- (void)copy:(id)s { (void)s; [self m32edit:"_MCCopy"]; }
- (void)paste:(id)s { (void)s; if (_mc) QT("_MCPaste", 2, _mc, 0); }
- (void)clear:(id)s { (void)s; if (_mc) QT("_MCClear", 1, _mc); }
- (void)delete:(id)s { [self clear:s]; }
- (void)undo:(id)s { (void)s; if (_mc) QT("_MCUndo", 1, _mc); }

- (void)mouseDown:(NSEvent *)e
{
	if (!_mc) { [super mouseDown:e]; return; }
	[self.window makeFirstResponder:self];
	NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
	int16_t h = (int16_t)(p.x + _at.origin.x), v = (int16_t)(NSHeight(self.bounds) - p.y + _at.origin.y);
	uint32_t mods = (e.modifierFlags & NSEventModifierFlagShift ? 0x200 : 0) | (e.modifierFlags & NSEventModifierFlagOption ? 0x800 : 0) | (e.modifierFlags & NSEventModifierFlagCommand ? 0x100 : 0) | (e.modifierFlags & NSEventModifierFlagControl ? 0x1000 : 0);
	tb_mouse_in(self.window.contentView, _port);		// the controller follows the mouse itself until the button is up
	QT("_MCClick", 5, _mc, _port, (uint32_t)(uint16_t)v | (uint32_t)(uint16_t)h << 16, (uint32_t)(e.timestamp * 60), mods);
	tb_mouse_in(nil, 0);
	_pane.needsDisplay = YES;
}
- (void)keyDown:(NSEvent *)e
{
	unichar c = e.characters.length ? [e.characters characterAtIndex:0] : 0;
	uint32_t k = c == NSLeftArrowFunctionKey ? 28 : c == NSRightArrowFunctionKey ? 29 : c == NSUpArrowFunctionKey ? 30 : c == NSDownArrowFunctionKey ? 31 : c;
	if (!_mc || k > 127 || !QT("_MCKey", 3, _mc, k, 0)) [super keyDown:e];
}
@end
void thunks_tbmovieview_init(void) { if (macho_quicktime_root()) OVERRIDE(tbmovieview); }
