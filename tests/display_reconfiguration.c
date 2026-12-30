// Display reconfiguration callbacks: registering twice is one registration,
// removal works once, and a null function is refused.
typedef void callback(unsigned display, unsigned flags, void *context);
extern int CGDisplayRegisterReconfigurationCallback(callback *, void *context);
extern int CGDisplayRemoveReconfigurationCallback(callback *, void *context);

static void changed(unsigned display, unsigned flags, void *context) { (void)display, (void)flags, (void)context; }

int main(void)
{
	int context;
	if (CGDisplayRegisterReconfigurationCallback(changed, &context)) return 1;
	if (CGDisplayRegisterReconfigurationCallback(changed, &context)) return 2;
	if (CGDisplayRegisterReconfigurationCallback(0, 0) == 0) return 3;
	if (CGDisplayRemoveReconfigurationCallback(changed, &context)) return 4;
	return CGDisplayRemoveReconfigurationCallback(changed, &context) ? 0 : 5;	// already gone
}
