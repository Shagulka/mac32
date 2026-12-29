// CFXML trees: a node's info is a struct of object references the program
// reads directly (12 bytes for an element on i386), and tree children are
// visited through the program's callback.
typedef struct { const void *attributes, *attributeOrder; unsigned char isEmpty, pad[3]; } CFXMLElementInfo;
_Static_assert(sizeof(CFXMLElementInfo) == 12, "i386 CFXMLElementInfo size");
extern const void *CFDataCreate(const void *, const unsigned char *, long);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void *CFXMLTreeCreateFromData(const void *, const void *data, const void *url, unsigned long options, long version);
extern void *CFXMLTreeGetNode(void *tree);
extern long CFXMLNodeGetTypeCode(void *node);
extern const void *CFXMLNodeGetString(void *node);
extern const void *CFXMLNodeGetInfoPtr(void *node);
extern void *CFXMLNodeCreate(const void *, long type, const void *string, const void *info, long version);
extern long CFTreeGetChildCount(void *tree);
extern void *CFTreeGetChildAtIndex(void *tree, long index);
extern void CFTreeApplyFunctionToChildren(void *tree, void (*function)(const void *child, void *context), void *context);
extern long CFDictionaryGetCount(const void *);
extern const void *CFDictionaryGetValue(const void *, const void *);
extern long CFArrayGetCount(const void *);
extern long CFStringCompare(const void *, const void *, unsigned long);
extern unsigned long strlen(const char *);

enum { kElement = 2 };
#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

struct visit { int elements, empty; void *last; };
static void on_child(const void *child, void *context)
{
	struct visit *visit = context;
	void *node = CFXMLTreeGetNode((void *)child);
	if (CFXMLNodeGetTypeCode(node) != kElement) return;
	visit->elements++;
	if (((const CFXMLElementInfo *)CFXMLNodeGetInfoPtr(node))->isEmpty) visit->empty++;
	visit->last = node;
}

int main(void)
{
	static const char text[] = "<root kind=\"test\" size=\"2\"><first/><second>text</second></root>";
	const void *data = CFDataCreate(0, (const unsigned char *)text, strlen(text));
	void *document = CFXMLTreeCreateFromData(0, data, 0, 0, 1);
	if (!document || CFTreeGetChildCount(document) != 1) return 1;

	void *root_tree = CFTreeGetChildAtIndex(document, 0), *root = CFXMLTreeGetNode(root_tree);
	if (CFXMLNodeGetTypeCode(root) != kElement || CFStringCompare(CFXMLNodeGetString(root), STR("root"), 0)) return 2;
	const CFXMLElementInfo *info = CFXMLNodeGetInfoPtr(root);
	if (!info || info->isEmpty) return 3;
	if (!info->attributes || CFDictionaryGetCount(info->attributes) != 2) return 4;
	if (!info->attributeOrder || CFArrayGetCount(info->attributeOrder) != 2) return 5;
	const void *kind = CFDictionaryGetValue(info->attributes, STR("kind"));
	if (!kind || CFStringCompare(kind, STR("test"), 0)) return 6;
	if (CFXMLNodeGetInfoPtr(root) != info) return 7;		// the same copy each time

	struct visit visit = { 0 };
	CFTreeApplyFunctionToChildren(root_tree, on_child, &visit);
	if (visit.elements != 2 || visit.empty != 1) return 8;
	if (CFStringCompare(CFXMLNodeGetString(visit.last), STR("second"), 0)) return 9;

	// a node the program builds from its own info struct
	CFXMLElementInfo mine = { info->attributes, info->attributeOrder, 1, { 0 } };
	void *made = CFXMLNodeCreate(0, kElement, STR("made"), &mine, 1);
	if (!made) return 10;
	const CFXMLElementInfo *back = CFXMLNodeGetInfoPtr(made);
	if (!back || !back->isEmpty || CFDictionaryGetCount(back->attributes) != 2) return 11;
	return 0;
}
