#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/AudioHardwareDeprecated.h>
// Calls from programs built for Mac OS X 10.4-10.6: the old crt1 start-up
// hooks, global errno/tzname, gzip, CoreGraphics images, ColorSync and
// assorted CoreServices calls (first case: OpenTTD 1.1).
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <zlib.h>
#include <pthread.h>
#include <limits.h>
#include <ffi/ffi.h>
#include <langinfo.h>
#include <mach-o/arch.h>
#include <xlocale.h>
#include <wchar.h>
#include <wctype.h>
#include <runetype.h>
#include <libgen.h>
#include <semaphore.h>
#include <poll.h>
#include <net/if.h>
#include <arpa/inet.h>
#include <sys/uio.h>
#include <sys/time.h>
#include <sys/utsname.h>
#include <sys/resource.h>
#include <sys/mman.h>
#include <syslog.h>
#include <signal.h>
#include <dirent.h>
#include <termios.h>
#include <sys/statvfs.h>
#include <ifaddrs.h>
#include <netdb.h>
#include <sys/socket.h>
#include "thunks.h"

#define U32(a) (*(uint32_t *)G2H(a))
static float F32(uint32_t w) { float f; memcpy(&f, &w, 4); return f; }

// ---- crt1 and libgcc of the 10.4 era -----------------------------------------
// crt1 calls *mach_init_routine and *_cthread_init_routine if they are set.
static void init_zero_ptr(g32 a) { U32(a) = 0; }
// keymgr: a handful of process-wide pointers old libgcc keeps for its unwinder
static g32 keymgr[16];
static pthread_mutex_t keymgr_lk = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
static void t_keymgr_get_and_lock(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&keymgr_lk);
	RET(A(0) < 16 ? keymgr[A(0)] : 0);
}
static void t_keymgr_get_and_lock_2(uint32_t *args, struct hres *r)	// (key, int *err)
{
	pthread_mutex_lock(&keymgr_lk);
	if (A(1)) U32(A(1)) = 0;
	RET(A(0) < 16 ? keymgr[A(0)] : 0);
}
static void t_keymgr_set_and_unlock(uint32_t *args, struct hres *r)
{
	if (A(0) < 16) keymgr[A(0)] = A(1);
	pthread_mutex_unlock(&keymgr_lk);
	RET(0);
}
static void t_nothing(uint32_t *args, struct hres *r) { (void)args; (void)r; }

// global errno (pre-threads code) and tzname: snapshots, not live values
static void init_errno(g32 a) { U32(a) = 0; }
static void init_tzname(g32 a)
{
	tzset();
	U32(a) = gstrdup(tzname[0]);
	U32(a + 4) = gstrdup(tzname[1]);
}

// ---- libc odds and ends ---------------------------------------------------------
static const char *w_nl_langinfo(int item) { return nl_langinfo(item); }
static const char *w_strsignal(int s) { return strsignal(s); }
// NXGetLocalArchInfo: {name, cputype, cpusubtype, byteorder, description}
static void t_NXGetLocalArchInfo(uint32_t *args, struct hres *r)
{
	(void)args;
	static g32 info;
	if (!info) {
		info = gcalloc(1, 20);
		U32(info) = gstrdup("i386");
		U32(info + 4) = CPU_TYPE_I386;
		U32(info + 8) = CPU_SUBTYPE_I386_ALL;
		U32(info + 12) = NX_LittleEndian;
		U32(info + 16) = gstrdup("Intel 80x86");
	}
	RET(info);
}

// ---- network lists, rebuilt in 32-bit layout --------------------------------------
static g32 copy_sockaddr(const struct sockaddr *sa)
{
	if (!sa) return 0;
	uint32_t n = sa->sa_len ? sa->sa_len : sizeof(struct sockaddr);
	g32 g = gmalloc(n);
	memcpy(G2H(g), sa, n);
	return g;
}
// struct ifaddrs (i386): next, name, flags, addr, netmask, dstaddr, data
static void t_getifaddrs(uint32_t *args, struct hres *r)
{
	struct ifaddrs *h;
	if (getifaddrs(&h)) { RET(-1); return; }
	g32 head = 0, *link = &head;
	for (struct ifaddrs *i = h; i; i = i->ifa_next) {
		g32 g = gcalloc(1, 28);
		U32(g + 4) = gstrdup(i->ifa_name);
		U32(g + 8) = i->ifa_flags;
		U32(g + 12) = copy_sockaddr(i->ifa_addr);
		U32(g + 16) = copy_sockaddr(i->ifa_netmask);
		U32(g + 20) = copy_sockaddr(i->ifa_dstaddr);
		*link = g;
		link = (g32 *)G2H(g);
	}
	freeifaddrs(h);
	U32(A(0)) = head;
	RET(0);
}
static void t_freeifaddrs(uint32_t *args, struct hres *r)
{
	(void)r;
	for (g32 g = A(0), n; g; g = n) {
		n = U32(g);
		for (int k = 1; k <= 5; k++) if (k != 2) gfree(U32(g + 4 * k));
		gfree(g);
	}
}
// struct addrinfo (i386): flags, family, socktype, protocol, addrlen, canonname, addr, next
static void t_getaddrinfo(uint32_t *args, struct hres *r)
{
	struct addrinfo hints, *hp = NULL, *res;
	if (A(2)) {
		uint32_t *h = G2H(A(2));
		memset(&hints, 0, sizeof hints);
		hints.ai_flags = (int)h[0]; hints.ai_family = (int)h[1];
		hints.ai_socktype = (int)h[2]; hints.ai_protocol = (int)h[3];
		hp = &hints;
	}
	int rc = getaddrinfo(A(0) ? G2H(A(0)) : NULL, A(1) ? G2H(A(1)) : NULL, hp, &res);
	if (rc) { RET(rc); return; }
	g32 head = 0, *link = &head;
	for (struct addrinfo *i = res; i; i = i->ai_next) {
		g32 g = gcalloc(1, 32);
		U32(g) = (uint32_t)i->ai_flags; U32(g + 4) = (uint32_t)i->ai_family;
		U32(g + 8) = (uint32_t)i->ai_socktype; U32(g + 12) = (uint32_t)i->ai_protocol;
		U32(g + 16) = i->ai_addrlen;
		U32(g + 20) = i->ai_canonname ? gstrdup(i->ai_canonname) : 0;
		U32(g + 24) = copy_sockaddr(i->ai_addr);
		*link = g;
		link = (g32 *)G2H(g + 28);
	}
	freeaddrinfo(res);
	U32(A(3)) = head;
	RET(0);
}
static void t_freeaddrinfo(uint32_t *args, struct hres *r)
{
	(void)r;
	for (g32 g = A(0), n; g; g = n) {
		n = U32(g + 28);
		gfree(U32(g + 20));
		gfree(U32(g + 24));
		gfree(g);
	}
}
static int w_getnameinfo(const struct sockaddr *sa, uint32_t salen, char *host, uint32_t hl, char *serv, uint32_t sl, int fl)
{
	return getnameinfo(sa, salen, host, hl, serv, sl, fl);
}
static const char *w_gai_strerror(int e) { return gai_strerror(e); }

// ---- zlib's gz* API on a host gzFile ------------------------------------------------
static gzFile w_gzdopen(int fd, const char *mode) { return gzdopen(fd, mode); }
static gzFile w_gzopen(const char *path, const char *mode) { return gzopen(path, mode); }
static int w_gzread(gzFile f, void *b, uint32_t n) { return gzread(f, b, n); }
static int w_gzwrite(gzFile f, const void *b, uint32_t n) { return gzwrite(f, b, n); }
static int w_gzclose(gzFile f) { return gzclose(f); }
static const char *w_gzerror(gzFile f, int *e) { return gzerror(f, e); }
static const char *w_zlibVersion(void) { return zlibVersion(); }

// ---- CoreFoundation / File Manager ---------------------------------------------------
static CFURLRef w_CFURLCreateFromFileSystemRepresentation(void *a, const uint8_t *p, int n, int dir)
{
	(void)a;
	return CFURLCreateFromFileSystemRepresentation(NULL, p, n, (dir & 0xff) != 0);
}
static int w_CFURLGetFSRef(CFURLRef u, FSRef *ref) { return CFURLGetFSRef(u, ref); }
static int w_FSRefMakePath(const FSRef *ref, uint8_t *p, uint32_t max) { return FSRefMakePath(ref, p, max); }
static int w_FSCompareFSRefs(const FSRef *a, const FSRef *b) { return FSCompareFSRefs(a, b); }
// ---- FSSpec stand-in ----------------------------------------------------------------------
// 64-bit macOS has no FSSpec, but old programs still hand one from
// FSGetCatalogInfo to QuickTime (OpenMovieFile) or back to FSpMakeFSRef. mac32
// fills the guest's FSSpec with a token that names a path on the host:
//   i386 FSSpec (pack 2, 70 bytes): vRefNum SInt16 @0, parID SInt32 @2, name Str63 @6 (64 bytes)
// vRefNum is a fixed token so a spec mac32 did not make is spotted; real volume
// refs are small negative numbers, which this is not. parID is the 1-based index
// of the item's parent directory in a table of host paths; name is the item's
// last path component as a MacRoman Pascal string. Neither means anything to
// the guest, which only passes the spec on.
enum { FSSPEC_TOKEN = -32000, FSSPEC_DIRS = 4096, FSSPEC_SIZE = 70 };
static char *fsspec_dir[FSSPEC_DIRS];
static int fsspec_ndir;
static pthread_mutex_t fsspec_lk = PTHREAD_MUTEX_INITIALIZER;

// The 1-based table index of directory dir (a path), added if new; 0 if full.
static int fsspec_dir_index(const char *dir)
{
	int idx = 0;
	pthread_mutex_lock(&fsspec_lk);
	for (int i = 0; i < fsspec_ndir && !idx; i++)
		if (!strcmp(fsspec_dir[i], dir)) idx = i + 1;
	if (!idx && fsspec_ndir < FSSPEC_DIRS) {
		char *c = strdup(dir);
		if (c) idx = (fsspec_dir[fsspec_ndir++] = c, fsspec_ndir);
	}
	pthread_mutex_unlock(&fsspec_lk);
	return idx;
}

// Fill the guest's FSSpec for the file at path. Names that do not fit a Str63
// in MacRoman cannot be stored: bdNamErr, and the guest gets a zeroed spec.
static int fsspec_make(const char *path, void *spec)
{
	uint8_t out[FSSPEC_SIZE] = {0};
	memcpy(spec, out, FSSPEC_SIZE);
	const char *slash = strrchr(path, '/');
	if (!slash) return paramErr;
	const char *last = slash + 1;
	char dir[PATH_MAX];
	size_t dl = slash == path ? 1 : (size_t)(slash - path);	// the parent of "/x" is "/"
	if (dl >= sizeof dir) return bdNamErr;
	memcpy(dir, path, dl);
	dir[dl] = 0;
	int rc = bdNamErr;
	CFStringRef s0 = CFStringCreateWithBytes(NULL, (const UInt8 *)last, strlen(last), kCFStringEncodingUTF8, false);
	if (s0) {
		CFMutableStringRef s = CFStringCreateMutableCopy(NULL, 0, s0);
		if (s) {
			CFStringNormalize(s, kCFStringNormalizationFormC);	// MacRoman has precomposed letters only
			CFIndex n = CFStringGetLength(s), used = 0;
			if (CFStringGetBytes(s, CFRangeMake(0, n), kCFStringEncodingMacRoman, 0, false, out + 7, 63, &used) == n
			    && used <= 63) {
				int idx = fsspec_dir_index(dir);
				if (!idx) rc = memFullErr;
				else {
					int16_t v = FSSPEC_TOKEN;
					int32_t par = idx;
					memcpy(out, &v, 2);
					memcpy(out + 2, &par, 4);	// unaligned in the guest struct
					out[6] = (uint8_t)used;
					memcpy(spec, out, FSSPEC_SIZE);
					rc = noErr;
				}
			}
			CFRelease(s);
		}
		CFRelease(s0);
	}
	return rc;
}

// The POSIX path an FSSpec that mac32 filled names. spec is a host pointer to
// the guest's struct. fnfErr: not one of ours (or zeroed); paramErr: buf is
// too small. Used by FSpMakeFSRef here and by QuickTime's OpenMovieFile.
int mac32_fsspec_path(const void *spec, char *buf, size_t len)
{
	if (!spec || !buf || !len) return paramErr;
	int16_t v;
	int32_t par;
	uint8_t pas[64];
	memcpy(&v, spec, 2);
	memcpy(&par, (const uint8_t *)spec + 2, 4);
	memcpy(pas, (const uint8_t *)spec + 6, 64);
	if (v != FSSPEC_TOKEN || par < 1 || pas[0] > 63 || memchr(pas + 1, '/', pas[0]) || memchr(pas + 1, 0, pas[0]))
		return fnfErr;
	char dir[PATH_MAX];
	pthread_mutex_lock(&fsspec_lk);
	int ok = par <= fsspec_ndir;
	if (ok) strlcpy(dir, fsspec_dir[par - 1], sizeof dir);
	pthread_mutex_unlock(&fsspec_lk);
	if (!ok) return fnfErr;
	char name[256] = "";
	if (pas[0]) {
		CFStringRef s = CFStringCreateWithBytes(NULL, pas + 1, pas[0], kCFStringEncodingMacRoman, false);
		if (!s) return fnfErr;
		Boolean got = CFStringGetFileSystemRepresentation(s, name, sizeof name);
		CFRelease(s);
		if (!got) return fnfErr;
	}
	size_t dl = strlen(dir);
	int n = name[0] ? snprintf(buf, len, "%s%s%s", dir, dl > 1 ? "/" : "", name) : snprintf(buf, len, "%s", dir);
	return n < 0 || (size_t)n >= len ? paramErr : noErr;
}

int mac32_fsspec_make(const char *path, void *spec) { return fsspec_make(path, spec); }
int mac32_fsspec_dir(const char *dir) { return fsspec_dir_index(dir); }

static int w_FSpMakeFSRef(const void *spec, FSRef *ref)
{
	char path[PATH_MAX];
	int rc = mac32_fsspec_path(spec, path, sizeof path);
	if (rc) return rc;
	return (int16_t)FSPathMakeRef((const UInt8 *)path, ref, NULL);
}

// OpenTTD sets the Finder type 'Midi' on the user's music files so it can
// recognise them later. mac32 does not change the user's files, and it finds
// MIDI by content, so a request for the Finder info alone does nothing and
// succeeds. Any other field is not bridged: paramErr, so no caller thinks it was set.

// FSCatalogInfo, pack 2 on both. Offsets 0-55 match; the permissions field is
// UInt32[4] (16 bytes) on i386 but FSPermissionInfo (20 bytes, fileSec is 8
// bytes) on x86_64, so every field after it sits 4 bytes lower on i386:
//   i386            offset size     x86_64 offset
//   nodeFlags            0    2        0
//   volume               2    2        2
//   parentDirID          4    4        4
//   nodeID               8    4        8
//   sharingFlags        12    1       12
//   userPrivileges      13    1       13
//   reserved1/2         14    2       14
//   createDate          16    8       16   (UTCDateTime: UInt16, UInt32, UInt16)
//   contentModDate      24    8       24
//   attributeModDate    32    8       32
//   accessDate          40    8       40
//   backupDate          48    8       48
//   permissions         56   16       56   userID @0, groupID @4, reserved1 @8, userAccess @9, mode @10, fileSec @12
//   finderInfo          72   16       76
//   extFinderInfo       88   16       92
//   dataLogicalSize    104    8      108   (dataPhysicalSize @112, rsrcLogicalSize @120, rsrcPhysicalSize @128)
//   valence            136    4      140
//   textEncodingHint   140    4      144
//   size               144           148
// fileSec is a 4-byte pointer on i386: the guest word is always zero here.
_Static_assert(sizeof(FSCatalogInfo) == 148, "x86_64 FSCatalogInfo layout");
_Static_assert(offsetof(FSCatalogInfo, finderInfo) == 76 && offsetof(FSCatalogInfo, textEncodingHint) == 144,
	       "x86_64 FSCatalogInfo layout");
static const struct { uint32_t bit; uint16_t off, size, host; } catmap[] = {
#define CM(bit, off, size, f) { bit, off, size, offsetof(FSCatalogInfo, f) }
	CM(kFSCatInfoNodeFlags, 0, 2, nodeFlags),
	CM(kFSCatInfoVolume, 2, 2, volume),
	CM(kFSCatInfoParentDirID, 4, 4, parentDirID),
	CM(kFSCatInfoNodeID, 8, 4, nodeID),
	CM(kFSCatInfoSharingFlags, 12, 1, sharingFlags),
	CM(kFSCatInfoUserPrivs, 13, 1, userPrivileges),
	CM(kFSCatInfoCreateDate, 16, 8, createDate),
	CM(kFSCatInfoContentMod, 24, 8, contentModDate),
	CM(kFSCatInfoAttrMod, 32, 8, attributeModDate),
	CM(kFSCatInfoAccessDate, 40, 8, accessDate),
	CM(kFSCatInfoBackupDate, 48, 8, backupDate),
	CM(kFSCatInfoPermissions, 56, 12, permissions),		// the 4th word is fileSec: not copied
	CM(kFSCatInfoUserAccess, 65, 1, permissions.userAccess),
	CM(kFSCatInfoFinderInfo, 72, 16, finderInfo),
	CM(kFSCatInfoFinderXInfo, 88, 16, extFinderInfo),
	CM(kFSCatInfoDataSizes, 104, 16, dataLogicalSize),	// logical then physical
	CM(kFSCatInfoRsrcSizes, 120, 16, rsrcLogicalSize),
	CM(kFSCatInfoValence, 136, 4, valence),
	CM(kFSCatInfoTextEncoding, 140, 4, textEncodingHint),
#undef CM
};

// (ref, whichInfo, FSCatalogInfo *, HFSUniStr255 *outName, FSSpec *, FSRef *parent)
// The catalog info is converted field by field; the name and parent FSRef
// (80 opaque bytes) have the same layout on both sides. The host cannot make
// an FSSpec, so mac32 makes the stand-in from the item's path.
int w_FSGetCatalogInfo(const FSRef *ref, uint32_t which, void *info, void *outName, void *spec, FSRef *parent)
{
	FSCatalogInfo ci;
	memset(&ci, 0, sizeof ci);
	int rc = (int16_t)FSGetCatalogInfo(ref, info ? which : 0, info ? &ci : NULL, outName, NULL, parent);
	if (rc) return rc;
	if (info) {
		for (size_t i = 0; i < sizeof catmap / sizeof catmap[0]; i++)
			if (which & catmap[i].bit)
				memcpy((uint8_t *)info + catmap[i].off, (const uint8_t *)&ci + catmap[i].host, catmap[i].size);
		if (which & (kFSCatInfoPermissions | kFSCatInfoUserAccess | kFSCatInfoFSFileSecurityRef)) {
			memset((uint8_t *)info + 68, 0, 4);
			if (which & kFSCatInfoFSFileSecurityRef) {
				FSFileSecurityRef sec = ci.permissions.fileSec;	// a copy the caller must release
				if (sec) CFRelease(sec);
			}
		}
	}
	if (spec) {
		char path[PATH_MAX];
		rc = (int16_t)FSRefMakePath(ref, (UInt8 *)path, sizeof path);
		if (!rc) rc = fsspec_make(path, spec);
	}
	return rc;
}

// FSCatalogInfo differs between i386 and x86_64 (alignment, 64-bit sizes), so
// only the call without catalog info can pass through. Firefox asks for none.
static int w_FSCreateDirectoryUnicode(const FSRef *parent, uint32_t n, const UniChar *name, uint32_t which,
				      const void *info, FSRef *newRef, void *newSpec, uint32_t *newDirID)
{
	if (which && info) return paramErr;
	FSRef tmp;
	FSRef *made = newRef ? newRef : &tmp;
	int rc = (int16_t)FSCreateDirectoryUnicode(parent, n, name, which, NULL, made, NULL, newDirID);
	if (rc || !newSpec) return rc;
	// The directory exists whether or not its name fits a spec: an unfilled spec is zeroed
	char path[PATH_MAX];
	if (FSRefMakePath(made, (UInt8 *)path, sizeof path) || fsspec_make(path, newSpec))
		memset(newSpec, 0, FSSPEC_SIZE);
	return rc;
}

// ---- CoreGraphics images ----------------------------------------------------------------
static CGImageRef w_CGBitmapContextCreateImage(CGContextRef c) { return CGBitmapContextCreateImage(c); }
static void w_CGImageRelease(CGImageRef i) { CGImageRelease(i); }
static void w_CGContextSetInterpolationQuality(CGContextRef c, int q) { CGContextSetInterpolationQuality(c, q); }
// CGDataProviderCreateWithData(info, data, size, release): the data is the
// program's own memory; its release callback runs when the provider goes
struct gprov { g32 info, data, release; };
static void prov_release(void *ud, const void *data, size_t size)
{
	(void)data;
	struct gprov *p = ud;
	if (p->release) gcall(p->release, 3, p->info, p->data, (uint32_t)size);
	free(p);
}
static void t_CGDataProviderCreateWithData(uint32_t *args, struct hres *r)
{
	struct gprov *p = malloc(sizeof *p);
	*p = (struct gprov){ A(0), A(1), A(3) };
	RET(hobj_wrap(CGDataProviderCreateWithData(p, G2H(A(1)), A(2), prov_release)));
}

// (provider, const CGFloat decode[], interpolate, intent): the decode array
// holds i386 floats, two per colour component (at most four components)
typedef CGImageRef (*image_from_provider)(CGDataProviderRef, const CGFloat *, bool, CGColorRenderingIntent);
static void image_from(image_from_provider f, uint32_t *args, struct hres *r)
{
	CGFloat dec[8];
	if (A(1)) for (int i = 0; i < 8; i++) dec[i] = ((const float *)G2H(A(1)))[i];
	RET(hobj_wrap(f(hobj_unwrap(A(0)), A(1) ? dec : NULL, (A(2) & 0xff) != 0, (CGColorRenderingIntent)A(3))));
}
static void t_CGImageCreateWithJPEGDataProvider(uint32_t *args, struct hres *r) { image_from(CGImageCreateWithJPEGDataProvider, args, r); }
static void t_CGImageCreateWithPNGDataProvider(uint32_t *args, struct hres *r) { image_from(CGImageCreateWithPNGDataProvider, args, r); }

// Window contexts. Old programs (SDL 1.2) paint a frame by drawing an image
// into [NSGraphicsContext graphicsContextWithWindow:] outside drawRect:.
// Layer-backed windows never show that, so such a draw goes to a layer laid
// over the window's content view instead. The bridge notes each window
// context it hands out (objc.m); the program's CGContextFlush/Release of it
// are dropped, since AppKit owns that context.
enum { NWCTX = 16 };
static struct { CGContextRef c; NSWindow *w; } wctx[NWCTX];
static unsigned wctx_next;
static pthread_mutex_t wctx_lk = PTHREAD_MUTEX_INITIALIZER;
static char frame_layer_key;

void window_context_note(CGContextRef c, NSWindow *w)
{
	pthread_mutex_lock(&wctx_lk);
	int i = 0;
	while (i < NWCTX && wctx[i].c != c) i++;
	if (i == NWCTX) i = wctx_next++ % NWCTX;
	wctx[i].c = c;
	wctx[i].w = w;
	pthread_mutex_unlock(&wctx_lk);
}

NSWindow *window_of_context(CGContextRef c)
{
	NSWindow *w = nil;
	pthread_mutex_lock(&wctx_lk);
	for (int i = 0; i < NWCTX && !w; i++) if (c && wctx[i].c == c) w = wctx[i].w;
	pthread_mutex_unlock(&wctx_lk);
	return w;
}

static void show_frame(NSWindow *w, CGImageRef img)
{
	NSView *v = w.contentView;
	if (!v) return;
	CALayer *l = objc_getAssociatedObject(v, &frame_layer_key);
	if (!l) {
		v.wantsLayer = YES;
		l = [CALayer layer];
		l.frame = v.layer.bounds;
		l.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
		l.contentsGravity = kCAGravityResize;
		l.magnificationFilter = kCAFilterNearest;
		l.zPosition = 1;
		[v.layer addSublayer:l];
		objc_setAssociatedObject(v, &frame_layer_key, l, OBJC_ASSOCIATION_RETAIN);
	}
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	l.contents = (__bridge id)img;
	[CATransaction commit];
}

static void t_CGContextDrawImage(uint32_t *args, struct hres *r)
{
	(void)r;
	CGContextRef c = hobj_unwrap(A(0));
	CGImageRef img = hobj_unwrap(A(5));
	NSWindow *w = window_of_context(c);
	if (!w) {
		CGContextDrawImage(c, CGRectMake(F32(A(1)), F32(A(2)), F32(A(3)), F32(A(4))), img);
		return;
	}
	if ([NSThread isMainThread]) { show_frame(w, img); return; }
	CGImageRetain(img);
	dispatch_async(dispatch_get_main_queue(), ^{ show_frame(w, img); CGImageRelease(img); });
}
// CGFloat arrays and transforms are floats in the guest
static CGAffineTransform guest_transform(g32 g)
{
	const float *m = G2H(g);
	return CGAffineTransformMake(m[0], m[1], m[2], m[3], m[4], m[5]);
}
static void t_CGImageCreate(uint32_t *args, struct hres *r)
{
	// width, height, bitsPerComponent, bitsPerPixel, bytesPerRow, space, bitmapInfo,
	// provider, const CGFloat *decode, bool shouldInterpolate, intent
	CGColorSpaceRef space = hobj_unwrap(A(5));
	CGFloat decode[2 * 8];
	const CGFloat *d = NULL;
	if (A(8)) {
		size_t n = 2 * (space ? CGColorSpaceGetNumberOfComponents(space) : 1);
		if (n > sizeof decode / sizeof *decode) n = sizeof decode / sizeof *decode;
		for (size_t i = 0; i < n; i++) decode[i] = ((const float *)G2H(A(8)))[i];
		d = decode;
	}
	RET(hobj_wrap(CGImageCreate(A(0), A(1), A(2), A(3), A(4), space, A(6), hobj_unwrap(A(7)), d,
				    A(9) & 0xff, (CGColorRenderingIntent)A(10))));
}
static void t_CGPathMoveToPoint(uint32_t *args, struct hres *r)
{
	CGAffineTransform m;
	if (A(1)) m = guest_transform(A(1));
	CGPathMoveToPoint(hobj_unwrap(A(0)), A(1) ? &m : NULL, F32(A(2)), F32(A(3)));
}
static void t_CGPathAddLineToPoint(uint32_t *args, struct hres *r)
{
	CGAffineTransform m;
	if (A(1)) m = guest_transform(A(1));
	CGPathAddLineToPoint(hobj_unwrap(A(0)), A(1) ? &m : NULL, F32(A(2)), F32(A(3)));
}
static void t_CGPathAddArcToPoint(uint32_t *args, struct hres *r)
{
	CGAffineTransform m;
	if (A(1)) m = guest_transform(A(1));
	CGPathAddArcToPoint(hobj_unwrap(A(0)), A(1) ? &m : NULL, F32(A(2)), F32(A(3)), F32(A(4)), F32(A(5)), F32(A(6)));
}
static void t_CGContextSetLineDash(uint32_t *args, struct hres *r)
{
	// context, CGFloat phase, const CGFloat *lengths, size_t count
	size_t n = A(3);
	CGFloat *lengths = n ? calloc(n, sizeof *lengths) : NULL;
	for (size_t i = 0; i < n; i++) lengths[i] = ((const float *)G2H(A(2)))[i];
	CGContextSetLineDash(hobj_unwrap(A(0)), F32(A(1)), lengths, n);
	free(lengths);
}
static void init_lossy(g32 a) { U32(a) = hobj_wrap((void *)kCGImageDestinationLossyCompressionQuality); }
static void init_tiff(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFDictionary); }
static void init_tiff_compression(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFCompression); }
static void init_tiff_copyright(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFCopyright); }
static void init_tiff_date(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFDateTime); }
static void init_tiff_document(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFDocumentName); }
static void init_tiff_description(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFImageDescription); }
static void init_tiff_software(g32 a) { U32(a) = hobj_wrap((void *)kCGImagePropertyTIFFSoftware); }

static void t_CGImageCreateWithImageInRect(uint32_t *args, struct hres *r)
{
	RET(hobj_wrap(CGImageCreateWithImageInRect(hobj_unwrap(A(0)), CGRectMake(F32(A(1)), F32(A(2)), F32(A(3)), F32(A(4))))));
}
// ColorSync profiles are gone; the device RGB space stands in for "the system profile"
static void t_CMGetSystemProfile(uint32_t *args, struct hres *r) { if (A(0)) U32(A(0)) = 0; RET(0); }
static void t_zero(uint32_t *args, struct hres *r) { (void)args; RET(0); }
static CGColorSpaceRef w_CGColorSpaceCreateWithPlatformColorSpace(void *p) { (void)p; return CGColorSpaceCreateDeviceRGB(); }

// ---- more libc for VLC 1.1 ---------------------------------------------------------
static uint32_t w_geteuid(void) { return geteuid(); }
static uint32_t w_getgid(void) { return getgid(); }
static uint32_t w_getegid(void) { return getegid(); }
static int w_setuid(uint32_t u) { return setuid(u); }
static g32 w_stpcpy(g32 d, const char *s) { size_t n = strlen(s); memcpy(G2H(d), s, n + 1); return d + (g32)n; }
// strsep(char **sp, delim): the string and the pointer both live in guest memory
static void t_strsep(uint32_t *args, struct hres *r)
{
	g32 *sp = G2H(A(0));
	if (!*sp) { RET(0); return; }
	char *str = G2H(*sp), *tok = str;
	char *e = strpbrk(str, G2H(A(1)));
	if (e) { *e = 0; *sp = H2G(e + 1); } else *sp = 0;
	RET(H2G(tok));
}
// locale_t: host handles; LC_GLOBAL_LOCALE is (locale_t)-1 on both sides
static locale_t loc_in(g32 g) { return g == 0xffffffffu ? LC_GLOBAL_LOCALE : g ? hobj_unwrap(g) : NULL; }
locale_t mac32_locale_in(g32 g) { return loc_in(g); }	// for libc3.c
static g32 loc_out(locale_t l) { return l == LC_GLOBAL_LOCALE ? 0xffffffffu : l ? hobj_wrap(l) : 0; }
static void t_newlocale(uint32_t *args, struct hres *r) { RET(loc_out(newlocale((int)A(0), A(1) ? G2H(A(1)) : NULL, loc_in(A(2))))); }
static void t_uselocale(uint32_t *args, struct hres *r) { RET(loc_out(uselocale(loc_in(A(0))))); }
static void t_freelocale(uint32_t *args, struct hres *r) { (void)r; if (A(0) && A(0) != 0xffffffffu) freelocale(loc_in(A(0))); }
// ---- the per-locale C functions libc++ uses (locale_t through loc_in) -------------
// end pointers point into the caller's string: hand back the same offset
static g32 end_at(g32 start, const void *host_start, const void *host_end)
{
	return start + (g32)((const char *)host_end - (const char *)host_start);
}
static void t_strtod_l(uint32_t *args, struct hres *r)
{
	char *e;
	const char *s = G2H(A(0));
	double v = strtod_l(s, &e, loc_in(A(2)));
	if (A(1)) U32(A(1)) = end_at(A(0), s, e);
	r->st0 = v;
	r->flags |= F_ST0;
}
static void t_strtof_l(uint32_t *args, struct hres *r)
{
	char *e;
	const char *s = G2H(A(0));
	float v = strtof_l(s, &e, loc_in(A(2)));
	if (A(1)) U32(A(1)) = end_at(A(0), s, e);
	r->st0 = v;
	r->flags |= F_ST0;
}
static void t_strtold_l(uint32_t *args, struct hres *r)
{
	char *e;
	const char *s = G2H(A(0));
	long double v = strtold_l(s, &e, loc_in(A(2)));
	if (A(1)) U32(A(1)) = end_at(A(0), s, e);
	r->st0 = (double)v;
	r->flags |= F_ST0;
}
static void t_strtold(uint32_t *args, struct hres *r)
{
	uint32_t a[3] = { A(0), A(1), 0 };
	t_strtold_l(a, r);
}
static void t_strtoll_l(uint32_t *args, struct hres *r)
{
	char *e;
	const char *s = G2H(A(0));
	long long v = strtoll_l(s, &e, (int)A(2), loc_in(A(3)));
	if (A(1)) U32(A(1)) = end_at(A(0), s, e);
	RET64((uint64_t)v);
}
static void t_strtoull_l(uint32_t *args, struct hres *r)
{
	char *e;
	const char *s = G2H(A(0));
	unsigned long long v = strtoull_l(s, &e, (int)A(2), loc_in(A(3)));
	if (A(1)) U32(A(1)) = end_at(A(0), s, e);
	RET64(v);
}
static void t_mb_cur_max_l(uint32_t *args, struct hres *r) { RET(MB_CUR_MAX_L(loc_in(A(0)))); }
static void t_tolower_l(uint32_t *args, struct hres *r) { RET(tolower_l((int)A(0), loc_in(A(1)))); }
static void t_toupper_l(uint32_t *args, struct hres *r) { RET(toupper_l((int)A(0), loc_in(A(1)))); }
static void t_maskrune_l(uint32_t *args, struct hres *r) { RET(__maskrune_l((int)A(0), A(1), loc_in(A(2)))); }
static void t_btowc_l(uint32_t *args, struct hres *r) { RET(btowc_l((int)A(0), loc_in(A(1)))); }
static void t_wctob_l(uint32_t *args, struct hres *r) { RET(wctob_l((wint_t)A(0), loc_in(A(1)))); }
static void t_mbrlen_l(uint32_t *args, struct hres *r)
{
	RET(mbrlen_l(G2H(A(0)), A(1), A(2) ? G2H(A(2)) : NULL, loc_in(A(3))));
}
static void t_mbrtowc_l(uint32_t *args, struct hres *r)
{
	RET(mbrtowc_l(A(0) ? G2H(A(0)) : NULL, A(1) ? G2H(A(1)) : NULL, A(2), A(3) ? G2H(A(3)) : NULL, loc_in(A(4))));
}
static void t_mbtowc_l(uint32_t *args, struct hres *r)
{
	RET(mbtowc_l(A(0) ? G2H(A(0)) : NULL, A(1) ? G2H(A(1)) : NULL, A(2), loc_in(A(3))));
}
static void t_wcrtomb_l(uint32_t *args, struct hres *r)
{
	RET(wcrtomb_l(A(0) ? G2H(A(0)) : NULL, (wchar_t)A(1), A(2) ? G2H(A(2)) : NULL, loc_in(A(3))));
}
// (dst, const char **src, [nms,] len, mbstate *, locale): *src moves along the guest string
static void t_mbsnrtowcs_l(uint32_t *args, struct hres *r)
{
	g32 g = U32(A(1));
	const char *s = g ? G2H(g) : NULL, *h = s;
	size_t n = mbsnrtowcs_l(A(0) ? G2H(A(0)) : NULL, &h, A(2), A(3), A(4) ? G2H(A(4)) : NULL, loc_in(A(5)));
	U32(A(1)) = h ? end_at(g, s, h) : 0;
	RET(n);
}
static void t_mbsrtowcs_l(uint32_t *args, struct hres *r)
{
	g32 g = U32(A(1));
	const char *s = g ? G2H(g) : NULL, *h = s;
	size_t n = mbsrtowcs_l(A(0) ? G2H(A(0)) : NULL, &h, A(2), A(3) ? G2H(A(3)) : NULL, loc_in(A(4)));
	U32(A(1)) = h ? end_at(g, s, h) : 0;
	RET(n);
}
static void t_wcsnrtombs_l(uint32_t *args, struct hres *r)
{
	g32 g = U32(A(1));
	const wchar_t *s = g ? G2H(g) : NULL, *h = s;
	size_t n = wcsnrtombs_l(A(0) ? G2H(A(0)) : NULL, &h, A(2), A(3), A(4) ? G2H(A(4)) : NULL, loc_in(A(5)));
	U32(A(1)) = h ? end_at(g, s, h) : 0;
	RET(n);
}
static void t_strcoll_l(uint32_t *args, struct hres *r) { RET(strcoll_l(G2H(A(0)), G2H(A(1)), loc_in(A(2)))); }
static void t_strxfrm_l(uint32_t *args, struct hres *r) { RET(strxfrm_l(A(0) ? G2H(A(0)) : NULL, G2H(A(1)), A(2), loc_in(A(3)))); }
static void t_wcscoll_l(uint32_t *args, struct hres *r) { RET(wcscoll_l(G2H(A(0)), G2H(A(1)), loc_in(A(2)))); }
static void t_wcsxfrm_l(uint32_t *args, struct hres *r) { RET(wcsxfrm_l(A(0) ? G2H(A(0)) : NULL, G2H(A(1)), A(2), loc_in(A(3)))); }
// snprintf_l(buf, size, locale, fmt, ...): mac32's printf only knows the C locale
static void t_snprintf_l(uint32_t *args, struct hres *r)
{
	int n;
	char *s = gvformat(G2H(A(3)), &args[4], &n);
	if (A(1)) {
		uint32_t c = (uint32_t)n < A(1) - 1 ? (uint32_t)n : A(1) - 1;
		memcpy(G2H(A(0)), s, c);
		((char *)G2H(A(0)))[c] = 0;
	}
	free(s);
	RET(n);
}
static void t_asprintf_l(uint32_t *args, struct hres *r)
{
	int n;
	char *s = gvformat(G2H(A(2)), &args[3], &n);
	g32 g = gmalloc((uint32_t)n + 1);
	memcpy(G2H(g), s, (size_t)n + 1);
	free(s);
	U32(A(0)) = g;
	RET(n);
}
// struct timespec is {long, long}: 8 bytes on i386
static void t_clock_gettime(uint32_t *args, struct hres *r)
{
	struct timespec t;
	int rc = clock_gettime((clockid_t)A(0), &t);
	if (!rc && A(1)) { U32(A(1)) = (uint32_t)t.tv_sec; U32(A(1) + 4) = (uint32_t)t.tv_nsec; }
	RET(rc);
}
static void t_clock_getres(uint32_t *args, struct hres *r)
{
	struct timespec t;
	int rc = clock_getres((clockid_t)A(0), &t);
	if (!rc && A(1)) { U32(A(1)) = (uint32_t)t.tv_sec; U32(A(1) + 4) = (uint32_t)t.tv_nsec; }
	RET(rc);
}
static uint64_t w_clock_gettime_nsec_np(uint32_t c) { return clock_gettime_nsec_np((clockid_t)c); }
// message catalogs (std::messages): none
static void t_catopen(uint32_t *args, struct hres *r) { (void)args; RET(0xffffffffu); }
static void t_catgets(uint32_t *args, struct hres *r) { RET(A(3)); }	// the default string
static void t_catclose(uint32_t *args, struct hres *r) { (void)args; RET(0); }

static void init_cfprefs_app(g32 a) { U32(a) = hobj_wrap((void *)kCFPreferencesCurrentApplication); }
static void init_in6addr_any(g32 a) { memset(G2H(a), 0, 16); }
static int w_inet_pton(int af, const char *s, void *d) { return inet_pton(af, s, d); }
static void t_inet_ntop(uint32_t *args, struct hres *r) { RET(inet_ntop((int)A(0), G2H(A(1)), G2H(A(2)), A(3)) ? A(2) : 0); }
static uint32_t w_if_nametoindex(const char *n) { return if_nametoindex(n); }
static int w_socketpair(int d, int t, int p, int *sv) { return socketpair(d, t, p, sv); }

#include <fcntl.h>
#include <errno.h>
#include <semaphore.h>



// mac32 AGL renderer queries v1. Guest handles are opaque, never host pointers.
#include <ApplicationServices/ApplicationServices.h>
#include <OpenGL/OpenGL.h>
#include <pthread.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>

struct m32_agl_set {
    CGLRendererInfoObj info;
    uint32_t base, count;
    struct m32_agl_set *next;
};
static pthread_mutex_t m32_agl_lock = PTHREAD_MUTEX_INITIALIZER;
static struct m32_agl_set *m32_agl_sets;
static uint32_t m32_agl_serial = 1;

static void m32_agl_query(uint32_t *args, struct hres *r)
{
    RET(0);
    int32_t n = (int32_t)A(1);
    if (n < 0 || n > 256 || (n && !A(0))) return;
    const CGDirectDisplayID *ids = (const CGDirectDisplayID *)G2H(A(0));
    uint32_t mask = n ? 0 : UINT32_MAX;
    for (int32_t i = 0; i < n; ++i) {
        uint32_t bit = CGDisplayIDToOpenGLDisplayMask(ids[i]);
        if (!bit) { LOG("agl: invalid display %u\n", (unsigned)ids[i]); return; }
        mask |= bit;
    }
    CGLRendererInfoObj info = NULL;
    GLint count = 0;
    CGLError err = CGLQueryRendererInfo(mask, &info, &count);
    LOG("agl: mask=%x count=%d error=%d\n", mask, count, (int)err);
    if (err || !info) return;
    struct m32_agl_set *s = calloc(1, sizeof *s);
    if (!s || count <= 0) { free(s); CGLDestroyRendererInfo(info); return; }
    s->info = info;
    s->count = (uint32_t)count;
    pthread_mutex_lock(&m32_agl_lock);
    if (s->count > UINT32_MAX - m32_agl_serial) {
        pthread_mutex_unlock(&m32_agl_lock);
        free(s); CGLDestroyRendererInfo(info); return;
    }
    s->base = m32_agl_serial;
    m32_agl_serial += s->count;
    s->next = m32_agl_sets;
    m32_agl_sets = s;
    RET(s->base);
    pthread_mutex_unlock(&m32_agl_lock);
}

// Called with the mutex held. Any member identifies the whole query.
static struct m32_agl_set **m32_agl_find(uint32_t h)
{
    struct m32_agl_set **p = &m32_agl_sets;
    while (*p && h - (*p)->base >= (*p)->count) p = &(*p)->next;
    return p;
}

static void m32_agl_next(uint32_t *args, struct hres *r)
{
    uint32_t h = A(0);
    pthread_mutex_lock(&m32_agl_lock);
    struct m32_agl_set *s = *m32_agl_find(h);
    RET(s && h - s->base + 1 < s->count ? h + 1 : 0);
    pthread_mutex_unlock(&m32_agl_lock);
}

static void m32_agl_describe(uint32_t *args, struct hres *r)
{
    RET(0);
    if (!A(2)) return;
    uint32_t h = A(0), prop = A(1);
    GLint value = 0;
    int ok = 0;
    pthread_mutex_lock(&m32_agl_lock);
    struct m32_agl_set *s = *m32_agl_find(h);
    if (s) {
        GLint i = (GLint)(h - s->base);
        if (prop == 120 || prop == 121) {
            CGLRendererProperty mb = prop == 120 ? kCGLRPVideoMemoryMegabytes
                                                   : kCGLRPTextureMemoryMegabytes;
            if (!CGLDescribeRenderer(s->info,i,mb,&value) && value >= 0) {
                // Legacy signed byte count. Keep whole MiB below INT32_MAX.
                value = (value > 2047 ? 2047 : value) * 1048576;
                ok = 1;
            }
        }
        if (!ok) {
            ok = !CGLDescribeRenderer(s->info,i,(CGLRendererProperty)prop,&value);
            if ((prop == 120 || prop == 121) && value < 0) ok = 0;
        }
    }
    pthread_mutex_unlock(&m32_agl_lock);
    LOG("agl: handle=%u prop=%u value=%d ok=%d\n", h, prop, value, ok);
    if (ok) *(GLint *)G2H(A(2)) = value;
    RET(ok);
}

static void m32_agl_destroy(uint32_t *args, struct hres *r)
{
    pthread_mutex_lock(&m32_agl_lock);
    struct m32_agl_set **p = m32_agl_find(A(0)), *s = *p;
    if (s) *p = s->next;
    pthread_mutex_unlock(&m32_agl_lock);
    if (s) { CGLDestroyRendererInfo(s->info); free(s); }
    RET(0);
}

#include <mach/mach.h>
#include <mach/semaphore.h>
#include <mach/task.h>
#include <mach/sync_policy.h>

_Static_assert(sizeof(semaphore_t) == 4,
               "Unexpected Mach semaphore size");

static void m32_semaphore_create(uint32_t *args, struct hres *r)
{
    if (!A(1)) {
        RET(KERN_INVALID_ARGUMENT);
        return;
    }

    semaphore_t sem = MACH_PORT_NULL;

    kern_return_t kr = semaphore_create(
        (task_t)A(0),
        &sem,
        (sync_policy_t)A(2),
        (int32_t)A(3)
    );

    if (kr == KERN_SUCCESS)
        *(uint32_t *)G2H(A(1)) = sem;

    LOG("mach-sem: create task=%u sem=%u policy=%d value=%d kr=%d\n",
        A(0), sem, (int32_t)A(2), (int32_t)A(3), kr);

    RET(kr);
}

static void m32_semaphore_timedwait(uint32_t *args, struct hres *r)
{
    mach_timespec_t timeout = {
        .tv_sec = A(1),
        .tv_nsec = (int32_t)A(2)
    };

    RET(semaphore_timedwait(
        (semaphore_t)A(0), timeout
    ));
}



static int w_sem_init(sem_t *s, int ps, uint32_t v) { return sem_init(s, ps, v); }
// Named semaphores live in the host: sem_open hands the guest a small guest
// cell that stands for the host sem_t, and wait, post and close look it up
// (other semaphores are guest memory, from sem_init)
enum { NAMED_SEMS = 64 };
static struct { g32 g; sem_t *h; } named_sems[NAMED_SEMS];
static pthread_mutex_t named_sems_lock = PTHREAD_MUTEX_INITIALIZER;
static sem_t *host_sem(g32 g)
{
	sem_t *h = NULL;
	pthread_mutex_lock(&named_sems_lock);
	for (int i = 0; i < NAMED_SEMS && !h; i++) if (named_sems[i].g == g) h = named_sems[i].h;
	pthread_mutex_unlock(&named_sems_lock);
	return h ? h : (sem_t *)G2H(g);
}
static void t_sem_open(uint32_t *args, struct hres *r)
{
	// name, oflag, and with O_CREAT: mode (promoted to int), value
	sem_t *h = sem_open(G2H(A(0)), (int)A(1), (mode_t)A(2), A(3));
	if (h == SEM_FAILED) { RET(0xffffffffu); return; }
	g32 g = 0;
	pthread_mutex_lock(&named_sems_lock);
	for (int i = 0; i < NAMED_SEMS; i++)
		if (!named_sems[i].g) { named_sems[i].g = g = gmalloc(4); named_sems[i].h = h; break; }
	pthread_mutex_unlock(&named_sems_lock);
	if (!g) { sem_close(h); errno = ENFILE; RET(0xffffffffu); return; }
	RET(g);
}
static void t_sem_close(uint32_t *args, struct hres *r)
{
	sem_t *h = NULL;
	pthread_mutex_lock(&named_sems_lock);
	for (int i = 0; i < NAMED_SEMS; i++)
		if (named_sems[i].g == A(0)) { h = named_sems[i].h; gfree(named_sems[i].g); named_sems[i].g = 0; break; }
	pthread_mutex_unlock(&named_sems_lock);
	if (!h) { errno = EINVAL; RET(0xffffffffu); return; }
	RET(sem_close(h));
}
static void t_sem_wait(uint32_t *args, struct hres *r) { RET(sem_wait(host_sem(A(0)))); }
static void t_sem_trywait(uint32_t *args, struct hres *r) { RET(sem_trywait(host_sem(A(0)))); }
static void t_sem_post(uint32_t *args, struct hres *r) { RET(sem_post(host_sem(A(0)))); }
static int w_sem_unlink(const char *name) { return sem_unlink(name); }
static int w_sem_destroy(sem_t *s) { return sem_destroy(s); }
static int w_poll(struct pollfd *f, uint32_t n, int t) { return poll(f, n, t); }
static void t_setcancelstate(uint32_t *args, struct hres *r)
{
	int old = 0;
	int rc = pthread_setcancelstate((int)A(0), &old);
	if (A(1)) U32(A(1)) = (uint32_t)old;
	RET(rc);
}
static void t_testcancel(uint32_t *args, struct hres *r) { (void)args; (void)r; pthread_testcancel(); }
static int32_t w_nrand48(unsigned short *x) { return (int32_t)nrand48(x); }
static int32_t w_jrand48(unsigned short *x) { return (int32_t)jrand48(x); }
static double w_erand48(unsigned short *x) { return erand48(x); }
static void t_div(uint32_t *args, struct hres *r) { div_t d = div((int)A(0), (int)A(1)); r->rax = (uint32_t)d.quot | (uint64_t)(uint32_t)d.rem << 32; }
static void t_lldiv(uint32_t *args, struct hres *r)	// 16-byte struct: through a hidden pointer
{
	long long n, dv;
	memcpy(&n, &args[1], 8);
	memcpy(&dv, &args[3], 8);
	lldiv_t q = lldiv(n, dv);
	memcpy(G2H(A(0)), &q.quot, 8);
	memcpy(G2H(A(0) + 8), &q.rem, 8);
	r->rax = A(0);
	r->flags |= F_POP4;
}
static const char *w_dirname(char *p) { return dirname(p); }
static const char *w_basename(char *p) { return basename(p); }
static int w_daemon(int a, int b) { return daemon(a, b); }
static void t_backtrace(uint32_t *args, struct hres *r) { (void)args; RET(0); }	// no guest unwinder here
static void t_vsprintf_chk(uint32_t *args, struct hres *r)	// (buf, flag, size, fmt, va)
{
	int n;
	char *c = gvformat(G2H(A(3)), G2H(A(4)), &n);
	uint32_t lim = A(2) ? A(2) : 0x7fffffff;
	uint32_t k = (uint32_t)n < lim - 1 ? (uint32_t)n : lim - 1;
	memcpy(G2H(A(0)), c, k);
	((char *)G2H(A(0)))[k] = 0;
	free(c);
	RET(n);
}
static void t_syslog(uint32_t *args, struct hres *r)
{
	(void)r;
	int n;
	char *c = gvformat(G2H(A(1)), &args[2], &n);
	fprintf(stderr, "[guest syslog %u] %s\n", A(0), c);
	free(c);
}
static double w_rint(double x) { return rint(x); }
static int32_t w_lrint(double x) { return (int32_t)lrint(x); }
static int32_t w_lrintf(float x) { return (int32_t)lrintf(x); }
static int w_fpclassifyd(double x) { return fpclassify(x); }
static int w_fpclassifyf(float x) { return fpclassify(x); }
static int w_mlock(void *p, uint32_t n) { return mlock(p, n); }
static int w_munlock(void *p, uint32_t n) { return munlock(p, n); }
static int w_madvise(void *p, uint32_t n, int adv) { return madvise(p, n, adv); }
static void t_if_indextoname(uint32_t *args, struct hres *r)
{
	char *p = if_indextoname(A(0), G2H(A(1)));
	RET(p ? A(1) : 0);
}
static int w_inet_net_pton(int af, const char *p, void *d, uint32_t sz) { return inet_net_pton(af, p, d, sz); }
static void t_getservbyport(uint32_t *args, struct hres *r)
{
	struct servent *s = getservbyport((int)A(0), A(1) ? G2H(A(1)) : NULL);
	if (!s) { RET(0); return; }
	static g32 gbuf;
	if (!gbuf) gbuf = gcalloc(1, 256);
	uint32_t *u = G2H(gbuf);
	g32 nm = gbuf + 32;
	g32 pr = gbuf + 128;
	g32 al = gbuf + 16;
	snprintf(G2H(nm), 96, "%s", s->s_name ? s->s_name : "");
	snprintf(G2H(pr), 64, "%s", s->s_proto ? s->s_proto : "");
	*(uint32_t *)G2H(al) = 0;
	u[0] = nm; u[1] = al; u[2] = (uint32_t)s->s_port; u[3] = pr;
	RET(gbuf);
}
static void t_malloc_get_all_zones(uint32_t *args, struct hres *r)
{
	if (A(2)) *(uint32_t *)G2H(A(2)) = 0;
	if (A(3)) *(uint32_t *)G2H(A(3)) = 0;
	RET(0);
}
static int w_mkstemp(char *t) { return mkstemp(t); }
static void w_swab(const void *a, void *b, int n) { swab(a, b, n); }
static int w_fchdir(int fd) { return fchdir(fd); }
static int w_setpriority(int w, uint32_t who, int p) { return setpriority(w, who, p); }
static int w_putenv(char *s) { return putenv(s); }
static int w_link(const char *a, const char *b) { return link(a, b); }
static int w_popcount(uint32_t x) { return __builtin_popcount(x); }
static int w_uname(struct utsname *u) { return uname(u); }
static void w_srandomdev(void) { srandomdev(); }
static void t_atfork(uint32_t *args, struct hres *r) { (void)args; RET(0); }	// no fork in guests yet
// struct iovec (i386): {base, len} 8 bytes
static struct iovec *iov_in(g32 g, int n)
{
	struct iovec *v = calloc((size_t)(n > 0 ? n : 1), sizeof *v);
	for (int i = 0; i < n; i++) { v[i].iov_base = G2H(U32(g + 8 * (g32)i)); v[i].iov_len = U32(g + 8 * (g32)i + 4); }
	return v;
}
static void t_writev(uint32_t *args, struct hres *r) { struct iovec *v = iov_in(A(1), (int)A(2)); RET((uint32_t)writev((int)A(0), v, (int)A(2))); free(v); }
static void t_readv(uint32_t *args, struct hres *r) { struct iovec *v = iov_in(A(1), (int)A(2)); RET((uint32_t)readv((int)A(0), v, (int)A(2))); free(v); }
// struct msghdr (i386): name, namelen, iov, iovlen, control, controllen, flags
static void msg_in(g32 g, struct msghdr *m)
{
	memset(m, 0, sizeof *m);
	m->msg_name = U32(g) ? G2H(U32(g)) : NULL;
	m->msg_namelen = U32(g + 4);
	m->msg_iovlen = (int)U32(g + 12);
	m->msg_iov = iov_in(U32(g + 8), m->msg_iovlen);
	m->msg_control = U32(g + 16) ? G2H(U32(g + 16)) : NULL;
	m->msg_controllen = U32(g + 20);
	m->msg_flags = (int)U32(g + 24);
}
static void t_sendmsg(uint32_t *args, struct hres *r)
{
	struct msghdr m;
	msg_in(A(1), &m);
	RET((uint32_t)sendmsg((int)A(0), &m, (int)A(2)));
	free(m.msg_iov);
}
static void t_recvmsg(uint32_t *args, struct hres *r)
{
	struct msghdr m;
	msg_in(A(1), &m);
	ssize_t n = recvmsg((int)A(0), &m, (int)A(2));
	U32(A(1) + 4) = m.msg_namelen;
	U32(A(1) + 20) = m.msg_controllen;
	U32(A(1) + 24) = (uint32_t)m.msg_flags;
	free(m.msg_iov);
	RET((uint32_t)n);
}
// struct timeval (i386): {long, int} 8 bytes
static void t_utimes(uint32_t *args, struct hres *r)
{
	struct timeval tv[2], *p = NULL;
	if (A(1)) {
		int32_t *g = G2H(A(1));
		tv[0] = (struct timeval){ g[0], g[1] };
		tv[1] = (struct timeval){ g[2], g[3] };
		p = tv;
	}
	RET(utimes(G2H(A(0)), p));
}
static void t_setitimer(uint32_t *args, struct hres *r)
{
	int32_t *g = G2H(A(1));
	struct itimerval v = { { g[0], g[1] }, { g[2], g[3] } }, o;
	int rc = setitimer((int)A(0), &v, &o);
	if (A(2)) { int32_t *q = G2H(A(2)); q[0] = (int32_t)o.it_interval.tv_sec; q[1] = o.it_interval.tv_usec; q[2] = (int32_t)o.it_value.tv_sec; q[3] = o.it_value.tv_usec; }
	RET(rc);
}
// dyld's image list
static uint32_t w_dyld_image_count(void) { return macho_image_count(); }
static void t_dyld_get_image_name(uint32_t *args, struct hres *r)
{
	const char *n = macho_image_name(A(0));
	static g32 names[512];
	if (!n || A(0) >= 512) { RET(0); return; }
	if (!names[A(0)]) names[A(0)] = gstrdup(n);	// stays valid, like dyld's
	RET(names[A(0)]);
}
static uint32_t w_dyld_get_image_header(uint32_t i) { return macho_image_header(i); }
static int32_t w_dyld_get_image_vmaddr_slide(uint32_t i) { return macho_image_slide(i); }
static int w_shm_open(const char *n, int fl, int mode) { return shm_open(n, fl, mode); }
static int w_shm_unlink(const char *n) { return shm_unlink(n); }
static int w_sigwait(const sigset_t *set, int *sig) { return sigwait(set, sig); }
static void t_libiconv_set_relocation_prefix(uint32_t *args, struct hres *r) { (void)args; (void)r; }
static CFArrayRef w_CFLocaleCopyAvailableLocaleIdentifiers(void) { return CFLocaleCopyAvailableLocaleIdentifiers(); }
static CFArrayRef w_CFBundleCopyLocalizationsForPreferences(CFArrayRef a, CFArrayRef b) { return CFBundleCopyLocalizationsForPreferences(a, b); }

// struct statvfs (i386): bsize, frsize, blocks, bfree, bavail, files, ffree,
// favail, fsid, flag, namemax: eleven 32-bit words
static void statvfs_out(const struct statvfs *v, g32 g)
{
	uint32_t w[11] = { (uint32_t)v->f_bsize, (uint32_t)v->f_frsize, v->f_blocks, v->f_bfree, v->f_bavail,
			   v->f_files, v->f_ffree, v->f_favail, (uint32_t)v->f_fsid, (uint32_t)v->f_flag, (uint32_t)v->f_namemax };
	memcpy(G2H(g), w, sizeof w);
}
static void t_fstatvfs(uint32_t *args, struct hres *r) { struct statvfs v; int rc = fstatvfs((int)A(0), &v); if (!rc) statvfs_out(&v, A(1)); RET(rc); }
static void t_statvfs(uint32_t *args, struct hres *r) { struct statvfs v; int rc = statvfs(G2H(A(0)), &v); if (!rc) statvfs_out(&v, A(1)); RET(rc); }

// struct termios (i386): iflag oflag cflag lflag (4 bytes each), cc[20], ispeed, ospeed: 44 bytes
static void t_tcgetattr(uint32_t *args, struct hres *r)
{
	struct termios t;
	int rc = tcgetattr((int)A(0), &t);
	if (!rc) {
		uint8_t *g = G2H(A(1));
		uint32_t f[4] = { (uint32_t)t.c_iflag, (uint32_t)t.c_oflag, (uint32_t)t.c_cflag, (uint32_t)t.c_lflag };
		memcpy(g, f, 16);
		memcpy(g + 16, t.c_cc, 20);
		uint32_t sp[2] = { (uint32_t)t.c_ispeed, (uint32_t)t.c_ospeed };
		memcpy(g + 36, sp, 8);
	}
	RET(rc);
}
static void t_tcsetattr(uint32_t *args, struct hres *r)
{
	struct termios t;
	const uint8_t *g = G2H(A(2));
	uint32_t f[4], sp[2];
	memcpy(f, g, 16);
	memcpy(sp, g + 36, 8);
	memset(&t, 0, sizeof t);
	t.c_iflag = f[0]; t.c_oflag = f[1]; t.c_cflag = f[2]; t.c_lflag = f[3];
	memcpy(t.c_cc, g + 16, 20);
	t.c_ispeed = sp[0]; t.c_ospeed = sp[1];
	RET(tcsetattr((int)A(0), (int)A(1), &t));
}

// ---- Carbon Event Manager with guest handlers ---------------------------------------
// UPPs are plain function pointers on Mach-O. A guest handler gets a host
// handler that calls it with (EventHandlerCallRef, EventRef, userData).
struct ghandler { g32 fn, ud; };
static OSStatus call_guest_handler(EventHandlerCallRef call, EventRef ev, void *p)
{
	struct ghandler *h = p;
	return (OSStatus)gcall(h->fn, 3, hobj_wrap(call), hobj_wrap(ev), h->ud);
}
static void t_upp_identity(uint32_t *args, struct hres *r) { RET(A(0)); }
static void t_InstallEventHandler(uint32_t *args, struct hres *r)
{
	struct ghandler *h = malloc(sizeof *h);	// lives as long as the handler
	h->fn = A(1);
	h->ud = A(4);
	EventHandlerRef ref = NULL;
	OSStatus rc = InstallEventHandler(hobj_unwrap(A(0)), call_guest_handler, A(2), G2H(A(3)), h, A(5) ? &ref : NULL);
	if (A(5)) U32(A(5)) = hobj_wrap(ref);
	RET(rc);
}
// Event loop timers call the program's function with (timer, userData). The
// host timer's context lives until RemoveEventLoopTimer.
struct gtimer { g32 fn, ud; EventLoopTimerRef host; struct gtimer *next; };
static struct gtimer *gtimers;
static pthread_mutex_t gtimers_lock = PTHREAD_MUTEX_INITIALIZER;
static void call_guest_timer(EventLoopTimerRef timer, void *p)
{
	struct gtimer *t = p;
	gcall(t->fn, 2, hobj_wrap(timer), t->ud);
}
// (loop, double fireDelay, double interval, UPP, userData, *outTimer)
static void t_InstallEventLoopTimer(uint32_t *args, struct hres *r)
{
	double delay, interval;
	memcpy(&delay, args + 1, 8);
	memcpy(&interval, args + 3, 8);
	if (!A(5)) { RET(paramErr); return; }
	struct gtimer *t = calloc(1, sizeof *t);
	t->fn = A(5);
	t->ud = A(6);
	OSStatus rc = InstallEventLoopTimer(hobj_unwrap(A(0)), delay, interval, call_guest_timer, t, &t->host);
	if (rc) { free(t); RET(rc); return; }
	pthread_mutex_lock(&gtimers_lock);
	t->next = gtimers;
	gtimers = t;
	pthread_mutex_unlock(&gtimers_lock);
	if (A(7)) U32(A(7)) = hobj_wrap(t->host);
	RET(noErr);
}
static void t_RemoveEventLoopTimer(uint32_t *args, struct hres *r)
{
	EventLoopTimerRef timer = hobj_unwrap(A(0));
	OSStatus rc = RemoveEventLoopTimer(timer);
	pthread_mutex_lock(&gtimers_lock);
	for (struct gtimer **slot = &gtimers; *slot; slot = &(*slot)->next)
		if ((*slot)->host == timer) {
			struct gtimer *gone = *slot;
			*slot = gone->next;
			free(gone);
			break;
		}
	pthread_mutex_unlock(&gtimers_lock);
	RET(rc);
}

static EventTargetRef w_GetApplicationEventTarget(void) { return GetApplicationEventTarget(); }
static EventQueueRef w_GetMainEventQueue(void) { return GetMainEventQueue(); }
static uint32_t w_GetEventClass(EventRef e) { return GetEventClass(e); }
static uint32_t w_GetEventKind(EventRef e) { return GetEventKind(e); }
static int w_RemoveEventHandler(EventHandlerRef h) { return RemoveEventHandler(h); }
static int w_CallNextEventHandler(EventHandlerCallRef c, EventRef e) { return CallNextEventHandler(c, e); }
// (event, name, desiredType, *actualType, bufferSize, *actualSize (ByteCount), data)
// A parameter that is itself a pointer is 4 bytes for the program and 8 for
// the host: object handles and plain pointers are converted. (From the
// DiRT 3 launcher by PipeKnight.)
static void t_GetEventParameter(uint32_t *args, struct hres *r)
{
	ByteCount n = 0;
	EventParamType t = 0;
	EventRef event = hobj_unwrap(A(0));
	EventParamType wanted = A(2);
	if (wanted == typeWildCard &&
	    GetEventParameter(event, A(1), wanted, &t, 0, NULL, NULL) == noErr)
		wanted = t;
	OSStatus rc;
	if (wanted == typeHIPoint || wanted == typeHISize) {
		// two CGFloats: doubles on the host, floats for the program
		CGFloat v[2] = { 0, 0 };
		if (A(6) && A(4) < 8) { RET(paramErr); return; }
		rc = GetEventParameter(event, A(1), wanted, &t, sizeof v, &n, v);
		if (rc == noErr) {
			if (A(6)) { float *o = G2H(A(6)); o[0] = (float)v[0]; o[1] = (float)v[1]; }
			n = 8;
		}
	} else if (wanted == typeHIObjectRef || wanted == typeVoidPtr || wanted == typeWindowRef) {
		void *pointer = NULL;
		if (A(6) && A(4) < sizeof(g32)) { RET(paramErr); return; }
		rc = GetEventParameter(event, A(1), wanted, &t, sizeof pointer, &n, &pointer);
		if (rc == noErr) {
			if (wanted == typeVoidPtr && (uintptr_t)pointer >= LOW_END) { RET(paramErr); return; }
			if (A(6)) U32(A(6)) = wanted == typeVoidPtr ? H2G(pointer) : pointer ? hobj_wrap(pointer) : 0;
			n = sizeof(g32);
		}
	} else {
		rc = GetEventParameter(event, A(1), A(2), A(3) ? &t : NULL, A(4), A(5) ? &n : NULL,
					A(6) ? G2H(A(6)) : NULL);
	}
	if (A(3)) U32(A(3)) = t;
	if (A(5)) U32(A(5)) = (uint32_t)n;
	RET(rc);
}
static int w_GetFrontProcess(ProcessSerialNumber *p) { return GetFrontProcess(p); }
static int w_SameProcess(const ProcessSerialNumber *a, const ProcessSerialNumber *b, Boolean *res) { return SameProcess(a, b, res); }
static CFDictionaryRef w_ProcessInformationCopyDictionary(const ProcessSerialNumber *p, uint32_t m) { return ProcessInformationCopyDictionary(p, m); }
static int w_SetEventParameter(EventRef e, uint32_t name, uint32_t type, uint32_t size, const void *data)
{
	if (type == typeHIObjectRef || type == typeVoidPtr) {
		if (size != sizeof(g32) || !data) return paramErr;
		g32 address;
		memcpy(&address, data, sizeof address);
		void *pointer = type == typeHIObjectRef ? hobj_unwrap(address) : G2H(address);
		return SetEventParameter(e, name, type, sizeof pointer, &pointer);
	}
	return SetEventParameter(e, name, type, size, data);
}

// ---- HIObject ----------------------------------------------------------------
// A subclass has one handler for construction and for every later event of
// its instances. Carbon calls it with the user data the class was registered
// with, then with whatever each instance stored for itself while it was
// constructed, so there is no fixed slot to keep the program handler in:
// each registered class gets its own host entry point (a libffi closure).
// (From the DiRT 3 launcher by PipeKnight.)
static void t_HIObjectCreate(uint32_t *args, struct hres *r)
{
	if (!A(2)) { RET(paramErr); return; }
	HIObjectRef object = NULL;
	OSStatus status = HIObjectCreate(hobj_unwrap(A(0)), hobj_unwrap(A(1)), &object);
	if (status == noErr) U32(A(2)) = hobj_wrap(object);
	RET(status);
}

struct hi_constructor {
	ffi_cif signature;
	ffi_closure *closure;
	g32 guest_handler;
};

static void call_hi_constructor(ffi_cif *signature, void *result, void **args, void *context)
{
	const struct hi_constructor *bridge = context;
	EventHandlerCallRef call = *(EventHandlerCallRef *)args[0];
	EventRef event = *(EventRef *)args[1];
	uintptr_t data = (uintptr_t)*(void **)args[2];
	if (data >= LOW_END) die("HIObject callback data outside guest address space");
	*(ffi_sarg *)result = (OSStatus)gcall(bridge->guest_handler, 3,
		hobj_wrap(call), hobj_wrap(event), (g32)data);
}

static void t_HIObjectRegisterSubclass(uint32_t *args, struct hres *r)
{
	// classID, baseClassID, options, handler, count, *event types, constructData, *class
	static ffi_type *types[] = { &ffi_type_pointer, &ffi_type_pointer, &ffi_type_pointer };
	struct hi_constructor *bridge = NULL;
	void *entry = NULL;
	if (A(3)) {
		bridge = calloc(1, sizeof *bridge);
		if (!bridge) { RET(memFullErr); return; }
		bridge->guest_handler = A(3);
		bridge->closure = ffi_closure_alloc(sizeof(ffi_closure), &entry);
		if (!bridge->closure ||
		    ffi_prep_cif(&bridge->signature, FFI_DEFAULT_ABI, 3, &ffi_type_sint32, types) != FFI_OK ||
		    ffi_prep_closure_loc(bridge->closure, &bridge->signature, call_hi_constructor, bridge, entry) != FFI_OK) {
			if (bridge->closure) ffi_closure_free(bridge->closure);
			free(bridge);
			RET(memFullErr);
			return;
		}
	}
	HIObjectClassRef class_ref = NULL;
	OSStatus status = HIObjectRegisterSubclass(hobj_unwrap(A(0)), hobj_unwrap(A(1)),
		A(2), (EventHandlerUPP)entry, A(4), A(5) ? G2H(A(5)) : NULL, A(6) ? G2H(A(6)) : NULL, &class_ref);
	if (status == noErr) {
		if (A(7)) U32(A(7)) = hobj_wrap(class_ref);
		// Carbon keeps the entry point for as long as the class is registered
	} else if (bridge) {
		ffi_closure_free(bridge->closure);
		free(bridge);
	}
	RET(status);
}

// Events the program makes itself and sends to a target: real ones, so its
// handlers run. (From the DiRT 3 launcher by PipeKnight.)
static void t_CreateEvent(uint32_t *args, struct hres *r)
{
	// allocator, class, kind, EventTime (a double: two words), attributes, *event
	if (!A(6)) { RET(paramErr); return; }
	EventTime time;
	memcpy(&time, args + 3, sizeof time);
	EventRef event = NULL;
	OSStatus status = CreateEvent(hobj_unwrap(A(0)), A(1), A(2), time, A(5), &event);
	if (status == noErr) U32(A(6)) = hobj_wrap(event);
	RET(status);
}
static void w_ReleaseEvent(EventRef event) { if (event) ReleaseEvent(event); }

// FindFolder answers with a volume number (2 bytes) and a folder ID (4 bytes),
// which have the same sizes on the host. (From the DiRT 3 launcher by PipeKnight.)
static int w_FindFolder(int32_t volume, uint32_t folder, uint32_t create, int16_t *out_volume, int32_t *out_directory)
{
	return FindFolder((FSVolumeRefNum)volume, folder, create != 0, out_volume, out_directory);
}

// ---- Process Manager -------------------------------------------------------
// GetProcessInformation fills a record whose i386 layout has 4-byte pointers
// and, for the application, an FSSpec (volume, parent folder, Pascal name)
// that the host no longer makes. A program asking about itself is told about
// its own executable and bundle, not about mac32. (From the DiRT 3 launcher
// by PipeKnight.)
struct process_info32 {
	uint32_t length;
	g32 name;
	ProcessSerialNumber number;
	uint32_t type, signature, mode;
	g32 location;
	uint32_t size, free_mem;
	ProcessSerialNumber launcher;
	uint32_t launch_date, active_time;
	g32 app_spec;
	uint32_t temp_mem, purgeable_temp_mem;
};

static OSErr encode_process_spec(const FSRef *ref, g32 out)
{
	FSCatalogInfo catalog = {0};
	HFSUniStr255 name;
	OSErr status = FSGetCatalogInfo(ref, kFSCatInfoVolume | kFSCatInfoParentDirID,
		&catalog, &name, NULL, NULL);
	if (status) return status;
	CFStringRef string = CFStringCreateWithCharacters(NULL, name.unicode, name.length);
	if (!string) return memFullErr;
	unsigned char *spec = G2H(out);
	Boolean ok = CFStringGetPascalString(string, spec + 6, 64, kCFStringEncodingMacRoman);
	CFRelease(string);
	if (!ok) return paramErr;
	memcpy(spec, &catalog.volume, 2);
	memcpy(spec + 2, &catalog.parentDirID, 4);
	return noErr;
}



static void t_GetProcessInformation(uint32_t *args, struct hres *r)
{
	const ProcessSerialNumber *psn = A(0) ? G2H(A(0)) : NULL;
	struct process_info32 *guest = A(1) ? G2H(A(1)) : NULL;
	const uint32_t ordinary = offsetof(struct process_info32, temp_mem);
	if (!psn || !guest || (guest->length != ordinary && guest->length != sizeof *guest)) {
		RET(paramErr);
		return;
	}
	Str31 name;
	FSRef app;
	ProcessInfoExtendedRec host = {
		.processInfoLength = guest->length == ordinary ? sizeof(ProcessInfoRec) : sizeof host,
		.processName = guest->name ? name : NULL,
		.processAppRef = guest->app_spec ? &app : NULL,
	};
	OSErr status = GetProcessInformation(psn, (ProcessInfoRec *)&host);
	if (status) { RET(status); return; }

	extern void *guest_main_cfbundle(void);
	Boolean self = psn->highLongOfPSN == 0 && psn->lowLongOfPSN == kCurrentProcess;
	if (self && guest->name) {
		const char *path = macho_image_name(0);
		const char *leaf = path ? strrchr(path, '/') : NULL;
		if (leaf) {
			size_t length = strnlen(leaf + 1, sizeof name - 1);
			name[0] = (unsigned char)length;
			memcpy(name + 1, leaf + 1, length);
		}
	}
	CFBundleRef bundle = self ? guest_main_cfbundle() : NULL;
	if (bundle) {
		CFBundleGetPackageInfo(bundle, &host.processType, &host.processSignature);
		if (guest->app_spec) {
			CFURLRef url = CFBundleCopyBundleURL(bundle);
			if (url) {
				CFURLGetFSRef(url, &app);
				CFRelease(url);
			}
		}
	}
	if (guest->app_spec && (status = encode_process_spec(&app, guest->app_spec))) {
		RET(status);
		return;
	}
	if (guest->name) memcpy(G2H(guest->name), name, (size_t)name[0] + 1);
	guest->number = host.processNumber;
	guest->type = host.processType;
	guest->signature = host.processSignature;
	guest->mode = host.processMode;
	guest->location = (uintptr_t)host.processLocation < LOW_END ? H2G(host.processLocation) : 0;
	guest->size = host.processSize;
	guest->free_mem = host.processFreeMem;
	guest->launcher = host.processLauncher;
	guest->launch_date = host.processLaunchDate;
	guest->active_time = host.processActiveTime;
	if (guest->length == sizeof *guest) {
		guest->temp_mem = host.processTempMemTotal;
		guest->purgeable_temp_mem = host.processPurgeableTempMemTotal;
	}
	RET(noErr);
}

// ---- Mouse tracking, TSM documents, Delay ---------------------------------------
// TrackMouseLocationWithOptions(port, options, timeout, *point, *modifiers, *result):
// the mouse position (global, top-left origin), the modifiers, and whether the
// button is still down; waits a little so a tracking loop does not spin
static void t_TrackMouseLocationWithOptions(uint32_t *args, struct hres *r)
{
	double timeout;
	memcpy(&timeout, args + 2, 8);
	if (timeout > 0) usleep((useconds_t)((timeout < 0.01 ? timeout : 0.01) * 1e6));
	CGEventRef e = CGEventCreate(NULL);
	CGPoint p = e ? CGEventGetLocation(e) : CGPointZero;
	if (e) CFRelease(e);
	if (A(4)) { int16_t *pt = G2H(A(4)); pt[0] = (int16_t)p.y; pt[1] = (int16_t)p.x; }
	if (A(5)) *(uint32_t *)G2H(A(5)) = GetCurrentEventKeyModifiers();
	Boolean down = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft);
	if (A(6)) *(uint16_t *)G2H(A(6)) = down ? kMouseTrackingMouseDragged : kMouseTrackingMouseReleased;
	RET(noErr);
}
// Text Services Manager documents: Cocoa handles text input, so a document
// is only a token for the program
static void t_NewTSMDocument(uint32_t *args, struct hres *r)
{
	static uint32_t next = 0x7453;	// 'tS'
	if (A(2)) *(uint32_t *)G2H(A(2)) = __sync_add_and_fetch(&next, 1);
	RET(noErr);
}
static void t_noop_ok(uint32_t *args, struct hres *r) { (void)args; RET(noErr); }
static void t_Delay(uint32_t *args, struct hres *r)
{
	(void)r;
	usleep((useconds_t)((uint64_t)A(0) * 1000000 / 60));
	if (A(1)) *(uint32_t *)G2H(A(1)) = TickCount();
}

// ---- CFNotificationCenter observers with the program's callback -----------------------
struct gobserver { g32 fn, observer, center; };
static void observer_cb(CFNotificationCenterRef center, void *ud, CFNotificationName name, const void *object, CFDictionaryRef info)
{
	(void)center;
	struct gobserver *o = ud;
	gcall(o->fn, 5, o->center, o->observer, name ? hobj_wrap((void *)name) : 0,
	      object ? hobj_wrap((void *)object) : 0, info ? hobj_wrap((void *)info) : 0);
}
// AddObserver(center, observer, callback, name, object, suspensionBehavior)
static void t_CFNotificationCenterAddObserver(uint32_t *args, struct hres *r)
{
	(void)r;
	struct gobserver *o = calloc(1, sizeof *o);
	*o = (struct gobserver){ A(2), A(1), A(0) };
	CFNotificationCenterAddObserver(hobj_unwrap(A(0)), o, observer_cb, A(3) ? hobj_unwrap(A(3)) : NULL,
					A(4) ? hobj_unwrap(A(4)) : NULL, (CFNotificationSuspensionBehavior)A(5));
}
static void w_CFNotificationCenterPostNotification(CFNotificationCenterRef c, CFStringRef name, const void *object,
						   CFDictionaryRef info, uint32_t now)
{
	CFNotificationCenterPostNotification(c, name, object, info, now & 0xff);
}
// CFPropertyListCreateWithData(alloc, data, options, *format, *error): the
// format is a CFIndex (4 bytes on i386)
static void t_CFPropertyListCreateWithData(uint32_t *args, struct hres *r)
{
	CFPropertyListFormat format = 0;
	CFErrorRef error = NULL;
	CFPropertyListRef p = CFPropertyListCreateWithData(A(0) ? hobj_unwrap(A(0)) : NULL, hobj_unwrap(A(1)), A(2),
							   A(3) ? &format : NULL, A(4) ? &error : NULL);
	if (A(3)) *(int32_t *)G2H(A(3)) = (int32_t)format;
	if (A(4)) *(g32 *)G2H(A(4)) = error ? hobj_wrap((void *)error) : 0;
	RET(p ? hobj_wrap((void *)p) : 0);
}

// GetProcessBundleLocation for this process is the program's bundle, not
// mac32's (for a program without one, its executable). Feral games look for
// their data folder next to it.
static void t_GetProcessBundleLocation(uint32_t *args, struct hres *r)
{
	const ProcessSerialNumber *psn = A(0) ? G2H(A(0)) : NULL;
	FSRef *location = A(1) ? G2H(A(1)) : NULL;
	if (!psn || !location) { RET(paramErr); return; }
	ProcessSerialNumber me = { 0, kCurrentProcess };
	Boolean self = psn->highLongOfPSN == 0 && psn->lowLongOfPSN == kCurrentProcess;
	if (!self && !GetCurrentProcess(&me)) SameProcess(psn, &me, &self);
	if (!self) { RET(GetProcessBundleLocation(psn, location)); return; }

	extern void *guest_main_cfbundle(void);
	extern Boolean guest_has_bundle(void);
	CFURLRef url = NULL;
	if (guest_has_bundle()) url = CFBundleCopyBundleURL(guest_main_cfbundle());
	else {
		const char *path = macho_image_name(0);
		if (path) url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
	}
	Boolean found = url && CFURLGetFSRef(url, location);
	if (url) CFRelease(url);
	RET(found ? noErr : fnfErr);
}

static struct hfn legacy_fns[] = {
	R("_TrackMouseLocationWithOptions", t_TrackMouseLocationWithOptions), R("_NewTSMDocument", t_NewTSMDocument),
	R("_DeleteTSMDocument", t_noop_ok), R("_Delay", t_Delay),
	R("_CFNotificationCenterAddObserver", t_CFNotificationCenterAddObserver),
	G("_CFNotificationCenterPostNotification", w_CFNotificationCenterPostNotification, "v:ooooB"),
	R("_CFPropertyListCreateWithData", t_CFPropertyListCreateWithData),
	R("_tcgetattr", t_tcgetattr), R("_tcsetattr", t_tcsetattr),
	R("_fstatvfs", t_fstatvfs), R("_statvfs", t_statvfs),
	R("_NewEventHandlerUPP", t_upp_identity), R("_DisposeEventHandlerUPP", t_nothing),
	R("_InstallEventHandler", t_InstallEventHandler),
	R("_InstallEventLoopTimer", t_InstallEventLoopTimer), R("_RemoveEventLoopTimer", t_RemoveEventLoopTimer),
	R("_HIObjectCreate", t_HIObjectCreate), R("_HIObjectRegisterSubclass", t_HIObjectRegisterSubclass),
	G("_HIObjectCopyClassID", HIObjectCopyClassID, "o:o"), G("_HIObjectGetEventTarget", HIObjectGetEventTarget, "o:o"),
	R("_CreateEvent", t_CreateEvent), G("_RetainEvent", RetainEvent, "o:o"),
	G("_ReleaseEvent", w_ReleaseEvent, "v:o"), G("_GetEventTime", GetEventTime, "d:o"),
	G("_GetEventDispatcherTarget", GetEventDispatcherTarget, "o:"),
	G("_SendEventToEventTarget", SendEventToEventTarget, "i:oo"),
	G("_AddEventTypesToHandler", AddEventTypesToHandler, "i:oup"),
	G("_RemoveEventTypesFromHandler", RemoveEventTypesFromHandler, "i:oup"),
	G("_GetApplicationEventTarget", w_GetApplicationEventTarget, "o:"), G("_GetMainEventQueue", w_GetMainEventQueue, "o:"),
	G("_GetEventClass", w_GetEventClass, "u:o"), G("_GetEventKind", w_GetEventKind, "u:o"),
	G("_RemoveEventHandler", w_RemoveEventHandler, "i:o"), G("_CallNextEventHandler", w_CallNextEventHandler, "i:oo"),
	G("_GetFrontProcess", w_GetFrontProcess, "i:p"), G("_SameProcess", w_SameProcess, "i:ppp"),
	G("_ProcessInformationCopyDictionary", w_ProcessInformationCopyDictionary, "o:pu"),
	G("_FindFolder", w_FindFolder, "i:iuupp"),
	R("_GetProcessInformation", t_GetProcessInformation), R("_GetProcessBundleLocation", t_GetProcessBundleLocation),
	R("_GetEventParameter", t_GetEventParameter), G("_SetEventParameter", w_SetEventParameter, "i:ouuup"),
	G("_geteuid", w_geteuid, "u:"), G("_getgid", w_getgid, "u:"), G("_getegid", w_getegid, "u:"), G("_setuid", w_setuid, "i:u"),
	G("_stpcpy", w_stpcpy, "u:up"), R("_strsep", t_strsep),
	R("_strtod_l", t_strtod_l), R("_strtof_l", t_strtof_l), R("_strtold_l", t_strtold_l), R("_strtold", t_strtold),
	R("_strtoll_l", t_strtoll_l), R("_strtoull_l", t_strtoull_l), R("____mb_cur_max_l", t_mb_cur_max_l),
	R("____tolower_l", t_tolower_l), R("____toupper_l", t_toupper_l), R("___maskrune_l", t_maskrune_l),
	R("_btowc_l", t_btowc_l), R("_wctob_l", t_wctob_l), R("_mbrlen_l", t_mbrlen_l), R("_mbrtowc_l", t_mbrtowc_l),
	R("_mbtowc_l", t_mbtowc_l), R("_wcrtomb_l", t_wcrtomb_l), R("_mbsnrtowcs_l", t_mbsnrtowcs_l),
	R("_mbsrtowcs_l", t_mbsrtowcs_l), R("_wcsnrtombs_l", t_wcsnrtombs_l), R("_strcoll_l", t_strcoll_l),
	R("_strxfrm_l", t_strxfrm_l), R("_wcscoll_l", t_wcscoll_l), R("_wcsxfrm_l", t_wcsxfrm_l),
	R("_snprintf_l", t_snprintf_l), R("_asprintf_l", t_asprintf_l),
	R("_clock_gettime", t_clock_gettime), R("_clock_getres", t_clock_getres),
	G("_clock_gettime_nsec_np", w_clock_gettime_nsec_np, "l:u"),
	R("_catopen", t_catopen), R("_catgets", t_catgets), R("_catclose", t_catclose),
	R("_newlocale", t_newlocale), R("_uselocale", t_uselocale), R("_freelocale", t_freelocale),
	D("_kCFPreferencesCurrentApplication", 4, init_cfprefs_app), D("_in6addr_any", 16, init_in6addr_any),
	G("_inet_pton", w_inet_pton, "i:ipp"), R("_inet_ntop", t_inet_ntop), G("_if_nametoindex", w_if_nametoindex, "u:p"),
	G("_socketpair", w_socketpair, "i:iiip"), G("_socketpair$UNIX2003", w_socketpair, "i:iiip"),
	R("_semaphore_create", m32_semaphore_create),
	G("_semaphore_destroy", semaphore_destroy, "i:uu"),
	G("_semaphore_wait", semaphore_wait, "i:u"),
	G("_semaphore_signal", semaphore_signal, "i:u"),
	G("_semaphore_signal_all", semaphore_signal_all, "i:u"),
	R("_semaphore_timedwait", m32_semaphore_timedwait),
	G("_semaphore_wait_signal", semaphore_wait_signal, "i:uu"),
	R("_aglQueryRendererInfoForCGDirectDisplayIDs", m32_agl_query),
	R("_aglDescribeRenderer", m32_agl_describe),
	R("_aglNextRendererInfo", m32_agl_next),
	R("_aglDestroyRendererInfo", m32_agl_destroy),
	G("_sem_init", w_sem_init, "i:piu"), R("_sem_wait", t_sem_wait), R("_sem_wait$UNIX2003", t_sem_wait),
	R("_sem_post", t_sem_post), G("_sem_destroy", w_sem_destroy, "i:p"), R("_sem_trywait", t_sem_trywait),
	R("_sem_open", t_sem_open), R("_sem_close", t_sem_close), G("_sem_unlink", w_sem_unlink, "i:p"),
	G("_poll", w_poll, "i:pui"), G("_poll$UNIX2003", w_poll, "i:pui"),
	R("_pthread_setcancelstate", t_setcancelstate), R("_pthread_setcancelstate$UNIX2003", t_setcancelstate),
	R("_pthread_testcancel", t_testcancel), R("_pthread_testcancel$UNIX2003", t_testcancel),
	G("_nrand48", w_nrand48, "i:p"), G("_jrand48", w_jrand48, "i:p"), G("_erand48", w_erand48, "d:p"),
	R("_div", t_div), R("_lldiv", t_lldiv),
	G("_dirname", w_dirname, "S:p"), G("_basename", w_basename, "S:p"),
	G("_daemon", w_daemon, "i:ii"), G("_daemon$1050", w_daemon, "i:ii"),
	R("_backtrace", t_backtrace), R("_backtrace_symbols_fd", t_nothing),
	R("___vsprintf_chk", t_vsprintf_chk), R("_syslog", t_syslog),
	G("_rint", w_rint, "d:d"), G("_lrint", w_lrint, "i:d"), G("_lrintf", w_lrintf, "i:f"), G("___fpclassifyd", w_fpclassifyd, "i:d"), G("___fpclassifyf", w_fpclassifyf, "i:f"),
	G("_mlock", w_mlock, "i:pu"), G("_munlock", w_munlock, "i:pu"), G("_madvise", w_madvise, "i:pui"), G("_mkstemp", w_mkstemp, "i:p"),
	R("_if_indextoname", t_if_indextoname), G("_inet_net_pton", w_inet_net_pton, "i:ippu"), R("_getservbyport", t_getservbyport),
	R("_malloc_default_zone", t_zero), R("_malloc_get_all_zones", t_malloc_get_all_zones), R("_malloc_zone_print", t_nothing),
	G("_swab", w_swab, "v:ppi"), G("_fchdir", w_fchdir, "i:i"), G("_setpriority", w_setpriority, "i:iui"),
	G("_putenv", w_putenv, "i:p"), G("_putenv$UNIX2003", w_putenv, "i:p"), G("_link", w_link, "i:pp"),
	G("___popcountsi2", w_popcount, "i:u"), G("_uname", w_uname, "i:p"), G("_srandomdev", w_srandomdev, "v:"),
	R("_pthread_atfork", t_atfork),
	R("_writev", t_writev), R("_writev$UNIX2003", t_writev), R("_readv", t_readv), R("_readv$UNIX2003", t_readv),
	R("_sendmsg", t_sendmsg), R("_sendmsg$UNIX2003", t_sendmsg), R("_recvmsg", t_recvmsg), R("_recvmsg$UNIX2003", t_recvmsg),
	R("_utimes", t_utimes), R("_setitimer", t_setitimer),
	G("__dyld_image_count", w_dyld_image_count, "u:"), R("__dyld_get_image_name", t_dyld_get_image_name),
	G("__dyld_get_image_header", w_dyld_get_image_header, "u:u"),
	G("__dyld_get_image_vmaddr_slide", w_dyld_get_image_vmaddr_slide, "i:u"),
	R("_libiconv_set_relocation_prefix", t_libiconv_set_relocation_prefix),
	G("_shm_open", w_shm_open, "i:pii"), G("_shm_unlink", w_shm_unlink, "i:p"),
	G("_sigwait", w_sigwait, "i:pp"), G("_sigwait$UNIX2003", w_sigwait, "i:pp"),
	G("_CFLocaleCopyAvailableLocaleIdentifiers", w_CFLocaleCopyAvailableLocaleIdentifiers, "o:"),
	G("_CFBundleCopyLocalizationsForPreferences", w_CFBundleCopyLocalizationsForPreferences, "o:oo"),
	D("_mach_init_routine", 4, init_zero_ptr), D("__cthread_init_routine", 4, init_zero_ptr),
	R("__keymgr_get_and_lock_processwide_ptr", t_keymgr_get_and_lock),
	R("__keymgr_get_and_lock_processwide_ptr_2", t_keymgr_get_and_lock_2),
	R("__keymgr_set_and_unlock_processwide_ptr", t_keymgr_set_and_unlock),
	R("___keymgr_dwarf2_register_sections", t_nothing),
	D("_errno", 4, init_errno), D("_tzname", 8, init_tzname),
	G("_nl_langinfo", w_nl_langinfo, "S:i"), G("_strsignal", w_strsignal, "S:i"),
	R("_NXGetLocalArchInfo", t_NXGetLocalArchInfo),
	R("_getifaddrs", t_getifaddrs), R("_freeifaddrs", t_freeifaddrs),
	R("_getaddrinfo", t_getaddrinfo), R("_freeaddrinfo", t_freeaddrinfo),
	G("_getnameinfo", w_getnameinfo, "i:pupupui"), G("_gai_strerror", w_gai_strerror, "S:i"),
	G("_gzdopen", w_gzdopen, "o:ip"), G("_gzopen", w_gzopen, "o:pp"), G("_gzread", w_gzread, "i:opu"),
	G("_gzwrite", w_gzwrite, "i:opu"), G("_gzclose", w_gzclose, "i:o"), G("_gzerror", w_gzerror, "S:op"),
	G("_zlibVersion", w_zlibVersion, "S:"),
	G("_CFURLCreateFromFileSystemRepresentation", w_CFURLCreateFromFileSystemRepresentation, "o:ppii"),
	G("_CFURLGetFSRef", w_CFURLGetFSRef, "b:op"), G("_FSRefMakePath", w_FSRefMakePath, "i:ppu"),
	G("_FSCompareFSRefs", w_FSCompareFSRefs, "i:pp"),
	G("_FSCreateDirectoryUnicode", w_FSCreateDirectoryUnicode, "i:pupupppp"),
	G("_FSGetCatalogInfo", w_FSGetCatalogInfo, "i:pupppp"),
	G("_FSpMakeFSRef", w_FSpMakeFSRef, "i:pp"),
	G("_CGBitmapContextCreateImage", w_CGBitmapContextCreateImage, "o:o"), G("_CGImageRelease", w_CGImageRelease, "v:o"),
	G("_CGContextSetInterpolationQuality", w_CGContextSetInterpolationQuality, "v:oi"),
	R("_CGDataProviderCreateWithData", t_CGDataProviderCreateWithData),
	R("_CGImageCreateWithJPEGDataProvider", t_CGImageCreateWithJPEGDataProvider),
	R("_CGImageCreateWithPNGDataProvider", t_CGImageCreateWithPNGDataProvider),
	R("_CGContextDrawImage", t_CGContextDrawImage), R("_CGImageCreateWithImageInRect", t_CGImageCreateWithImageInRect),
	R("_CGImageCreate", t_CGImageCreate), R("_CGContextSetLineDash", t_CGContextSetLineDash),
	R("_CGPathMoveToPoint", t_CGPathMoveToPoint), R("_CGPathAddLineToPoint", t_CGPathAddLineToPoint),
	R("_CGPathAddArcToPoint", t_CGPathAddArcToPoint),
	G("_CGImageDestinationCreateWithURL", CGImageDestinationCreateWithURL, "o:ooio"),
	G("_CGImageSourceGetCount", CGImageSourceGetCount, "i:o"),
	D("_kCGImageDestinationLossyCompressionQuality", 4, init_lossy), D("_kCGImagePropertyTIFFDictionary", 4, init_tiff),
	D("_kCGImagePropertyTIFFCompression", 4, init_tiff_compression), D("_kCGImagePropertyTIFFCopyright", 4, init_tiff_copyright),
	D("_kCGImagePropertyTIFFDateTime", 4, init_tiff_date), D("_kCGImagePropertyTIFFDocumentName", 4, init_tiff_document),
	D("_kCGImagePropertyTIFFImageDescription", 4, init_tiff_description), D("_kCGImagePropertyTIFFSoftware", 4, init_tiff_software),
	R("_CMGetSystemProfile", t_CMGetSystemProfile), R("_CMCloseProfile", t_zero),
	R("_CGDisplayRestoreColorSyncSettings", t_nothing),
	G("_CGColorSpaceCreateWithPlatformColorSpace", w_CGColorSpaceCreateWithPlatformColorSpace, "o:p"),
};

void thunks_legacy_init(void) { REGISTER(legacy_fns); }
