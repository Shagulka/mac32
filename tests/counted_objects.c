// Collections from counted lists of guest objects: arrayWithObjects:count:
// and dictionaryWithObjects:forKeys:count: take const id * input arrays.
extern void *NSClassFromString(const void *), *sel_registerName(const char *);
extern void *objc_msgSend(void *, void *, ...);
extern unsigned long objc_msgSend_count(void *, void *) __asm__("_objc_msgSend");
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern unsigned char CFEqual(const void *, const void *);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)
#define SEL(s) sel_registerName(s)

int main(void)
{
	const void *objects[3] = { STR("tracks"), STR("duration"), STR("playable") };
	void *array = objc_msgSend(NSClassFromString(STR("NSArray")), SEL("arrayWithObjects:count:"), objects, 3u);
	if (!array || objc_msgSend_count(array, SEL("count")) != 3) return 1;
	if (!CFEqual(objc_msgSend(array, SEL("objectAtIndex:"), 2u), objects[2])) return 2;

	const void *keys[2] = { STR("a"), STR("b") };
	void *dict = objc_msgSend(NSClassFromString(STR("NSDictionary")), SEL("dictionaryWithObjects:forKeys:count:"), objects, keys, 2u);
	if (!dict || objc_msgSend_count(dict, SEL("count")) != 2) return 3;
	if (!CFEqual(objc_msgSend(dict, SEL("objectForKey:"), keys[1]), objects[1])) return 4;

	void *mutable = objc_msgSend(objc_msgSend(NSClassFromString(STR("NSMutableArray")), SEL("alloc")), SEL("initWithObjects:count:"), objects, 2u);
	if (!mutable || objc_msgSend_count(mutable, SEL("count")) != 2) return 5;
	return 0;
}
