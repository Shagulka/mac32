// Carbon standard alerts: default parameters with the i386 layout (mac68k
// alignment, as the Carbon headers declare it), then an alert made and run. MAC32_ALERT_ANSWER answers it without showing it.
#pragma pack(push, 2)
typedef struct {
	unsigned long version;
	unsigned char movable, help_button;
	const void *default_text, *cancel_text, *other_text;
	short default_button, cancel_button;
	unsigned short position;
	unsigned long flags;
} AlertStdCFStringAlertParamRec;
#pragma pack(pop)
_Static_assert(sizeof(AlertStdCFStringAlertParamRec) == 28, "i386 layout");
extern long GetStandardAlertDefaultParams(AlertStdCFStringAlertParamRec *, unsigned long version);
extern long CreateStandardAlert(short type, const void *error, const void *explanation,
	const AlertStdCFStringAlertParamRec *, void **dialog);
extern long RunStandardAlert(void *dialog, void *filter, short *item);
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern int setenv(const char *, const char *, int);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

int main(void)
{
	AlertStdCFStringAlertParamRec params;
	for (unsigned i = 0; i < sizeof params; i++) ((unsigned char *)&params)[i] = 0xee;
	if (GetStandardAlertDefaultParams(&params, 1)) return 1;
	if (params.version != 1 || params.movable || params.help_button) return 2;
	if (params.default_text != (const void *)-1 || params.cancel_text || params.other_text) return 3;
	if (params.default_button != 1 || params.cancel_button || params.position || params.flags) return 4;

	params.cancel_text = (const void *)-2;			// kAlertDefaultCancelText
	params.other_text = STR("Quit");
	params.cancel_button = 2;
	void *dialog = 0;
	if (CreateStandardAlert(2, STR("Test alert"), STR("From tests/standard_alert.c"), &params, &dialog) || !dialog) return 5;
	setenv("MAC32_ALERT_ANSWER", "3", 1);
	short item = 0;
	if (RunStandardAlert(dialog, 0, &item) || item != 3) return 6;

	if (CreateStandardAlert(1, STR("Second alert"), 0, 0, &dialog) || !dialog) return 7;	// no params: OK only
	setenv("MAC32_ALERT_ANSWER", "1", 1);
	if (RunStandardAlert(dialog, 0, &item) || item != 1) return 8;
	return 0;
}
