// Objective-C messages with structs of fixed-width integers, laid out alike
// on both sides: CMTime (24 bytes) and CMTimeRange (48) as arguments and as
// struct returns, through NSValue's AVFoundation methods.
typedef struct { long long value; int timescale; unsigned flags; long long epoch; } CMTime;
typedef struct { CMTime start, duration; } CMTimeRange;
extern void *dlopen(const char *, int);
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern CMTime msg_time(void *, void *) __asm__("_objc_msgSend_stret");
extern CMTimeRange msg_range(void *, void *) __asm__("_objc_msgSend_stret");
extern void *msg_with_time(void *, void *, CMTime) __asm__("_objc_msgSend");
extern void *msg_with_range(void *, void *, CMTimeRange) __asm__("_objc_msgSend");
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);

#define SEL(s) sel_registerName(s)

int main(void)
{
	if (!dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 1)) return 1;
	void *NSValue = NSClassFromString(CFStringCreateWithCString(0, "NSValue", 0x08000100));
	CMTime t = { 1234567890123ll, 600, 1, 7 };
	void *v = msg_with_time(NSValue, SEL("valueWithCMTime:"), t);
	if (!v) return 2;
	CMTime back = msg_time(v, SEL("CMTimeValue"));
	if (back.value != t.value || back.timescale != 600 || back.flags != 1 || back.epoch != 7) return 3;

	CMTimeRange range = { { 30, 10, 1, 0 }, { 20, 10, 1, 0 } };
	void *rv = msg_with_range(NSValue, SEL("valueWithCMTimeRange:"), range);
	if (!rv) return 4;
	CMTimeRange got = msg_range(rv, SEL("CMTimeRangeValue"));
	if (got.start.value != 30 || got.duration.value != 20 || got.duration.timescale != 10) return 5;
	return 0;
}
