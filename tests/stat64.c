// stat64, lstat64, fstat64: the 10.5 names for the calls with 64-bit inode
// numbers. The i386 struct is 108 bytes with st_size at offset 60.
struct timespec32 { long sec, nsec; };
struct stat64 {
	int st_dev;
	unsigned short st_mode, st_nlink;
	unsigned long long st_ino;
	unsigned st_uid, st_gid;
	int st_rdev;
	struct timespec32 st_atimespec, st_mtimespec, st_ctimespec, st_birthtimespec;
	long long st_size, st_blocks;
	int st_blksize;
	unsigned st_flags, st_gen;
	int st_lspare;
	long long st_qspare[2];
};
_Static_assert(sizeof(struct stat64) == 108, "i386 stat64 size");
_Static_assert(__builtin_offsetof(struct stat64, st_size) == 60, "i386 st_size offset");

extern int stat64(const char *, struct stat64 *);
extern int lstat64(const char *, struct stat64 *);
extern int fstat64(int, struct stat64 *);
extern int mkstemp(char *);
extern long write(int, const void *, unsigned long);
extern int close(int);
extern int unlink(const char *);
extern int symlink(const char *, const char *);

enum { S_IFMT = 0170000, S_IFDIR = 0040000, S_IFREG = 0100000, S_IFLNK = 0120000 };

int main(void)
{
	struct stat64 s;
	if (stat64("/", &s) || (s.st_mode & S_IFMT) != S_IFDIR) return 1;
	if (stat64("/no/such/file", &s) != -1) return 2;

	char path[] = "/tmp/mac32-stat64.XXXXXX";
	int fd = mkstemp(path);
	if (fd < 0) return 3;
	if (write(fd, "twelve bytes", 12) != 12) return 4;
	if (fstat64(fd, &s) || s.st_size != 12 || (s.st_mode & S_IFMT) != S_IFREG) return 5;
	unsigned long long ino = s.st_ino;
	if (stat64(path, &s) || s.st_size != 12 || s.st_ino != ino || s.st_mtimespec.sec <= 0) return 6;

	char link[] = "/tmp/mac32-stat64.link.XXXXXX";
	int lfd = mkstemp(link);
	if (lfd < 0) return 7;
	close(lfd); unlink(link);
	if (symlink(path, link)) return 8;
	int bad = lstat64(link, &s) || (s.st_mode & S_IFMT) != S_IFLNK;
	bad |= stat64(link, &s) || (s.st_mode & S_IFMT) != S_IFREG;
	unlink(link); close(fd); unlink(path);
	return bad ? 9 : 0;
}
