// Apple Events: a program installs a handler, sends itself an event with a
// parameter, and reads the reply. Descriptors are 8 bytes (type, handle).
typedef struct { unsigned long type; void *handle; } AEDesc;
_Static_assert(sizeof(AEDesc) == 8, "i386 AEDesc");
extern short AEInstallEventHandler(unsigned long cls, unsigned long id, void *handler, long refcon, unsigned char system);
extern short AERemoveEventHandler(unsigned long cls, unsigned long id, void *handler, unsigned char system);
extern short AECreateDesc(unsigned long type, const void *data, long size, AEDesc *result);
extern short AEDisposeDesc(AEDesc *);
extern short AECreateAppleEvent(unsigned long cls, unsigned long id, const AEDesc *target, short return_id,
	long transaction, AEDesc *result);
extern short AEPutParamPtr(AEDesc *event, unsigned long key, unsigned long type, const void *data, long size);
extern short AEGetParamPtr(const AEDesc *event, unsigned long key, unsigned long desired, unsigned long *actual,
	void *data, long maximum, long *size);
extern short AEGetParamDesc(const AEDesc *event, unsigned long key, unsigned long desired, AEDesc *result);
extern short AESend(const AEDesc *event, AEDesc *reply, long mode, short priority, long timeout, void *idle, void *filter);
extern short AECoerceDesc(const AEDesc *, unsigned long type, AEDesc *result);
extern long AEGetDescDataSize(const AEDesc *);
extern short AEGetDescData(const AEDesc *, void *data, long size);
extern short AECountItems(const AEDesc *, long *count);
extern long InstallStandardEventHandler(void *target);
extern void *GetApplicationEventTarget(void);

enum { kAEWaitReply = 3, kAENormalPriority = 0, kAEDefaultTimeout = -1 };
#define TYPE(a, b, c, d) ((unsigned long)(a) << 24 | (b) << 16 | (c) << 8 | (d))
static int calls;

static short handler(const AEDesc *event, AEDesc *reply, long refcon)
{
	long value = 0, size = 0;
	unsigned long type = 0;
	calls++;
	if (refcon != 77 || !reply) return -1;
	if (AEGetParamPtr(event, TYPE('-','-','-','-'), TYPE('l','o','n','g'), &type, &value, sizeof value, &size)) return -2;
	if (type != TYPE('l','o','n','g') || size != 4) return -3;
	value *= 2;
	return AEPutParamPtr(reply, TYPE('-','-','-','-'), TYPE('l','o','n','g'), &value, sizeof value);
}

int main(void)
{
	if (InstallStandardEventHandler(GetApplicationEventTarget())) return 1;
	const unsigned long cls = TYPE('m','3','2','t'), id = TYPE('t','e','s','t');
	if (AEInstallEventHandler(cls, id, handler, 77, 0)) return 2;

	unsigned long current = 2;	// kCurrentProcess
	long psn[2] = { 0, 2 };
	(void)current;
	AEDesc target = { 0, 0 }, event = { 0, 0 }, reply = { 0, 0 }, result = { 0, 0 }, text = { 0, 0 };
	if (AECreateDesc(TYPE('p','s','n',' '), psn, sizeof psn, &target) || target.type != TYPE('p','s','n',' ')) return 3;
	if (AECreateAppleEvent(cls, id, &target, -1, 0, &event) || !event.handle) return 4;
	long value = 21;
	if (AEPutParamPtr(&event, TYPE('-','-','-','-'), TYPE('l','o','n','g'), &value, sizeof value)) return 5;

	if (AESend(&event, &reply, kAEWaitReply, kAENormalPriority, kAEDefaultTimeout, 0, 0)) return 6;
	if (calls != 1) return 7;
	if (AEGetParamDesc(&reply, TYPE('-','-','-','-'), TYPE('l','o','n','g'), &result)) return 8;
	if (AEGetDescDataSize(&result) != 4) return 9;
	value = 0;
	if (AEGetDescData(&result, &value, sizeof value) || value != 42) return 10;

	// a number as text
	char digits[8] = { 0 };
	if (AECoerceDesc(&result, TYPE('u','t','f','8'), &text) || AEGetDescData(&text, digits, sizeof digits - 1)) return 11;
	if (digits[0] != '4' || digits[1] != '2') return 12;
	long count = -1;
	if (AECountItems(&event, &count) || count != 1) return 13;

	if (AERemoveEventHandler(cls, id, handler, 0)) return 14;
	if (AEDisposeDesc(&event) || event.handle || event.type != TYPE('n','u','l','l')) return 15;	// typeNull
	AEDisposeDesc(&reply); AEDisposeDesc(&result); AEDisposeDesc(&text); AEDisposeDesc(&target);
	return 0;
}
