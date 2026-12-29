// scandir with alphasort: the names come back in order.
typedef struct { unsigned ino; unsigned short reclen; unsigned char type, namlen; char name[256]; } entry;
int scandir(const char *, entry ***, int (*)(const entry *), int (*)(const void *, const void *));
int alphasort(const void *, const void *);
int strcoll(const char *, const char *);
int printf(const char *, ...);

int main(void)
{
	entry **list;
	int n = scandir("/usr/lib", &list, 0, alphasort), bad = n < 3;
	for (int i = 1; i < n; i++) if (strcoll(list[i - 1]->name, list[i]->name) > 0) bad++;
	printf("%d names, %d out of order\n", n, bad);
	return bad != 0;
}
