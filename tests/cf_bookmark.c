// Bookmark files: a program writes a bookmark (an alias file) for a file,
// reads it back and resolves it to the same file.
extern char *getcwd(char *, unsigned long);
extern int open(const char *, int, ...);
extern int close(int);
extern int unlink(const char *);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern const void *CFURLCreateWithFileSystemPath(const void *, const void *path, long style, unsigned char directory);
extern const void *CFURLCreateBookmarkData(const void *, const void *url, unsigned long options,
	const void *keys, const void *relative, const void **error);
extern unsigned char CFURLWriteBookmarkDataToFile(const void *data, const void *file, unsigned long options, const void **error);
extern const void *CFURLCreateBookmarkDataFromFile(const void *, const void *file, const void **error);
extern const void *CFURLCreateByResolvingBookmarkData(const void *, const void *data, unsigned long options,
	const void *relative, const void *keys, unsigned char *stale, const void **error);
extern unsigned char CFURLGetFileSystemRepresentation(const void *url, unsigned char resolve, unsigned char *buffer, long size);
extern unsigned long strlen(const char *);
extern int strcmp(const char *, const char *);
extern char *strcpy(char *, const char *);
extern char *strcat(char *, const char *);

static const void *url_for(const char *path)
{
	return CFURLCreateWithFileSystemPath(0, CFStringCreateWithCString(0, path, 0x08000100), 0, 0);
}

int main(void)
{
	char dir[1024], target[1100], alias[1100];
	if (!getcwd(dir, sizeof dir)) return 1;
	strcat(strcpy(target, dir), "/build/cf_bookmark_target");
	strcat(strcpy(alias, dir), "/build/cf_bookmark_alias");
	int fd = open(target, 0x0201 | 0x0400, 0644);	// O_WRONLY | O_CREAT | O_TRUNC
	if (fd < 0) return 2;
	close(fd);
	unlink(alias);

	const void *error = 0;
	const void *data = CFURLCreateBookmarkData(0, url_for(target), 1 << 10, 0, 0, &error);	// suitable for a bookmark file
	if (!data) return 3;
	if (!CFURLWriteBookmarkDataToFile(data, url_for(alias), 0, &error) || error) return 4;

	const void *read = CFURLCreateBookmarkDataFromFile(0, url_for(alias), &error);
	if (!read) return 5;
	unsigned char stale = 1;
	const void *resolved = CFURLCreateByResolvingBookmarkData(0, read, 0, 0, 0, &stale, &error);
	if (!resolved) return 6;
	unsigned char path[1100];
	if (!CFURLGetFileSystemRepresentation(resolved, 1, path, sizeof path)) return 7;
	unsigned long n = strlen((char *)path), m = strlen(target);	// the resolved path may add /private
	int ok = n >= m && !strcmp((char *)path + n - m, target);
	unlink(alias);
	unlink(target);
	return ok ? 0 : 8;
}
