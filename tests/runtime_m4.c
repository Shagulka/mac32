// Runtime calls Deus Ex: Human Revolution makes in play: the guest stack of
// a thread, Delay, TSM documents, mouse tracking, a CFNotificationCenter
// observer with the program's callback, CFPropertyListCreateWithData.
typedef const void *CFTypeRef;
typedef struct { short v, h; } Point;

extern void *pthread_self(void);
extern void *pthread_get_stackaddr_np(void *);
extern unsigned long pthread_get_stacksize_np(void *);
extern int pthread_create(void **, const void *, void *(*)(void *), void *);
extern int pthread_join(void *, void **);
extern void Delay(unsigned long, unsigned long *);
extern unsigned long TickCount(void);
extern int NewTSMDocument(short, const unsigned *, void **, long);
extern int DeleteTSMDocument(void *);
extern int TrackMouseLocationWithOptions(void *, unsigned, double, Point *, unsigned *, unsigned short *);
extern CFTypeRef CFNotificationCenterGetLocalCenter(void);
extern void CFNotificationCenterAddObserver(CFTypeRef, const void *, void *, CFTypeRef, const void *, long);
extern void CFNotificationCenterPostNotification(CFTypeRef, CFTypeRef, const void *, CFTypeRef, unsigned char);
extern CFTypeRef CFStringCreateWithCString(CFTypeRef, const char *, unsigned);
extern CFTypeRef CFDataCreate(CFTypeRef, const unsigned char *, long);
extern CFTypeRef CFPropertyListCreateWithData(CFTypeRef, CFTypeRef, unsigned long, long *, CFTypeRef *);
extern CFTypeRef CFDictionaryGetValue(CFTypeRef, const void *);
extern unsigned char CFEqual(CFTypeRef, CFTypeRef);
extern unsigned long strlen(const char *);

static int stack_ok(void)
{
	char here;
	char *top = pthread_get_stackaddr_np(pthread_self());
	unsigned long size = pthread_get_stacksize_np(pthread_self());
	return size >= 65536 && &here < top && &here > top - size;
}
static void *thread_fn(void *arg) { (void)arg; return (void *)(long)stack_ok(); }

static int seen;
static CFTypeRef want_name;
static void on_note(CFTypeRef center, void *observer, CFTypeRef name, const void *object, CFTypeRef info)
{
	(void)object; (void)info;
	if (center && observer == &seen && CFEqual(name, want_name)) seen++;
}

static const char plist[] = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
	"<plist version=\"1.0\"><dict><key>Level</key><string>Detroit</string></dict></plist>\n";

int main(void)
{
	if (!stack_ok()) return 1;
	void *t, *rv = 0;
	if (pthread_create(&t, 0, thread_fn, 0) || pthread_join(t, &rv) || !rv) return 2;

	unsigned long start = TickCount(), end = 0;
	Delay(6, &end);
	if (end < start + 5) return 3;

	void *doc = 0;
	if (NewTSMDocument(0, 0, &doc, 0) || !doc || DeleteTSMDocument(doc)) return 4;
	Point p;
	unsigned mods = 0xffffffff;
	unsigned short res = 0;
	if (TrackMouseLocationWithOptions(0, 0, 0.0, &p, &mods, &res) || (res != 2 && res != 5) || mods == 0xffffffff) return 5;

	CFTypeRef center = CFNotificationCenterGetLocalCenter();
	want_name = CFStringCreateWithCString(0, "M4TestNote", 0x08000100);
	CFNotificationCenterAddObserver(center, &seen, on_note, want_name, 0, 4);
	CFNotificationCenterPostNotification(center, want_name, 0, 0, 1);
	if (seen != 1) return 6;

	long format = 0;
	CFTypeRef error = (CFTypeRef)1;
	CFTypeRef data = CFDataCreate(0, (const unsigned char *)plist, (long)strlen(plist));
	CFTypeRef d = CFPropertyListCreateWithData(0, data, 0, &format, &error);
	if (!d || format != 100 /* XML */ || error) return 7;
	CFTypeRef v = CFDictionaryGetValue(d, CFStringCreateWithCString(0, "Level", 0x08000100));
	if (!v || !CFEqual(v, CFStringCreateWithCString(0, "Detroit", 0x08000100))) return 8;
	return 0;
}
