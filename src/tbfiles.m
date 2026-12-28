// File Manager for Apple's 32-bit QuickTime 7 (see toolbox.c): one table of
// open forks behind the FS, FSp and PB calls, so a reference number from any of
// them works in all. Parameter blocks are the i386 ones, packed to 2 bytes.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#include "toolbox.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// ---- open forks ------------------------------------------------------------------------------
struct fork { int fd; int64_t pos; int perm; char path[PATH_MAX]; };
static struct fork *forks[1024];
static pthread_mutex_t flk = PTHREAD_MUTEX_INITIALIZER;
enum { FIRST = 100 };

static int oserr(int e)
{
	switch (e) {
	case 0: return 0;
	case ENOENT: return -43;
	case ENOTDIR: return -120;
	case EEXIST: return -48;
	case ENOSPC: return -34;
	case EROFS: return -44;
	case EACCES: case EPERM: return -54;
	case EMFILE: case ENFILE: return -42;
	case EISDIR: return -43;
	default: return -36;
	}
}
int tb_fsref_path(g32 ref, char *out)
{
	return ref ? (int16_t)FSRefMakePath(G2H(ref), (UInt8 *)out, PATH_MAX) : -50;
}
int tb_fork_open(const char *path, int rsrc, int perm)
{
	char p[PATH_MAX];
	snprintf(p, sizeof p, rsrc ? "%s/..namedfork/rsrc" : "%s", path);
	int want = perm & 3, fd = -1;
	if (want != 1) fd = open(p, O_RDWR);
	if (fd < 0 && want != 2 && want != 3) fd = open(p, O_RDONLY);
	if (fd < 0) return oserr(errno);
	fcntl(fd, F_SETFD, FD_CLOEXEC);
	struct fork *f = calloc(1, sizeof *f);
	f->fd = fd;
	f->perm = perm;
	strlcpy(f->path, path, sizeof f->path);
	pthread_mutex_lock(&flk);
	int i = 0;
	while (i < 1024 && forks[i]) i++;
	if (i < 1024) forks[i] = f;
	pthread_mutex_unlock(&flk);
	if (i == 1024) { close(fd); free(f); return -42; }
	LOG("open file %d: %s%s\n", i + FIRST, path, rsrc ? " (resource fork)" : "");
	return i + FIRST;
}
static struct fork *fork_of(int ref) { ref = (int16_t)ref - FIRST; return ref >= 0 && ref < 1024 ? forks[ref] : NULL; }
static int fork_close(int ref)
{
	struct fork *f = fork_of(ref);
	if (!f) return -51;		// rfNumErr
	forks[(int16_t)ref - FIRST] = NULL;
	close(f->fd);
	free(f);
	return 0;
}
static int64_t fork_size(struct fork *f) { struct stat s; return fstat(f->fd, &s) ? 0 : s.st_size; }
// position modes: 0 at the mark, 1 from the start, 2 from the end, 3 from the mark
static int fork_seek(struct fork *f, int mode, int64_t off, int64_t *at)
{
	int64_t base = (mode & 3) == 1 ? 0 : (mode & 3) == 2 ? fork_size(f) : f->pos;
	int64_t p = (mode & 3) ? base + off : base;
	if (p < 0) return -40;		// posErr
	*at = p;
	return 0;
}
static int fork_io(int ref, int wr, int mode, int64_t off, uint32_t n, g32 buf, uint32_t *did)
{
	struct fork *f = fork_of(ref);
	if (did) *did = 0;
	if (!f) return -51;
	int64_t at;
	int e = fork_seek(f, mode, off, &at);
	if (e) return e;
	uint32_t got = 0;
	while (got < n) {
		ssize_t k = wr ? pwrite(f->fd, (char *)G2H(buf) + got, n - got, at + got) : pread(f->fd, (char *)G2H(buf) + got, n - got, at + got);
		if (k < 0 && errno == EINTR) continue;
		if (k < 0) { e = errno == EFAULT ? -50 : oserr(errno); break; }
		if (!k) { e = -39; break; }	// eofErr
		got += (uint32_t)k;
	}
	f->pos = at + got;
	if (did) *did = got;
	return e;
}
int tb_read_whole(const char *path, int rsrc, uint8_t **data, size_t *n)
{
	char p[PATH_MAX];
	snprintf(p, sizeof p, rsrc ? "%s/..namedfork/rsrc" : "%s", path);
	int fd = open(p, O_RDONLY);
	struct stat s;
	if (fd < 0) return -1;
	if (fstat(fd, &s) || !S_ISREG(s.st_mode) || s.st_size < 16 || s.st_size > 64 << 20) { close(fd); return -1; }
	*data = malloc((size_t)s.st_size);
	*n = (size_t)s.st_size;
	ssize_t k = read(fd, *data, *n);
	close(fd);
	if (k != (ssize_t)*n) { free(*data); return -1; }
	return 0;
}
static int is_rsrc_name(uint32_t n, g32 name)	// "RESOURCE_FORK"; the data fork's name is empty
{
	return n == 13 && name && P16(name) == 'R';
}

// ---- calls -------------------------------------------------------------------------------------
static int64_t arg64(const uint32_t *args, int i) { return (int64_t)((uint64_t)A(i) | (uint64_t)A(i + 1) << 32); }

static int open_ref(g32 ref, int rsrc, int perm, g32 out)
{
	char p[PATH_MAX];
	int n = tb_fsref_path(ref, p);
	if (!n) n = tb_fork_open(p, rsrc, perm);
	if (out) P16(out) = (uint16_t)(n > 0 ? n : 0);
	return n > 0 ? 0 : n;
}
static void t_FSOpenFork(uint32_t *args, struct hres *r) { RET(open_ref(A(0), is_rsrc_name(A(1), A(2)), A(3) & 0xff, A(4))); }
static void t_FSCloseFork(uint32_t *args, struct hres *r) { RET(fork_close((int)A(0))); }
static void t_FSReadFork(uint32_t *args, struct hres *r) { RET(fork_io((int)A(0), 0, A(1) & 0xffff, arg64(args, 2), A(4), A(5), A(6) ? G2H(A(6)) : NULL)); }
static void t_FSWriteFork(uint32_t *args, struct hres *r) { RET(fork_io((int)A(0), 1, A(1) & 0xffff, arg64(args, 2), A(4), A(5), A(6) ? G2H(A(6)) : NULL)); }
static void t_FSGetForkSize(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of((int)A(0));
	if (f) *(int64_t *)G2H(A(1)) = fork_size(f);
	RET(f ? 0 : -51);
}
static int set_size(int ref, int mode, int64_t off)
{
	struct fork *f = fork_of(ref);
	int64_t at;
	if (!f) return -51;
	int e = fork_seek(f, mode, off, &at);
	return e ? e : ftruncate(f->fd, at) ? oserr(errno) : 0;
}
static void t_FSSetForkSize(uint32_t *args, struct hres *r) { RET(set_size((int)A(0), A(1) & 0xffff, arg64(args, 2))); }
static void t_FSGetForkPosition(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of((int)A(0));
	if (f) *(int64_t *)G2H(A(1)) = f->pos;
	RET(f ? 0 : -51);
}
static void t_FSSetForkPosition(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of((int)A(0));
	RET(f ? fork_seek(f, A(1) & 0xffff, arg64(args, 2), &f->pos) : -51);
}
static void t_FSClose(uint32_t *args, struct hres *r) { RET(fork_close((int)A(0))); }
static void t_FSRead(uint32_t *args, struct hres *r) { uint32_t n = 0; int e = fork_io((int)A(0), 0, 0, 0, P32(A(1)), A(2), &n); P32(A(1)) = n; RET(e); }
static void t_FSWrite(uint32_t *args, struct hres *r) { uint32_t n = 0; int e = fork_io((int)A(0), 1, 0, 0, P32(A(1)), A(2), &n); P32(A(1)) = n; RET(e); }
static void t_GetEOF(uint32_t *args, struct hres *r) { struct fork *f = fork_of((int)A(0)); if (f) P32(A(1)) = (uint32_t)fork_size(f); RET(f ? 0 : -51); }
static void t_SetEOF(uint32_t *args, struct hres *r) { RET(set_size((int)A(0), 1, (int32_t)A(1))); }
static void t_GetFPos(uint32_t *args, struct hres *r) { struct fork *f = fork_of((int)A(0)); if (f) P32(A(1)) = (uint32_t)f->pos; RET(f ? 0 : -51); }
static void t_SetFPos(uint32_t *args, struct hres *r) { struct fork *f = fork_of((int)A(0)); RET(f ? fork_seek(f, A(1) & 0xffff, (int32_t)A(2), &f->pos) : -51); }

// FSSpec calls
static int spec_path(g32 spec, char *p) { return mac32_fsspec_path(G2H(spec), p, PATH_MAX); }
static void t_FSpOpenDF(uint32_t *args, struct hres *r)
{
	char p[PATH_MAX];
	int n = spec_path(A(0), p);
	if (!n) n = tb_fork_open(p, 0, (int8_t)A(1));
	P16(A(2)) = (uint16_t)(n > 0 ? n : 0);
	RET(n > 0 ? 0 : n);
}
static int make_file(const char *p)
{
	int fd = open(p, O_WRONLY | O_CREAT | O_EXCL, 0644);
	if (fd < 0) return oserr(errno);
	close(fd);
	return 0;
}
static void t_FSpCreate(uint32_t *args, struct hres *r) { char p[PATH_MAX]; int e = spec_path(A(0), p); RET(e ? e : make_file(p)); }
static void t_FSpDelete(uint32_t *args, struct hres *r)
{
	char p[PATH_MAX];
	int e = spec_path(A(0), p);
	RET(e ? e : unlink(p) ? oserr(errno) : 0);
}
static void t_FSpGetFInfo(uint32_t *args, struct hres *r)
{
	// FInfo, 16 bytes: type, creator, flags, location, folder
	char p[PATH_MAX];
	int e = spec_path(A(0), p);
	FSRef ref;
	FSCatalogInfo ci;
	memset(G2H(A(1)), 0, 16);
	if (!e) e = (int16_t)FSPathMakeRef((UInt8 *)p, &ref, NULL);
	if (!e) e = (int16_t)FSGetCatalogInfo(&ref, kFSCatInfoFinderInfo, &ci, NULL, NULL, NULL);
	if (!e) memcpy(G2H(A(1)), ci.finderInfo, 16);
	RET(e);
}
static void t_FSDeleteObject(uint32_t *args, struct hres *r) { char p[PATH_MAX]; int e = tb_fsref_path(A(0), p); RET(e ? e : remove(p) ? oserr(errno) : 0); }

// (parent, nameLen, name, whichInfo, info, FSRef *out, FSSpec *out)
static void t_FSCreateFileUnicode(uint32_t *args, struct hres *r)
{
	FSRef made;
	int e = (int16_t)FSCreateFileUnicode(G2H(A(0)), A(1), G2H(A(2)), 0, NULL, &made, NULL);
	if (!e && A(5)) memcpy(G2H(A(5)), &made, sizeof made);
	RET(e);
}
// (parent, nameLen, name, whichInfo, info, forkLen, fork, FSRef *out, FSSpec *out):
// the empty file is enough, for the resource calls take a file with no map as empty
static void t_FSCreateResourceFile(uint32_t *args, struct hres *r)
{
	FSRef made;
	int e = (int16_t)FSCreateFileUnicode(G2H(A(0)), A(1), G2H(A(2)), 0, NULL, &made, NULL);
	if (!e && A(7)) memcpy(G2H(A(7)), &made, sizeof made);
	RET(e);
}
static void t_FSGetResourceForkName(uint32_t *args, struct hres *r) { RET((int16_t)FSGetResourceForkName(G2H(A(0)))); }
static int w_FSMakeFSRefUnicode(const FSRef *parent, uint32_t n, const UniChar *name, uint32_t enc, FSRef *out)
{
	return (int16_t)FSMakeFSRefUnicode(parent, n, name, enc, out);
}

// ---- parameter blocks -------------------------------------------------------------------------
enum { PB_COMPLETION = 12, PB_RESULT = 16, PB_NAME = 18, PB_VREF = 22, PB_REF = 24, PB_PERM = 27, PB_FSREF = 28, PB_MISC = 28,
       PB_BUF = 32, PB_REQ = 36, PB_ACT = 40, PB_MODE = 44, PB_OFF = 46, PB_FNLEN = 64, PB_FNAME = 68 };
static uint32_t finish(g32 pb, int e) { P16(pb + PB_RESULT) = (uint16_t)e; return (uint32_t)e; }
static int64_t at64(g32 a) { int64_t v; memcpy(&v, G2H(a), 8); return v; }
static void put64(g32 a, int64_t v) { memcpy(G2H(a), &v, 8); }

static int pb_io(g32 pb, int wr, int big)
{
	uint32_t did = 0;
	int ref = P16(pb + PB_REF);
	int e = fork_io(ref, wr, P16(pb + PB_MODE), big ? at64(pb + PB_OFF) : (int32_t)P32(pb + PB_OFF), P32(pb + PB_REQ), P32(pb + PB_BUF), &did);
	P32(pb + PB_ACT) = did;
	struct fork *f = fork_of(ref);
	if (f) { if (big) put64(pb + PB_OFF, f->pos); else P32(pb + PB_OFF) = (uint32_t)f->pos; }
	return e;
}
static void t_PBReadForkSync(uint32_t *args, struct hres *r) { RET(finish(A(0), pb_io(A(0), 0, 1))); }
static void t_PBWriteForkSync(uint32_t *args, struct hres *r) { RET(finish(A(0), pb_io(A(0), 1, 1))); }
static void t_PBReadSync(uint32_t *args, struct hres *r) { RET(finish(A(0), pb_io(A(0), 0, 0))); }
static void t_PBWriteSync(uint32_t *args, struct hres *r) { RET(finish(A(0), pb_io(A(0), 1, 0))); }
// "Async" does the work at once and then calls the completion routine
static void async(g32 pb, int e, struct hres *r)
{
	finish(pb, e);
	if (P32(pb + PB_COMPLETION)) gcall(P32(pb + PB_COMPLETION), 1, pb);
	RET(0);
}
static void t_PBReadForkAsync(uint32_t *args, struct hres *r) { async(A(0), pb_io(A(0), 0, 1), r); }
static void t_PBWriteForkAsync(uint32_t *args, struct hres *r) { async(A(0), pb_io(A(0), 1, 1), r); }
static void t_PBReadAsync(uint32_t *args, struct hres *r) { async(A(0), pb_io(A(0), 0, 0), r); }
static void t_PBWriteAsync(uint32_t *args, struct hres *r) { async(A(0), pb_io(A(0), 1, 0), r); }
static void t_PBCloseSync(uint32_t *args, struct hres *r) { RET(finish(A(0), fork_close(P16(A(0) + PB_REF)))); }
static void t_PBOpenForkSync(uint32_t *args, struct hres *r)
{
	g32 pb = A(0);
	RET(finish(pb, open_ref(P32(pb + PB_FSREF), is_rsrc_name(P32(pb + PB_FNLEN), P32(pb + PB_FNAME)), P8(pb + PB_PERM), pb + PB_REF)));
}
static void t_PBGetForkSizeSync(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of(P16(A(0) + PB_REF));
	if (f) put64(A(0) + PB_OFF, fork_size(f));
	RET(finish(A(0), f ? 0 : -51));
}
static void t_PBSetForkSizeSync(uint32_t *args, struct hres *r) { RET(finish(A(0), set_size(P16(A(0) + PB_REF), P16(A(0) + PB_MODE), at64(A(0) + PB_OFF)))); }
static void t_PBGetForkPositionSync(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of(P16(A(0) + PB_REF));
	if (f) put64(A(0) + PB_OFF, f->pos);
	RET(finish(A(0), f ? 0 : -51));
}
static void t_PBGetEOFSync(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of(P16(A(0) + PB_REF));
	if (f) P32(A(0) + PB_MISC) = (uint32_t)fork_size(f);
	RET(finish(A(0), f ? 0 : -51));
}
static void t_PBSetEOFSync(uint32_t *args, struct hres *r) { RET(finish(A(0), set_size(P16(A(0) + PB_REF), 1, (int32_t)P32(A(0) + PB_MISC)))); }
static void t_PBGetFPosSync(uint32_t *args, struct hres *r)
{
	struct fork *f = fork_of(P16(A(0) + PB_REF));
	if (f) { P32(A(0) + PB_OFF) = (uint32_t)f->pos; P32(A(0) + PB_REQ) = P32(A(0) + PB_ACT) = 0; }
	RET(finish(A(0), f ? 0 : -51));
}
static void t_PBFlush(uint32_t *args, struct hres *r) { RET(finish(A(0), 0)); }

// ---- names by volume and directory ---------------------------------------------------------------
// A directory id is mac32's own (legacy.m): an index into its table of paths,
// with one fixed volume number.
enum { VOL = -32000 };
static int spec_from(int16_t v, uint32_t dir, g32 name, g32 spec)	// noErr, or fnfErr with the spec filled in
{
	uint8_t s[70] = {0};
	if (!v) v = VOL;
	memcpy(s, &v, 2);
	memcpy(s + 2, &dir, 4);
	uint8_t n = name ? P8(name) : 0;
	if (n > 63) return -37;		// bdNamErr
	if (n) memcpy(s + 6, G2H(name), n + 1u);
	if (spec) memcpy(G2H(spec), s, 70);
	char p[PATH_MAX];
	struct stat st;
	if (mac32_fsspec_path(s, p, sizeof p)) return -43;
	return stat(p, &st) ? -43 : 0;
}
static int vd_path(int16_t v, uint32_t dir, g32 name, char *p)
{
	g32 tmp = gmalloc(70);
	int e = spec_from(v, dir, name, tmp);
	if (!e || e == -43) e = mac32_fsspec_path(G2H(tmp), p, PATH_MAX);
	gfree(tmp);
	return e;
}
static void t_FSMakeFSSpec(uint32_t *args, struct hres *r) { RET(spec_from((int16_t)A(0), A(1), A(2), A(3))); }
static void t_FindFolder(uint32_t *args, struct hres *r)
{
	// (volume, type, create, short *volume, SInt32 *dir)
	FSRef ref;
	char p[PATH_MAX];
	int e = (int16_t)FSFindFolder((int16_t)A(0), A(1), A(2) & 0xff, &ref);
	if (!e) e = (int16_t)FSRefMakePath(&ref, (UInt8 *)p, sizeof p);
	if (A(3)) P16(A(3)) = (uint16_t)VOL;
	P32(A(4)) = e ? 0 : (uint32_t)mac32_fsspec_dir(p);
	RET(e);
}
static uint32_t macdate(time_t t) { return (uint32_t)(t + 2082844800); }
static void t_PBGetCatInfoSync(uint32_t *args, struct hres *r)
{
	g32 pb = A(0);
	char p[PATH_MAX];
	struct stat s;
	if ((int16_t)P16(pb + 28) > 0) { RET(finish(pb, -43)); return; }	// no listing by index
	int e = vd_path((int16_t)P16(pb + 22), P32(pb + 48), (int16_t)P16(pb + 28) < 0 ? 0 : P32(pb + 18), p);
	if (!e && stat(p, &s)) e = oserr(errno);
	if (!e) {
		memset((char *)G2H(pb) + 30, 0, 74);
		P8(pb + 30) = S_ISDIR(s.st_mode) ? 16 : 0;
		if (S_ISDIR(s.st_mode)) P32(pb + 48) = (uint32_t)mac32_fsspec_dir(p);
		else { P32(pb + 48) = (uint32_t)s.st_ino; P32(pb + 54) = P32(pb + 58) = (uint32_t)s.st_size; }
		P32(pb + 72) = macdate(s.st_birthtime);
		P32(pb + 76) = macdate(s.st_mtime);
		char *slash = strrchr(p, '/');
		if (slash && slash != p) *slash = 0;
		P32(pb + 100) = (uint32_t)mac32_fsspec_dir(p);
	}
	RET(finish(pb, e));
}
static void t_PBHGetFInfoSync(uint32_t *args, struct hres *r) { P16(A(0) + 28) = 0; t_PBGetCatInfoSync(args, r); }
static void t_PBMakeFSRefSync(uint32_t *args, struct hres *r)
{
	// FSRefParam: name at 18, volume at 22, parent id at 48, new FSRef * at 60
	g32 pb = A(0);
	char p[PATH_MAX];
	int e = vd_path((int16_t)P16(pb + 22), P32(pb + 48), P32(pb + 18), p);
	if (!e) e = (int16_t)FSPathMakeRef((UInt8 *)p, G2H(P32(pb + 60)), NULL);
	RET(finish(pb, e));
}
extern int w_FSGetCatalogInfo(const FSRef *ref, uint32_t which, void *info, void *outName, void *spec, FSRef *parent);	// legacy.m: converts the record
static void t_PBGetCatalogInfoSync(uint32_t *args, struct hres *r)
{
	// ref 28, which 32, info * 36, spec * 52, parent ref * 56, name * 68
	g32 pb = A(0), o = P32(pb + 36), sp = P32(pb + 52), par = P32(pb + 56), nm = P32(pb + 68);
	int e = w_FSGetCatalogInfo(G2H(P32(pb + 28)), P32(pb + 32), o ? G2H(o) : NULL, nm ? G2H(nm) : NULL, sp ? G2H(sp) : NULL, par ? G2H(par) : NULL);
	RET(finish(pb, e));
}
static void t_PBGetFCBInfoSync(uint32_t *args, struct hres *r)
{
	g32 pb = A(0);
	struct fork *f = fork_of(P16(pb + PB_REF));
	uint8_t s[70];
	int e = f ? mac32_fsspec_make(f->path, s) : -51;
	if (!e) {
		if (P32(pb + PB_NAME)) memcpy(G2H(P32(pb + PB_NAME)), s + 6, s[6] + 1u);
		P16(pb + 36) = 0x100;
		P32(pb + 40) = P32(pb + 44) = (uint32_t)fork_size(f);
		P32(pb + 48) = (uint32_t)f->pos;
		P16(pb + 52) = P16(pb + PB_VREF) = (uint16_t)VOL;
		memcpy(G2H(pb + 58), s + 2, 4);
	}
	RET(finish(pb, e));
}
static void t_FSGetForkCBInfo(uint32_t *args, struct hres *r)
{
	// (refnum, volume, iterator, short *actual, FSForkInfo *, FSRef *, HFSUniStr255 *fork name)
	struct fork *f = fork_of((int)A(0));
	if (!f) { RET(-51); return; }
	if (A(3)) P16(A(3)) = (uint16_t)A(0);
	if (A(4)) memset(G2H(A(4)), 0, 44);
	if (A(6)) P16(A(6)) = 0;
	RET(A(5) ? (int16_t)FSPathMakeRef((UInt8 *)f->path, G2H(A(5)), NULL) : 0);
}
static void t_notsup(uint32_t *args, struct hres *r) { (void)args; RET(-50); }

// ---- aliases: the host makes and reads the records; the guest keeps the bytes ------------------
static g32 alias_to_guest(AliasHandle a)
{
	if (!a) return 0;
	g32 h = tb_handle_from(*(Handle)a, (uint32_t)GetHandleSize((Handle)a));
	DisposeHandle((Handle)a);
	return h;
}
static AliasHandle alias_to_host(g32 h)
{
	uint32_t n = tb_handlesize(h);
	Handle a = n ? NewHandle(n) : NULL;
	if (a) memcpy(*a, G2H(P32(h)), n);
	return (AliasHandle)a;
}
static void t_FSNewAlias(uint32_t *args, struct hres *r)
{
	AliasHandle a = NULL;
	int e = (int16_t)FSNewAlias(A(0) ? G2H(A(0)) : NULL, G2H(A(1)), &a);
	P32(A(2)) = e ? 0 : alias_to_guest(a);
	RET(e);
}
static void t_FSNewAliasMinimal(uint32_t *args, struct hres *r)
{
	AliasHandle a = NULL;
	int e = (int16_t)FSNewAliasMinimal(G2H(A(0)), &a);
	P32(A(1)) = e ? 0 : alias_to_guest(a);
	RET(e);
}
static void t_FSNewAliasUnicode(uint32_t *args, struct hres *r)
{
	// (from, parent, nameLen, name, AliasHandle *, Boolean *isDirectory)
	AliasHandle a = NULL;
	Boolean d = 0;
	int e = (int16_t)FSNewAliasUnicode(A(0) ? G2H(A(0)) : NULL, G2H(A(1)), A(2), G2H(A(3)), &a, &d);
	P32(A(4)) = a ? alias_to_guest(a) : 0;		// a file yet to be made gives fnfErr and an alias
	if (A(5)) P8(A(5)) = d;
	RET(e);
}
static void t_FSNewAliasMinimalUnicode(uint32_t *args, struct hres *r)
{
	uint32_t a[6] = { 0, A(0), A(1), A(2), A(3), A(4) };
	t_FSNewAliasUnicode(a, r);
}
static int resolve(g32 from, g32 alias, g32 out, g32 changed)
{
	AliasHandle a = alias_to_host(alias);
	FSRef ref;
	Boolean c = 0;
	int e = a ? (int16_t)FSResolveAlias(from ? G2H(from) : NULL, a, &ref, &c) : -50;
	if (a) DisposeHandle((Handle)a);
	if (!e) memcpy(G2H(out), &ref, sizeof ref);
	if (changed) P8(changed) = 0;
	return e;
}
static void t_FSResolveAlias(uint32_t *args, struct hres *r) { RET(resolve(A(0), A(1), A(2), A(3))); }
static void t_FSResolveAliasWithMountFlags(uint32_t *args, struct hres *r) { RET(resolve(A(0), A(1), A(2), A(3))); }
static void t_FSMatchAlias(uint32_t *args, struct hres *r)
{
	// (from, rules, alias, short *count, FSRef *list, Boolean *needsUpdate, filter, data)
	int e = resolve(A(0), A(2), A(4), A(5));
	if (A(3)) P16(A(3)) = !e;
	RET(e);
}
static void t_FSCopyAliasInfo(uint32_t *args, struct hres *r)
{
	// (alias, HFSUniStr255 *target, HFSUniStr255 *volume, CFStringRef *path, bitmap *, FSAliasInfo *)
	AliasHandle a = alias_to_host(A(0));
	CFStringRef path = NULL;
	FSAliasInfoBitmap which = 0;
	int e = a ? (int16_t)FSCopyAliasInfo(a, A(1) ? G2H(A(1)) : NULL, A(2) ? G2H(A(2)) : NULL, A(3) ? &path : NULL, &which, NULL) : -50;
	if (a) DisposeHandle((Handle)a);
	if (A(3)) P32(A(3)) = path ? hobj_wrap((void *)path) : 0;
	if (A(4)) P32(A(4)) = 0;		// no FSAliasInfo fields filled
	RET(e);
}

static void t_MatchAlias(uint32_t *args, struct hres *r)
{
	// (from, rules, alias, short *count, FSSpec *list, Boolean *needsUpdate, filter, data)
	FSRef ref;
	char p[PATH_MAX];
	AliasHandle a = alias_to_host(A(2));
	Boolean c;
	int e = a ? (int16_t)FSResolveAlias(NULL, a, &ref, &c) : -50;
	if (e == fnfErr) {			// a file yet to be made: say so, and say where it goes
		CFStringRef to = NULL;
		FSAliasInfoBitmap which = 0;
		if (!FSCopyAliasInfo(a, NULL, NULL, &to, &which, NULL) && to && CFStringGetFileSystemRepresentation(to, p, sizeof p)) mac32_fsspec_make(p, G2H(A(4)));
		if (to) CFRelease(to);
	}
	if (a) DisposeHandle((Handle)a);
	if (!e) e = (int16_t)FSRefMakePath(&ref, (UInt8 *)p, sizeof p);
	if (!e) e = mac32_fsspec_make(p, G2H(A(4)));
	if (A(3)) P16(A(3)) = !e;
	if (A(5)) P8(A(5)) = 0;
	RET(e);
}

static void t_ResolveAliasFile(uint32_t *args, struct hres *r) { if (A(2)) P8(A(2)) = 0; if (A(3)) P8(A(3)) = 0; RET(0); }	// never an alias
static void t_PBGetForkCBInfoSync(uint32_t *args, struct hres *r)
{
	// wanted fork at 18, iterator at 22, actual volume at 24, FSRef * at 26,
	// FSForkInfo * at 30, fork name * at 34. No wanted fork: the next open one.
	g32 pb = A(0);
	int ref = P16(pb + 18);
	if (!ref) {
		int i = P16(pb + 22);			// 1 + the index last given
		while (i < 1024 && !forks[i]) i++;
		if (i == 1024) { RET(finish(pb, -1417)); return; }	// errFSNoMoreItems
		P16(pb + 22) = (uint16_t)(i + 1);
		ref = i + FIRST;
	}
	struct fork *f = fork_of(ref);
	if (!f) { RET(finish(pb, -51)); return; }
	P16(pb + 18) = P16(pb + 18) ? (uint16_t)ref : 0;
	P16(pb + 24) = (uint16_t)VOL;
	if (P32(pb + 26)) FSPathMakeRef((UInt8 *)f->path, G2H(P32(pb + 26)), NULL);
	if (P32(pb + 34)) P16(P32(pb + 34)) = 0;	// the data fork
	if (P32(pb + 30)) {
		g32 o = P32(pb + 30);
		uint64_t size = (uint64_t)fork_size(f), pos = (uint64_t)f->pos;
		memset(G2H(o), 0, 48);
		P8(o) = f->perm != 1;			// open for writing
		P8(o + 1) = (uint8_t)f->perm;
		P16(o + 2) = (uint16_t)VOL;
		memcpy(G2H(o + 16), &pos, 8), memcpy(G2H(o + 24), &size, 8), memcpy(G2H(o + 32), &size, 8);
	}
	RET(finish(pb, 0));
}
static void t_ResolveAlias(uint32_t *args, struct hres *r)
{
	// (from, alias, FSSpec *, Boolean *changed)
	g32 n = gcalloc(1, 2);
	uint32_t a[8] = { A(0), 0, A(1), n, A(2), A(3), 0, 0 };
	t_MatchAlias(a, r);
	gfree(n);
}
// aliases made from an FSSpec or a path; the file itself need not exist yet
static int alias_for(const char *path, AliasHandle *a)
{
	char dir[PATH_MAX];
	strlcpy(dir, path, sizeof dir);
	char *slash = strrchr(dir, '/');
	if (!slash) return -50;
	*slash = 0;
	FSRef parent;
	int e = (int16_t)FSPathMakeRef((UInt8 *)(dir[0] ? dir : "/"), &parent, NULL);
	CFStringRef n = e ? NULL : CFStringCreateWithFileSystemRepresentation(NULL, slash + 1);
	if (!n) return e ? e : -50;
	UniChar u[255];
	CFIndex len = CFStringGetLength(n);
	Boolean d;
	if (len <= 255) CFStringGetCharacters(n, CFRangeMake(0, len), u);
	e = len > 255 ? -37 : (int16_t)FSNewAliasUnicode(NULL, &parent, (UniCharCount)len, u, a, &d);
	CFRelease(n);
	return e;
}
static void alias_give(const char *path, int e, g32 out, struct hres *r)
{
	AliasHandle a = NULL;
	if (!e) e = alias_for(path, &a);
	P32(out) = a ? alias_to_guest(a) : 0;
	RET(a && e == -43 ? 0 : e);
}
static void t_NewAlias(uint32_t *args, struct hres *r)	// (from, FSSpec *, AliasHandle *)
{
	char p[PATH_MAX];
	int e = mac32_fsspec_path(G2H(A(1)), p, sizeof p);
	alias_give(p, e, A(2), r);
}
static void t_NewAliasMinimal(uint32_t *args, struct hres *r)	// (FSSpec *, AliasHandle *)
{
	char p[PATH_MAX];
	int e = mac32_fsspec_path(G2H(A(0)), p, sizeof p);
	alias_give(p, e, A(1), r);
}
static void t_UpdateAlias(uint32_t *args, struct hres *r)	// (from, FSSpec *, alias, Boolean *changed)
{
	char p[PATH_MAX];
	int e = mac32_fsspec_path(G2H(A(1)), p, sizeof p);
	AliasHandle a = NULL;
	if (!e) e = alias_for(p, &a);
	g32 n = a ? alias_to_guest(a) : 0;
	int diff = 0;
	if (n) {
		uint32_t len = (uint32_t)tb_handlesize(n);
		diff = tb_handlesize(A(2)) != len || memcmp(G2H(P32(A(2))), G2H(P32(n)), len);
		if (diff && !tb_sethandlesize(A(2), len)) memcpy(G2H(P32(A(2))), G2H(P32(n)), len);
		tb_disposehandle(n);
	}
	if (A(3)) P8(A(3)) = (uint8_t)diff;
	RET(n ? 0 : e);
}
static struct hfn files[] = {
	R("_NewAlias", t_NewAlias), R("_NewAliasMinimal", t_NewAliasMinimal), R("_UpdateAlias", t_UpdateAlias),
	R("_ResolveAlias", t_ResolveAlias), R("_PBGetForkCBInfoSync", t_PBGetForkCBInfoSync),
	R("_FSOpenFork", t_FSOpenFork), R("_FSCloseFork", t_FSCloseFork), R("_FSReadFork", t_FSReadFork), R("_FSWriteFork", t_FSWriteFork),
	R("_FSGetForkSize", t_FSGetForkSize), R("_FSSetForkSize", t_FSSetForkSize),
	R("_FSGetForkPosition", t_FSGetForkPosition), R("_FSSetForkPosition", t_FSSetForkPosition),
	R("_FSClose", t_FSClose), R("_FSRead", t_FSRead), R("_FSWrite", t_FSWrite), R("_GetEOF", t_GetEOF), R("_SetEOF", t_SetEOF),
	R("_GetFPos", t_GetFPos), R("_SetFPos", t_SetFPos), R("_FSpOpenDF", t_FSpOpenDF), R("_FSpCreate", t_FSpCreate), R("_FSpDelete", t_FSpDelete),
	R("_FSpGetFInfo", t_FSpGetFInfo), R("_FSDeleteObject", t_FSDeleteObject), R("_FSCreateFileUnicode", t_FSCreateFileUnicode),
	R("_FSCreateResourceFile", t_FSCreateResourceFile), R("_FSGetResourceForkName", t_FSGetResourceForkName),
	G("_FSMakeFSRefUnicode", w_FSMakeFSRefUnicode, "i:pupup"),
	R("_PBReadForkSync", t_PBReadForkSync), R("_PBWriteForkSync", t_PBWriteForkSync), R("_PBReadSync", t_PBReadSync), R("_PBWriteSync", t_PBWriteSync),
	R("_PBReadForkAsync", t_PBReadForkAsync), R("_PBWriteForkAsync", t_PBWriteForkAsync), R("_PBReadAsync", t_PBReadAsync), R("_PBWriteAsync", t_PBWriteAsync),
	R("_PBCloseSync", t_PBCloseSync), R("_PBCloseForkSync", t_PBCloseSync), R("_PBOpenForkSync", t_PBOpenForkSync),
	R("_PBGetForkSizeSync", t_PBGetForkSizeSync), R("_PBSetForkSizeSync", t_PBSetForkSizeSync), R("_PBGetForkPositionSync", t_PBGetForkPositionSync),
	R("_PBGetEOFSync", t_PBGetEOFSync), R("_PBSetEOFSync", t_PBSetEOFSync), R("_PBGetFPosSync", t_PBGetFPosSync),
	R("_PBFlushFileSync", t_PBFlush), R("_PBFlushForkSync", t_PBFlush), R("_PBFlushVolSync", t_PBFlush),
	R("_MatchAlias", t_MatchAlias), R("_FSMakeFSSpec", t_FSMakeFSSpec), R("_FindFolder", t_FindFolder), R("_PBGetCatInfoSync", t_PBGetCatInfoSync),
	R("_PBHGetFInfoSync", t_PBHGetFInfoSync), R("_PBMakeFSRefSync", t_PBMakeFSRefSync), R("_PBGetFCBInfoSync", t_PBGetFCBInfoSync),
	R("_PBGetCatalogInfoSync", t_PBGetCatalogInfoSync), R("_FSGetForkCBInfo", t_FSGetForkCBInfo), R("_PBHGetVolParmsSync", t_notsup),
	R("_ResolveAliasFile", t_ResolveAliasFile), R("_FSNewAlias", t_FSNewAlias), R("_FSNewAliasMinimal", t_FSNewAliasMinimal), R("_FSNewAliasUnicode", t_FSNewAliasUnicode),
	R("_FSNewAliasMinimalUnicode", t_FSNewAliasMinimalUnicode),
	R("_FSResolveAlias", t_FSResolveAlias), R("_FSResolveAliasWithMountFlags", t_FSResolveAliasWithMountFlags),
	R("_FSMatchAlias", t_FSMatchAlias), R("_FSCopyAliasInfo", t_FSCopyAliasInfo),
};

void thunks_tbfiles_init(void)
{
	const char *root = macho_quicktime_root();
	if (!root) return;
	OVERRIDE(files);
	// QuickTime looks its own bundles up by identifier; making them once is
	// enough for CoreFoundation to know them
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *lib = [[NSString stringWithUTF8String:root] stringByAppendingPathComponent:@"System/Library"];
	for (NSString *d in @[ @"QuickTime", @"Frameworks", @"PrivateFrameworks", @"Components" ])
		for (NSString *n in [fm contentsOfDirectoryAtPath:[lib stringByAppendingPathComponent:d] error:NULL])
			if ([n hasPrefix:@"QuickTime"] || [n hasPrefix:@"CoreMedia"] || [n hasPrefix:@"Apple"])
				CFBundleCreate(NULL, (CFURLRef)[NSURL fileURLWithPath:[[lib stringByAppendingPathComponent:d] stringByAppendingPathComponent:n]]);
}
