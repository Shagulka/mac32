// Carbon standard alerts (Dialog Manager) shown as Cocoa alerts. 64-bit
// HIToolbox no longer has them. The alert text is also written to stderr.
// MAC32_ALERT_ANSWER=<item> answers every alert with that item (1 OK,
// 2 Cancel, 3 Other) without showing it, for tests and unattended runs.
#import <AppKit/AppKit.h>
#include "thunks.h"

enum { kAlertStopAlert, kAlertNoteAlert, kAlertCautionAlert, kAlertPlainAlert };
enum { kAlertStdAlertOKButton = 1, kAlertStdAlertCancelButton, kAlertStdAlertOtherButton };

// AlertStdCFStringAlertParamRec on i386: mac68k alignment (2 bytes), 28 bytes,
// the button titles at offset 6
#pragma pack(push, 2)
struct alert_params32 {
	uint32_t version;
	uint8_t movable, help_button;
	g32 default_text, cancel_text, other_text;	// CFStringRef, or -1/-2/-3 for the standard titles
	int16_t default_button, cancel_button;
	uint16_t position;
	uint32_t flags;
};
#pragma pack(pop)
_Static_assert(sizeof(struct alert_params32) == 28, "i386 AlertStdCFStringAlertParamRec");
_Static_assert(__builtin_offsetof(struct alert_params32, default_text) == 6, "mac68k alignment");

struct standard_alert {
	uint32_t type;
	NSString *message, *explanation;
	NSString *titles[3];	// by item: OK, Cancel, Other
	int default_item, cancel_item;
	NSAlert *panel;		// made on the main thread, by the first call that needs it
	int order[3], count;	// the items of the panel's buttons, in its order
};

static void t_GetStandardAlertDefaultParams(uint32_t *args, struct hres *r)
{
	struct alert_params32 *params = G2H(A(0));
	if (!params || A(1) != 1) { RET(paramErr); return; }
	*params = (struct alert_params32){
		.version = 1, .default_text = (g32)-1,		// kAlertDefaultOKText
		.default_button = kAlertStdAlertOKButton,
	};
	RET(noErr);
}

static NSString *button_title(g32 text, NSString *standard)
{
	if (!text) return nil;
	if ((int32_t)text < 0 && (int32_t)text >= -3) return standard;
	return [[(NSString *)hobj_unwrap(text) copy] autorelease];
}

static void t_CreateStandardAlert(uint32_t *args, struct hres *r)
{
	// type, error text, explanation, *params, *out dialog
	if (!A(4)) { RET(paramErr); return; }
	const struct alert_params32 *params = A(3) ? G2H(A(3)) : NULL;
	struct standard_alert *alert = calloc(1, sizeof *alert);
	alert->type = A(0);
	alert->message = [(A(1) ? (NSString *)hobj_unwrap(A(1)) : @"") copy];
	alert->explanation = [(A(2) ? (NSString *)hobj_unwrap(A(2)) : @"") copy];
	alert->titles[0] = [(params ? button_title(params->default_text, @"OK") : @"OK") retain];
	alert->titles[1] = [(params ? button_title(params->cancel_text, @"Cancel") : nil) retain];
	alert->titles[2] = [(params ? button_title(params->other_text, @"Don't Save") : nil) retain];
	alert->default_item = params && params->default_button ? params->default_button : kAlertStdAlertOKButton;
	alert->cancel_item = params ? params->cancel_button : 0;
	*(g32 *)G2H(A(4)) = hobj_wrap(alert);
	RET(noErr);
}

// The Cocoa alert for a standard alert. GetDialogWindow can ask for it before
// RunStandardAlert: a program gives the window a group and a level first.
static NSAlert *alert_panel(struct standard_alert *alert)
{
	if (alert->panel) return alert->panel;
	// the default button first: it answers Return
	int n = 0;
	if (alert->default_item >= 1 && alert->default_item <= 3 && alert->titles[alert->default_item - 1])
		alert->order[n++] = alert->default_item;
	for (int item = 1; item <= 3; item++)
		if (alert->titles[item - 1] && item != alert->default_item) alert->order[n++] = item;
	alert->count = n;

	NSAlert *panel = [NSAlert new];
	panel.messageText = alert->message;
	panel.informativeText = alert->explanation;
	panel.alertStyle = alert->type == kAlertStopAlert ? NSAlertStyleCritical :
		alert->type == kAlertCautionAlert ? NSAlertStyleWarning : NSAlertStyleInformational;
	for (int i = 0; i < n; i++) {
		NSButton *button = [panel addButtonWithTitle:alert->titles[alert->order[i] - 1]];
		if (alert->order[i] == alert->cancel_item) button.keyEquivalent = @"\033";
	}
	return alert->panel = panel;
}

static int run_alert(struct standard_alert *alert)
{
	NSAlert *panel = alert_panel(alert);
	if (!alert->count) return kAlertStdAlertOKButton;
	NSModalResponse response = [panel runModal];
	long index = response - NSAlertFirstButtonReturn;
	return index >= 0 && index < alert->count ? alert->order[index] : alert->order[0];
}

static void on_main(void (^block)(void))
{
	if ([NSThread isMainThread]) block();
	else dispatch_sync(dispatch_get_main_queue(), block);
}

static void t_GetDialogWindow(uint32_t *args, struct hres *r)
{
	// the window of a dialog: here only of a standard alert that is not run yet
	struct standard_alert *alert = A(0) ? hobj_unwrap(A(0)) : NULL;
	if (!alert) { RET(0); return; }
	__block NSWindow *window;
	on_main(^{
		NSAlert *panel = alert_panel(alert);
		[panel layout];
		window = panel.window;
	});
	RET(hobj_wrap(window));
}

static void t_RunStandardAlert(uint32_t *args, struct hres *r)
{
	// dialog, filter (not called), *out item hit; the dialog is disposed of
	struct standard_alert *alert = A(0) ? hobj_unwrap(A(0)) : NULL;
	if (!alert) { RET(paramErr); return; }
	fprintf(stderr, "[mac32] alert: %s: %s\n", alert->message.UTF8String, alert->explanation.UTF8String);
	__block int item;
	const char *answer = getenv("MAC32_ALERT_ANSWER");
	if (answer && *answer) item = atoi(answer);
	else on_main(^{ item = run_alert(alert); });
	fprintf(stderr, "[mac32] alert: answered with item %d\n", item);
	if (A(2)) *(int16_t *)G2H(A(2)) = (int16_t)item;
	if (alert->panel) {
		NSAlert *panel = alert->panel;
		on_main(^{ [panel.window orderOut:nil]; [panel release]; });
	}
	[alert->message release];
	[alert->explanation release];
	for (int i = 0; i < 3; i++) [alert->titles[i] release];
	free(alert);
	RET(noErr);
}

static struct hfn carbon_alert_entries[] = {
	R("_GetStandardAlertDefaultParams", t_GetStandardAlertDefaultParams),
	R("_CreateStandardAlert", t_CreateStandardAlert),
	R("_RunStandardAlert", t_RunStandardAlert),
	R("_GetDialogWindow", t_GetDialogWindow),
};

void thunks_carbon_alerts_init(void) { REGISTER(carbon_alert_entries); }
