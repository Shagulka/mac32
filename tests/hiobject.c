// HIObject subclasses: the program's handler builds each instance. It is
// called with the class's construct data first, then with the instance
// pointer it stored in the construct event (a 4-byte pointer parameter).
typedef struct { unsigned long class, kind; } EventTypeSpec;
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern void CFRelease(const void *);
extern long HIObjectRegisterSubclass(const void *class_id, const void *base_id, unsigned long options,
	void *handler, unsigned long count, const EventTypeSpec *types, void *construct_data, void **class_ref);
extern long HIObjectCreate(const void *class_id, void *init_event, void **object);
extern const void *HIObjectCopyClassID(void *object);
extern long CFStringCompare(const void *, const void *, unsigned long);
extern long SetEventParameter(void *event, unsigned long name, unsigned long type, unsigned long size, const void *data);
extern long GetEventParameter(void *event, unsigned long name, unsigned long type, unsigned long *actual_type,
	unsigned long size, unsigned long *actual_size, void *data);
extern unsigned long GetEventKind(void *event);
extern long CallNextEventHandler(void *call, void *event);
extern void *malloc(unsigned long);
extern void free(void *);

enum { kEventClassHIObject = 'hiob', kConstruct = 1, kInitialize = 2, kDestruct = 3,
       kInstance = 'hioi', typeVoidPtr = 'void', typeHIObjectRef = 'hiob',
       kCFStringEncodingUTF8 = 0x08000100 };

struct instance { int magic; void *self; };
static int class_data = 4321;
static int constructed, initialized, destructed, wrong;

static long on_object_event(void *call, void *event, void *data)
{
	switch (GetEventKind(event)) {
	case kConstruct: {
		if (data != &class_data) wrong++;
		struct instance *instance = malloc(sizeof *instance);
		instance->magic = 0x1234abcd;
		// the same parameter carries the object being built in (a handle this
		// program can hold) and the instance data out
		if (GetEventParameter(event, kInstance, typeHIObjectRef, 0, sizeof instance->self, 0, &instance->self) ||
		    !instance->self) wrong++;
		if (SetEventParameter(event, kInstance, typeVoidPtr, sizeof instance, &instance)) wrong++;
		constructed++;
		return 0;
	}
	case kInitialize: {
		long status = CallNextEventHandler(call, event);
		if (status) return status;
		if (((struct instance *)data)->magic != 0x1234abcd) wrong++;
		initialized++;
		return 0;
	}
	case kDestruct:
		if (((struct instance *)data)->magic != 0x1234abcd) wrong++;
		free(data);
		destructed++;
		return 0;
	}
	return -9874;	// eventNotHandledErr
}

int main(void)
{
	const void *id = CFStringCreateWithCString(0, "org.mac32.test.object", kCFStringEncodingUTF8);
	static const EventTypeSpec types[] = {
		{ kEventClassHIObject, kConstruct }, { kEventClassHIObject, kInitialize }, { kEventClassHIObject, kDestruct },
	};
	void *class_ref = 0;
	if (HIObjectRegisterSubclass(id, 0, 0, on_object_event, 3, types, &class_data, &class_ref) || !class_ref) return 1;

	void *object = 0;
	if (HIObjectCreate(id, 0, &object) || !object) return 2;
	if (constructed != 1 || initialized != 1 || destructed || wrong) return 3;

	const void *copy = HIObjectCopyClassID(object);
	if (!copy || CFStringCompare(copy, id, 0)) return 4;
	CFRelease(copy);

	CFRelease(object);
	if (destructed != 1 || wrong) return 5;

	// a class nobody registered
	const void *unknown = CFStringCreateWithCString(0, "org.mac32.test.unknown", kCFStringEncodingUTF8);
	void *none = 0;
	if (!HIObjectCreate(unknown, 0, &none) || none) return 6;
	return 0;
}
