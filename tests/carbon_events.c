// Carbon events the program makes itself: created with a time (a double by
// value), given parameters, and sent to a target, where the program's
// handler runs with its user data and its status comes back.
typedef struct { unsigned long class, kind; } EventTypeSpec;
extern double GetCurrentEventTime(void);
extern long CreateEvent(void *allocator, unsigned long class, unsigned long kind, double when,
	unsigned long attributes, void **event);
extern void *RetainEvent(void *event);
extern void ReleaseEvent(void *event);
extern unsigned long GetEventClass(void *event);
extern unsigned long GetEventKind(void *event);
extern double GetEventTime(void *event);
extern long SetEventParameter(void *event, unsigned long name, unsigned long type, unsigned long size, const void *data);
extern long GetEventParameter(void *event, unsigned long name, unsigned long type, unsigned long *actual_type,
	unsigned long size, unsigned long *actual_size, void *data);
extern void *GetApplicationEventTarget(void);
extern long InstallEventHandler(void *target, void *handler, unsigned long count, const EventTypeSpec *types,
	void *user_data, void **handler_ref);
extern long AddEventTypesToHandler(void *handler_ref, unsigned long count, const EventTypeSpec *types);
extern long RemoveEventTypesFromHandler(void *handler_ref, unsigned long count, const EventTypeSpec *types);
extern long RemoveEventHandler(void *handler_ref);
extern long SendEventToEventTarget(void *event, void *target);

enum { CLASS = 'm32t', FIRST = 1, SECOND = 2, PARAM = 'valu', typeUInt32 = 'magn', eventNotHandledErr = -9874 };

struct seen { int calls; unsigned long kind, value; };

static long on_event(void *call, void *event, void *user_data)
{
	struct seen *seen = user_data;
	seen->calls++;
	seen->kind = GetEventKind(event);
	if (GetEventParameter(event, PARAM, typeUInt32, 0, sizeof seen->value, 0, &seen->value)) return -1;
	return 1234;
}

int main(void)
{
	double now = GetCurrentEventTime();
	void *event = 0;
	if (CreateEvent(0, CLASS, FIRST, now, 0, &event) || !event) return 1;
	if (GetEventClass(event) != CLASS || GetEventKind(event) != FIRST) return 2;
	if (GetEventTime(event) != now) return 3;
	if (RetainEvent(event) != event) return 4;
	ReleaseEvent(event);

	unsigned long value = 0xfeedf00d, size = 0, type = 0, back = 0;
	if (SetEventParameter(event, PARAM, typeUInt32, sizeof value, &value)) return 5;
	if (GetEventParameter(event, PARAM, typeUInt32, &type, sizeof back, &size, &back)) return 6;
	if (back != value || size != 4 || type != typeUInt32) return 7;

	struct seen seen = { 0 };
	EventTypeSpec first = { CLASS, FIRST }, second = { CLASS, SECOND };
	void *target = GetApplicationEventTarget(), *handler = 0;
	if (!target || InstallEventHandler(target, on_event, 1, &first, &seen, &handler) || !handler) return 8;
	if (SendEventToEventTarget(event, target) != 1234) return 9;
	if (seen.calls != 1 || seen.kind != FIRST || seen.value != value) return 10;

	// a kind the handler was not installed for, until it is added
	void *other = 0;
	if (CreateEvent(0, CLASS, SECOND, now, 0, &other)) return 11;
	SetEventParameter(other, PARAM, typeUInt32, sizeof value, &value);
	if (SendEventToEventTarget(other, target) != eventNotHandledErr || seen.calls != 1) return 12;
	if (AddEventTypesToHandler(handler, 1, &second)) return 13;
	if (SendEventToEventTarget(other, target) != 1234 || seen.calls != 2 || seen.kind != SECOND) return 14;
	if (RemoveEventTypesFromHandler(handler, 1, &second)) return 15;
	if (SendEventToEventTarget(other, target) != eventNotHandledErr) return 16;

	if (RemoveEventHandler(handler)) return 17;
	ReleaseEvent(other);
	ReleaseEvent(event);
	return 0;
}
