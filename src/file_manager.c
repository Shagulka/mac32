// The File Manager calls that 64-bit Carbon no longer has: FSSpec records,
// the refnum calls (FSRead, FSWrite, SetFPos, GetEOF, FSClose), and the
// FSRef calls whose records hold pointers or differ in size on i386.
//
// i386 FSSpec (70 bytes, 2-byte packing): SInt16 vRefNum, SInt32 parID,
// Str63 name (MacRoman). As in GetProcessInformation (src/legacy.m), vRefNum
// is the host volume refnum and parID the folder's node ID, so a folder is
// found again with FSResolveNodeID. Refnums are host fork refnums, so the
// refnum calls also work on forks the program opens with FSOpenFork; the
// guest keeps them in an SInt16 (FSIORefNum is 16 bits on i386).
#include "thunks.h"
#include <CoreServices/CoreServices.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/stat.h>

#define SPEC_NAME 6

static OSErr errno_err(void)
{
	switch (errno) {
	case ENOENT: return fnfErr;
	case EEXIST: return dupFNErr;
	case EACCES: case EPERM: return permErr;
	case ENOTEMPTY: return fBsyErr;
	case EROFS: return wPrErr;
	case ENOSPC: return dskFulErr;
	default: return ioErr;
	}
}

static OSErr folder_path(int16_t vol, int32_t dir, char *out, size_t cap)
{
	FSRef ref;
	OSErr e = FSResolveNodeID(vol, (UInt32)dir, &ref);
	if (e) return e == fnfErr ? dirNFErr : e;
	return FSRefMakePath(&ref, (UInt8 *)out, (UInt32)cap) ? dirNFErr : noErr;
}

// a Pascal MacRoman name to UTF-8
static int pname_utf8(const uint8_t *p, char *out, size_t cap)
{
	CFStringRef s = CFStringCreateWithPascalString(NULL, p, kCFStringEncodingMacRoman);
	if (!s) return 0;
	Boolean ok = CFStringGetCString(s, out, (CFIndex)cap, kCFStringEncodingUTF8);
	CFRelease(s);
	return ok;
}

// the full path of an FSSpec, whether or not the item exists
static OSErr spec_path(g32 spec, char *out, size_t cap)
{
	const uint8_t *p = G2H(spec);
	int16_t vol;
	int32_t dir;
	memcpy(&vol, p, 2);
	memcpy(&dir, p + 2, 4);
	OSErr e = folder_path(vol, dir, out, cap);
	if (e) return e;
	char name[1024];
	if (!pname_utf8(p + SPEC_NAME, name, sizeof name)) return bdNamErr;
	size_t n = strlen(out);
	if (name[0]) snprintf(out + n, cap - n, "%s%s", n && out[n - 1] == '/' ? "" : "/", name);
	return noErr;
}

// FSSpec for a path: the parent folder's volume and node ID, and the leaf name
static OSErr spec_from_path(const char *path, g32 spec)
{
	char dir[PATH_MAX], leaf[PATH_MAX];
	const char *slash = strrchr(path, '/');
	if (!slash) return bdNamErr;
	snprintf(dir, sizeof dir, "%.*s", (int)(slash == path ? 1 : slash - path), path);
	snprintf(leaf, sizeof leaf, "%s", slash + 1);
	FSRef ref;
	if (FSPathMakeRef((const UInt8 *)dir, &ref, NULL)) return dirNFErr;
	FSCatalogInfo info;
	OSErr e = FSGetCatalogInfo(&ref, kFSCatInfoVolume | kFSCatInfoNodeID, &info, NULL, NULL, NULL);
	if (e) return e;
	uint8_t *p = G2H(spec);
	memset(p, 0, 70);
	memcpy(p, &info.volume, 2);
	memcpy(p + 2, &info.nodeID, 4);
	CFStringRef s = CFStringCreateWithCString(NULL, leaf, kCFStringEncodingUTF8);
	Boolean ok = s && CFStringGetPascalString(s, p + SPEC_NAME, 64, kCFStringEncodingMacRoman);
	if (s) CFRelease(s);
	return ok ? noErr : bdNamErr;
}

// FSMakeFSSpec(vRefNum, dirID, fileName, *spec): the name may be empty (the
// folder itself), a leaf, or a partial path with ':' separators. A spec for an
// item that does not exist yet is made too, with fnfErr.
static void t_FSMakeFSSpec(uint32_t *args, struct hres *r)
{
	char path[PATH_MAX], name[1024];
	OSErr e = folder_path((int16_t)A(0), (int32_t)A(1), path, sizeof path);
	if (e) { RET(e); return; }
	if (A(2) && !pname_utf8(G2H(A(2)), name, sizeof name)) { RET(bdNamErr); return; }
	if (A(2) && name[0]) {
		if (name[0] != ':' && strchr(name, ':')) { RET(paramErr); return; }	// a full HFS path: not supported
		const char *q = name[0] == ':' ? name + 1 : name;
		for (char *c = path + strlen(path); *q; q++) {
			if (c == path || c[-1] != '/') *c++ = '/';
			while (*q && *q != ':') *c++ = *q == '/' ? ':' : *q, q++;	// '/' in an HFS name is ':' in POSIX
			*c = 0;
			if (!*q) break;
		}
	}
	size_t n = strlen(path);
	if (n > 1 && path[n - 1] == '/') path[n - 1] = 0;
	e = spec_from_path(path, A(3));
	if (e) { RET(e); return; }
	struct stat st;
	RET(stat(path, &st) ? fnfErr : noErr);
}

static void t_FSpCreate(uint32_t *args, struct hres *r)
{
	char path[PATH_MAX];
	OSErr e = spec_path(A(0), path, sizeof path);
	if (e) { RET(e); return; }
	int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0644);
	if (fd < 0) { RET(errno_err()); return; }
	close(fd);
	FSRef ref;	// file type and creator, as Finder info
	FSCatalogInfo info = {0};
	if (!FSPathMakeRef((const UInt8 *)path, &ref, NULL)) {
		FileInfo *fi = (FileInfo *)info.finderInfo;
		fi->fileType = A(2);
		fi->fileCreator = A(1);
		FSSetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info);
	}
	RET(noErr);
}

static void t_FSpDelete(uint32_t *args, struct hres *r)
{
	char path[PATH_MAX];
	OSErr e = spec_path(A(0), path, sizeof path);
	if (e) { RET(e); return; }
	struct stat st;
	if (lstat(path, &st)) { RET(fnfErr); return; }
	RET((S_ISDIR(st.st_mode) ? rmdir(path) : unlink(path)) ? errno_err() : noErr);
}

// FInfo (16 bytes): the same record as the first half of the Finder info
static void t_FSpGetFInfo(uint32_t *args, struct hres *r)
{
	char path[PATH_MAX];
	OSErr e = spec_path(A(0), path, sizeof path);
	if (e) { RET(e); return; }
	FSRef ref;
	Boolean dir = false;
	if (FSPathMakeRef((const UInt8 *)path, &ref, &dir)) { RET(fnfErr); return; }
	if (dir) { RET(fnfErr); return; }
	FSCatalogInfo info;
	e = FSGetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info, NULL, NULL, NULL);
	if (!e) memcpy(G2H(A(1)), info.finderInfo, 16);
	RET(e);
}

// FSpOpenDF(spec, permission, *refNum)
static void t_FSpOpenDF(uint32_t *args, struct hres *r)
{
	char path[PATH_MAX];
	OSErr e = spec_path(A(0), path, sizeof path);
	if (e) { RET(e); return; }
	FSRef ref;
	if (FSPathMakeRef((const UInt8 *)path, &ref, NULL)) { RET(fnfErr); return; }
	HFSUniStr255 fork;
	FSGetDataForkName(&fork);
	FSIORefNum n = 0;
	e = FSOpenFork(&ref, fork.length, fork.unicode, (SInt8)A(1), &n);
	if (!e && (n < INT16_MIN || n > INT16_MAX)) { FSCloseFork(n); e = tmfoErr; }
	if (!e) *(int16_t *)G2H(A(2)) = (int16_t)n;
	RET(e);
}

// FSOpenFork(ref, nameLength, name, permissions, *forkRefNum): the i386
// refnum is an SInt16, so the host int is not written straight into it
static void t_FSOpenFork(uint32_t *args, struct hres *r)
{
	FSIORefNum n = 0;
	OSErr e = FSOpenFork(G2H(A(0)), A(1), A(2) ? G2H(A(2)) : NULL, (SInt8)A(3), &n);
	if (!e && (n < INT16_MIN || n > INT16_MAX)) { FSCloseFork(n); e = tmfoErr; }
	if (!e && A(4)) *(int16_t *)G2H(A(4)) = (int16_t)n;
	RET(e);
}

static FSIORefNum refnum(uint32_t a) { return (int16_t)a; }

// FSRead/FSWrite(refNum, *count, buffer): at the mark; count is updated
static void fork_io(uint32_t *args, struct hres *r, int write)
{
	int32_t *count = G2H(A(1));
	ByteCount done = 0;
	OSErr e = write ? FSWriteFork(refnum(A(0)), fsAtMark, 0, (ByteCount)*count, G2H(A(2)), &done)
			: FSReadFork(refnum(A(0)), fsAtMark, 0, (ByteCount)*count, G2H(A(2)), &done);
	*count = (int32_t)done;
	RET(e);
}
static void t_FSRead(uint32_t *args, struct hres *r) { fork_io(args, r, 0); }
static void t_FSWrite(uint32_t *args, struct hres *r) { fork_io(args, r, 1); }
static void t_SetFPos(uint32_t *args, struct hres *r) { RET(FSSetForkPosition(refnum(A(0)), (UInt16)A(1), (int32_t)A(2))); }
static void t_GetEOF(uint32_t *args, struct hres *r)
{
	SInt64 size = 0;
	OSErr e = FSGetForkSize(refnum(A(0)), &size);
	if (!e) *(int32_t *)G2H(A(1)) = size > INT32_MAX ? INT32_MAX : (int32_t)size;
	RET(e);
}
static void t_FSClose(uint32_t *args, struct hres *r) { RET(FSCloseFork(refnum(A(0)))); }

// FSExchangeObjects(a, b): swap the contents of two files. HFS's exchangedata
// is not there on APFS; renamex_np swaps the two names, the same result.
static void t_FSExchangeObjects(uint32_t *args, struct hres *r)
{
	char a[PATH_MAX], b[PATH_MAX];
	if (FSRefMakePath(G2H(A(0)), (UInt8 *)a, sizeof a) || FSRefMakePath(G2H(A(1)), (UInt8 *)b, sizeof b)) {
		RET(fnfErr);
		return;
	}
	RET(renamex_np(a, b, RENAME_SWAP) ? errno_err() : noErr);
}

// i386 GetVolParmsInfoBuffer (2-byte packing): version 0, attrib 2,
// localHand 6, serverAdr 10, volumeGrade 14, foreignPrivID 18,
// extendedAttributes 20, deviceID 24; 28 bytes
static void t_FSGetVolumeParms(uint32_t *args, struct hres *r)
{
	GetVolParmsInfoBuffer h = {0};
	OSStatus e = FSGetVolumeParms((FSVolumeRefNum)(int16_t)A(0), &h, sizeof h);
	if (e) { RET(e); return; }
	uint8_t g[28] = {0};
	memcpy(g, &h.vMVersion, 2);
	memcpy(g + 2, &h.vMAttrib, 4);
	memcpy(g + 10, &h.vMServerAdr, 4);
	memcpy(g + 14, &h.vMVolumeGrade, 4);
	memcpy(g + 18, &h.vMForeignPrivID, 2);
	memcpy(g + 20, &h.vMExtendedAttributes, 4);
	uint32_t n = A(2) < sizeof g ? A(2) : sizeof g;
	memcpy(G2H(A(1)), g, n);
	RET(noErr);
}

// FSSetCatalogInfo(ref, whichInfo, *info): the i386 record has 16 permission
// bytes where the host has 20 (see w_FSGetCatalogInfo in src/legacy.m)
static void t_FSSetCatalogInfo(uint32_t *args, struct hres *r)
{
	FSCatalogInfo info = {0};
	const uint8_t *in = G2H(A(2));
	const size_t permissions = offsetof(FSCatalogInfo, permissions);
	const size_t tail = offsetof(FSCatalogInfo, finderInfo);
	memcpy(&info, in, permissions + 12);
	memcpy((uint8_t *)&info + tail, in + permissions + 16, sizeof info - tail);
	RET(FSSetCatalogInfo(G2H(A(0)), A(1) & ~(uint32_t)kFSCatInfoFSFileSecurityRef, &info));
}

static int w_truncate(const char *p, int64_t n) { return truncate(p, n); }

static struct hfn file_manager[] = {
	R("_FSMakeFSSpec", t_FSMakeFSSpec), R("_FSpCreate", t_FSpCreate), R("_FSpDelete", t_FSpDelete),
	R("_FSpGetFInfo", t_FSpGetFInfo), R("_FSpOpenDF", t_FSpOpenDF), R("_FSOpenFork", t_FSOpenFork),
	R("_FSRead", t_FSRead), R("_FSWrite", t_FSWrite), R("_SetFPos", t_SetFPos), R("_GetEOF", t_GetEOF),
	R("_FSClose", t_FSClose), R("_FSExchangeObjects", t_FSExchangeObjects),
	R("_FSGetVolumeParms", t_FSGetVolumeParms), R("_FSSetCatalogInfo", t_FSSetCatalogInfo),
	G("_truncate", w_truncate, "i:pl"), G("_chown", chown, "i:puu"),
};

void thunks_file_manager_init(void) { REGISTER(file_manager); }
