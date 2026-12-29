// CoreFoundation streams, run loop timers and HTTP messages: the program's
// callbacks run from the run loop with the program's own info pointer.
typedef struct { long version; void *info; void *retain, *release, *description; } ClientContext;
extern const void *kCFRunLoopDefaultMode;
extern const void *kCFHTTPVersion1_1;
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern const void *CFURLCreateFromFileSystemRepresentation(const void *, const unsigned char *, long, unsigned char);
extern const void *CFURLCreateWithString(const void *, const void *, const void *);
extern void CFRelease(const void *);
extern void *CFReadStreamCreateWithFile(const void *, const void *url);
extern unsigned char CFReadStreamSetClient(void *stream, unsigned long events, void *callback, ClientContext *);
extern void CFReadStreamScheduleWithRunLoop(void *stream, void *loop, const void *mode);
extern void CFReadStreamUnscheduleFromRunLoop(void *stream, void *loop, const void *mode);
extern unsigned char CFReadStreamOpen(void *stream);
extern long CFReadStreamRead(void *stream, unsigned char *buffer, long size);
extern void CFReadStreamClose(void *stream);
extern void *CFRunLoopGetCurrent(void);
extern long CFRunLoopRunInMode(const void *mode, double seconds, unsigned char return_after_source);
extern double CFAbsoluteTimeGetCurrent(void);
extern void *CFRunLoopTimerCreate(const void *, double fire, double interval, unsigned long flags, long order,
	void *callback, ClientContext *);
extern void CFRunLoopAddTimer(void *loop, void *timer, const void *mode);
extern void CFRunLoopTimerGetContext(void *timer, ClientContext *);
extern void *CFHTTPMessageCreateRequest(const void *, const void *method, const void *url, const void *version);
extern void CFHTTPMessageSetHeaderFieldValue(void *message, const void *field, const void *value);
extern const void *CFHTTPMessageCopyAllHeaderFields(void *message);
extern long CFDictionaryGetCount(const void *);
extern int mkstemp(char *);
extern long write(int, const void *, unsigned long);
extern int close(int);
extern int unlink(const char *);
extern unsigned long strlen(const char *);
extern int memcmp(const void *, const void *, unsigned long);

enum { kHasBytes = 2, kError = 8, kEnd = 16, kUTF8 = 0x08000100 };

struct seen { void *stream; char data[32]; long size; int ended, failed, ticks; void *timer; };

static void on_stream(void *stream, unsigned long event, void *info)
{
	struct seen *seen = info;
	if (stream != seen->stream) seen->failed = 1;
	if (event == kHasBytes) {
		long n = CFReadStreamRead(stream, (unsigned char *)seen->data + seen->size, sizeof seen->data - seen->size);
		if (n > 0) seen->size += n;
		else if (n == 0) seen->ended = 1;
	}
	else if (event == kEnd) seen->ended = 1;
	else seen->failed = 1;
}

static void on_timer(void *timer, void *info)
{
	struct seen *seen = info;
	if (timer != seen->timer) seen->failed = 1;
	seen->ticks++;
}

#define STR(s) CFStringCreateWithCString(0, s, kUTF8)

int main(void)
{
	char path[] = "/tmp/mac32-stream.XXXXXX";
	int fd = mkstemp(path);
	if (fd < 0 || write(fd, "stream contents", 15) != 15 || close(fd)) return 1;
	const void *url = CFURLCreateFromFileSystemRepresentation(0, (const unsigned char *)path, strlen(path), 0);

	struct seen seen = { 0 };
	ClientContext context = { 0, &seen, 0, 0, 0 };
	void *loop = CFRunLoopGetCurrent();
	seen.stream = CFReadStreamCreateWithFile(0, url);
	if (!seen.stream) return 2;
	if (!CFReadStreamSetClient(seen.stream, kHasBytes | kError | kEnd, on_stream, &context)) return 3;
	CFReadStreamScheduleWithRunLoop(seen.stream, loop, kCFRunLoopDefaultMode);
	if (!CFReadStreamOpen(seen.stream)) return 4;

	seen.timer = CFRunLoopTimerCreate(0, CFAbsoluteTimeGetCurrent() + 0.01, 0.01, 0, 0, on_timer, &context);
	if (!seen.timer) return 5;
	ClientContext back = { 99, 0, 0, 0, 0 };
	CFRunLoopTimerGetContext(seen.timer, &back);
	if (back.version != 0 || back.info != &seen) return 6;
	CFRunLoopAddTimer(loop, seen.timer, kCFRunLoopDefaultMode);

	for (int i = 0; i < 200 && !(seen.ended && seen.ticks >= 2) && !seen.failed; i++)
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, 1);
	unlink(path);
	if (seen.failed) return 7;
	if (!seen.ended || seen.size != 15 || memcmp(seen.data, "stream contents", 15)) return 8;
	if (seen.ticks < 2) return 9;
	CFReadStreamSetClient(seen.stream, 0, 0, 0);
	CFReadStreamUnscheduleFromRunLoop(seen.stream, loop, kCFRunLoopDefaultMode);
	CFReadStreamClose(seen.stream);

	// an HTTP request is built without going on the network
	const void *address = CFURLCreateWithString(0, STR("http://example.invalid/update"), 0);
	void *request = CFHTTPMessageCreateRequest(0, STR("GET"), address, kCFHTTPVersion1_1);
	if (!request) return 10;
	CFHTTPMessageSetHeaderFieldValue(request, STR("User-Agent"), STR("mac32-test"));
	const void *fields = CFHTTPMessageCopyAllHeaderFields(request);
	if (!fields || CFDictionaryGetCount(fields) != 1) return 11;
	CFRelease(fields); CFRelease(request);
	return 0;
}
