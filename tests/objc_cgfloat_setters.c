// What a property's setter takes: a CGFloat is a float in 32-bit code, a time or
// a number is a double. The SDK declares most setters only as properties.
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *objc_msgSend(void *, void *, ...);
extern void set_f(void *, void *, float) __asm__("_objc_msgSend");
extern void set_d(void *, void *, double) __asm__("_objc_msgSend");
extern void *rgb(void *, void *, float, float, float) __asm__("_objc_msgSend");
extern double get(void *, void *) __asm__("_objc_msgSend_fpret");
#define S(s) sel_registerName(s)
static void *make(const char *name)
{
	return objc_msgSend(objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, name, 0x600)), S("alloc")), S("init"));
}

int main(void)
{
	objc_msgSend(NSClassFromString(CFStringCreateWithCString(0, "NSApplication", 0x600)), S("sharedApplication"));
	void *stepper = make("NSStepper"), *animation = make("NSAnimation"), *request = make("NSMutableURLRequest");
	void *path = make("NSBezierPath");
	if (!stepper || !animation || !request || !path) return 1;
	set_d(stepper, S("setMaxValue:"), 1000);
	set_d(stepper, S("setIncrement:"), 2.5);
	if (get(stepper, S("increment")) != 2.5) return 2;
	set_d(animation, S("setDuration:"), 0.75);
	if (get(animation, S("duration")) != 0.75) return 3;
	set_d(request, S("setTimeoutInterval:"), 12.5);
	if (get(request, S("timeoutInterval")) != 12.5) return 4;
	set_f(path, S("setLineWidth:"), 3.5f);
	if (get(path, S("lineWidth")) != 3.5) return 5;
	void *color = rgb(NSClassFromString(CFStringCreateWithCString(0, "CIColor", 0x600)), S("colorWithRed:green:blue:"), 0.25f, 0.5f, 0.75f);
	if (!color) return 6;
	if (get(color, S("red")) != 0.25 || get(color, S("green")) != 0.5 || get(color, S("blue")) != 0.75) return 7;
	return 0;
}
