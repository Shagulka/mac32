// A program's own object whose description itself prints %@ with snprintf, as
// deep as it likes; and a %p wider than any buffer the printf code keeps.
typedef __builtin_va_list va_list;
extern int snprintf(char *, unsigned long, const char *, ...);
extern int strcmp(const char *, const char *);
extern unsigned long strlen(const char *);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);

__attribute__((objc_root_class)) @interface NSObject { id isa; }
+ (id)alloc;
- (id)init;
@end

@interface Nested : NSObject { @public Nested *inner; int depth; }
- (id)description;
@end
@implementation Nested
- (id)description
{
	char b[256];
	if (inner) snprintf(b, sizeof b, "%d(%@)", depth, inner);
	else snprintf(b, sizeof b, "%d", depth);
	return (id)CFStringCreateWithCString(0, b, 0x08000100);
}
@end

int main(void)
{
	Nested *all = 0;
	for (int i = 0; i < 4; i++) {
		Nested *n = [[Nested alloc] init];
		if (!n) return 1;
		n->inner = all;
		n->depth = i;
		all = n;
	}
	char b[2048];
	for (int i = 0; i < 200; i++) {
		snprintf(b, sizeof b, "%@ %@", all, all);
		if (strcmp(b, "3(2(1(0))) 3(2(1(0)))")) return 2;
	}
	if (snprintf(b, sizeof b, "%1500p", (void *)0x1234) != 1500 || strlen(b) != 1500) return 3;
	return strcmp(b + 1494, "0x1234") ? 4 : 0;
}
