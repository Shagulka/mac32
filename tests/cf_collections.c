// CFDictionary and CFSet contents handed to the program: all keys and values
// at once, and each entry through the program's function.
extern const void *kCFTypeDictionaryKeyCallBacks, *kCFTypeDictionaryValueCallBacks, *kCFTypeSetCallBacks;
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *CFDictionaryCreateMutable(const void *, long, const void *, const void *);
extern void CFDictionarySetValue(void *, const void *, const void *);
extern long CFDictionaryGetCount(const void *);
extern long CFDictionaryGetCountOfKey(const void *, const void *);
extern void CFDictionaryGetKeysAndValues(const void *, const void **keys, const void **values);
extern void CFDictionaryApplyFunction(const void *, void (*)(const void *, const void *, void *), void *);
extern const void *CFDictionaryGetValue(const void *, const void *);
extern void *CFSetCreateMutable(const void *, long, const void *);
extern void CFSetAddValue(void *, const void *);
extern long CFSetGetCount(const void *);
extern void CFSetApplyFunction(const void *, void (*)(const void *, void *), void *);
extern unsigned char CFEqual(const void *, const void *);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

struct seen { const void *dict; int entries, matches; };
static void on_entry(const void *key, const void *value, void *context)
{
	struct seen *seen = context;
	seen->entries++;
	if (CFEqual(CFDictionaryGetValue(seen->dict, key), value)) seen->matches++;
}
static void on_member(const void *value, void *context)
{
	struct seen *seen = context;
	seen->entries++;
	if (CFEqual(value, STR("a")) || CFEqual(value, STR("b"))) seen->matches++;
}

int main(void)
{
	void *dict = CFDictionaryCreateMutable(0, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(dict, STR("one"), STR("1"));
	CFDictionarySetValue(dict, STR("two"), STR("2"));
	CFDictionarySetValue(dict, STR("three"), STR("3"));
	if (CFDictionaryGetCount(dict) != 3 || CFDictionaryGetCountOfKey(dict, STR("two")) != 1) return 1;
	if (CFDictionaryGetCountOfKey(dict, STR("four")) != 0) return 2;

	const void *keys[4] = { 0 }, *values[4] = { 0 };
	CFDictionaryGetKeysAndValues(dict, keys, values);
	if (!keys[2] || keys[3] || values[3]) return 3;
	for (int i = 0; i < 3; i++)
		if (!CFEqual(CFDictionaryGetValue(dict, keys[i]), values[i])) return 4;
	const void *only_keys[3] = { 0 };
	CFDictionaryGetKeysAndValues(dict, only_keys, 0);
	if (!only_keys[2]) return 5;

	struct seen seen = { dict, 0, 0 };
	CFDictionaryApplyFunction(dict, on_entry, &seen);
	if (seen.entries != 3 || seen.matches != 3) return 6;

	void *set = CFSetCreateMutable(0, 0, &kCFTypeSetCallBacks);
	CFSetAddValue(set, STR("a"));
	CFSetAddValue(set, STR("b"));
	CFSetAddValue(set, STR("a"));
	if (CFSetGetCount(set) != 2) return 8;
	struct seen members = { 0, 0, 0 };
	CFSetApplyFunction(set, on_member, &members);
	return members.entries == 2 && members.matches == 2 ? 0 : 7;
}
