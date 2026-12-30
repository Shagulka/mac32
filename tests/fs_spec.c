// File Manager calls that only 32-bit Carbon has: FSMakeFSSpec, FSpCreate,
// FSpOpenDF, the refnum calls (FSWrite, SetFPos, FSRead, GetEOF, FSClose),
// FSpGetFInfo and FSpDelete; FSOpenFork into an SInt16 refnum;
// FSExchangeObjects; truncate.
#pragma pack(push, 2)
struct FSSpec { short vRefNum; long parID; unsigned char name[64]; };
#pragma pack(pop)
_Static_assert(sizeof(struct FSSpec) == 70, "i386 FSSpec size");
struct FSRef { unsigned char hidden[80]; };
struct FInfo { unsigned type, creator; unsigned short flags; short v, h; short fldr; };
struct HFSUniStr255 { unsigned short length, unicode[255]; };

extern int mkdir(const char *, unsigned short), getpid(void);
extern int open(const char *, int, ...), close(int), unlink(const char *), rmdir(const char *);
extern long write(int, const void *, unsigned long), read(int, void *, unsigned long);
extern int truncate(const char *, long long);
extern int FSPathMakeRef(const char *, struct FSRef *, unsigned char *);
extern int FSGetCatalogInfo(const struct FSRef *, unsigned, void *, void *, void *, void *);
extern short FSMakeFSSpec(short, long, const unsigned char *, struct FSSpec *);
extern short FSpCreate(const struct FSSpec *, unsigned, unsigned, short);
extern short FSpOpenDF(const struct FSSpec *, signed char, short *);
extern short FSpGetFInfo(const struct FSSpec *, struct FInfo *);
extern short FSpDelete(const struct FSSpec *);
extern short FSWrite(short, long *, const void *), FSRead(short, long *, void *);
extern short SetFPos(short, short, long), GetEOF(short, long *), FSClose(short);
extern short FSOpenFork(const struct FSRef *, unsigned long, const unsigned short *, signed char, short *);
extern short FSGetDataForkName(struct HFSUniStr255 *);
extern short FSExchangeObjects(const struct FSRef *, const struct FSRef *);
extern int snprintf(char *, unsigned long, const char *, ...);

static int put(const char *path, const char *s, int n)
{
	int fd = open(path, 0x0601, 0644);	// O_WRONLY | O_CREAT | O_TRUNC
	if (fd < 0 || write(fd, s, n) != n) return 0;
	return !close(fd);
}
static char first(const char *path)
{
	char c = 0;
	int fd = open(path, 0);
	read(fd, &c, 1);
	close(fd);
	return c;
}

int main(void)
{
	char dir[64], a[96], b[96];
	snprintf(dir, sizeof dir, "/tmp/mac32-fsspec-%d", getpid());
	if (mkdir(dir, 0700)) return 1;
	struct FSRef ref;
	unsigned char info[160];
	if (FSPathMakeRef(dir, &ref, 0) || FSGetCatalogInfo(&ref, 0x4 | 0x10, info, 0, 0, 0)) return 2;
	short vol = *(short *)(info + 2);
	long node = *(long *)(info + 8);

	struct FSSpec spec;
	if (FSMakeFSSpec(vol, node, (const unsigned char *)"\x08save.dat", &spec) != -43) return 3;	// fnfErr
	if (spec.vRefNum != vol || spec.parID != node || spec.name[0] != 8) return 4;
	if (FSpCreate(&spec, 'DXHR', 'SAVE', 0) || FSpCreate(&spec, 'DXHR', 'SAVE', 0) != -48) return 5;	// dupFNErr
	if (FSMakeFSSpec(vol, node, (const unsigned char *)"\x09:save.dat", &spec)) return 6;

	short rn;
	long n = 10;
	if (FSpOpenDF(&spec, 3, &rn) || FSWrite(rn, &n, "0123456789") || n != 10) return 7;
	char buf[4];
	n = 4;
	if (SetFPos(rn, 1, 2) || FSRead(rn, &n, buf) || n != 4 || buf[0] != '2' || buf[3] != '5') return 8;
	long eof;
	if (GetEOF(rn, &eof) || eof != 10 || FSClose(rn)) return 9;
	struct FInfo fi;
	if (FSpGetFInfo(&spec, &fi) || fi.type != 'SAVE' || fi.creator != 'DXHR') return 10;

	snprintf(a, sizeof a, "%s/save.dat", dir);
	struct { short ref, guard; } r16 = { 0, 0x5555 };
	struct HFSUniStr255 fork;
	struct FSRef fa, fb;
	if (FSPathMakeRef(a, &fa, 0) || FSGetDataForkName(&fork)) return 11;
	if (FSOpenFork(&fa, fork.length, fork.unicode, 1, &r16.ref) || r16.guard != 0x5555 || FSClose(r16.ref)) return 12;

	snprintf(b, sizeof b, "%s/other.dat", dir);
	if (!put(b, "X", 1) || FSPathMakeRef(b, &fb, 0) || FSExchangeObjects(&fa, &fb)) return 13;
	if (first(a) != 'X' || first(b) != '0') return 14;
	if (truncate(b, 3)) return 15;
	if (FSpOpenDF(&spec, 1, &rn) || GetEOF(rn, &eof) || eof != 1 || FSClose(rn)) return 16;	// save.dat is now "X"

	if (FSpDelete(&spec) || FSpDelete(&spec) != -43) return 17;
	unlink(b);
	return rmdir(dir) ? 18 : 0;
}
