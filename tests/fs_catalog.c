// FSGetCatalogInfo: the i386 FSCatalogInfo is 144 bytes; the fields after
// the permissions sit 4 bytes earlier than in the 64-bit record.
#pragma pack(push, 2)
typedef struct { unsigned char hidden[80]; } FSRef;
typedef struct { unsigned short length; unsigned short unicode[255]; } HFSUniStr255;
typedef struct {
	unsigned short nodeFlags;
	short volume;
	unsigned long parentDirID, nodeID;
	unsigned char sharingFlags, userPrivileges, reserved1, reserved2;
	unsigned char dates[40];
	unsigned long userID, groupID;
	unsigned char reserved3, userAccess;
	unsigned short mode;
	void *fileSec;
	unsigned char finderInfo[16], extFinderInfo[16];
	unsigned long long dataLogicalSize, dataPhysicalSize, rsrcLogicalSize, rsrcPhysicalSize;
	unsigned long valence, textEncodingHint;
} FSCatalogInfo;
#pragma pack(pop)
_Static_assert(sizeof(FSCatalogInfo) == 144, "i386 FSCatalogInfo size");
_Static_assert(__builtin_offsetof(FSCatalogInfo, dataLogicalSize) == 104, "i386 dataLogicalSize offset");

extern long FSPathMakeRef(const char *path, FSRef *ref, unsigned char *is_directory);
extern long FSRefMakePath(const FSRef *ref, char *path, unsigned long size);
extern short FSGetCatalogInfo(const FSRef *ref, unsigned long which, FSCatalogInfo *info, HFSUniStr255 *name,
	void *spec, FSRef *parent);
extern int mkstemp(char *);
extern long write(int, const void *, unsigned long);
extern int close(int);
extern int unlink(const char *);
extern char *strrchr(const char *, int);
extern unsigned long strlen(const char *);

enum { kNodeFlags = 0x2, kPermissions = 0x400, kDataSizes = 0x4000, kIsDirectory = 0x10 };

int main(void)
{
	char path[] = "/tmp/mac32-catalog.XXXXXX";
	int fd = mkstemp(path);
	if (fd < 0 || write(fd, "twelve bytes", 12) != 12 || close(fd)) return 1;

	FSRef file, parent;
	if (FSPathMakeRef(path, &file, 0)) return 2;

	struct { FSCatalogInfo info; unsigned long guard; } out = { .guard = 0xa5a5a5a5 };
	HFSUniStr255 name = { 0 };
	short status = FSGetCatalogInfo(&file, kNodeFlags | kPermissions | kDataSizes, &out.info, &name, 0, &parent);
	unlink(path);
	if (status) return 3;
	if (out.guard != 0xa5a5a5a5) return 4;
	if (out.info.nodeFlags & kIsDirectory) return 5;
	if (out.info.dataLogicalSize != 12 || out.info.dataPhysicalSize < 12) return 6;
	if ((out.info.mode & 0170000) != 0100000) return 7;

	const char *leaf = strrchr(path, '/') + 1;
	if (name.length != strlen(leaf)) return 8;
	for (int i = 0; i < name.length; i++) if (name.unicode[i] != (unsigned char)leaf[i]) return 9;

	// the parent is a folder, and nothing but the info can be asked for
	FSCatalogInfo folder;
	if (FSGetCatalogInfo(&parent, kNodeFlags, &folder, 0, 0, 0)) return 10;
	if (!(folder.nodeFlags & kIsDirectory)) return 11;
	char back[1024];
	if (FSRefMakePath(&parent, back, sizeof back) || !strlen(back)) return 12;
	return 0;
}
