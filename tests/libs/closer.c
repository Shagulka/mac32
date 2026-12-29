// for dlclose_atexit.c: leaves code to run at exit
extern int atexit(void (*)(void));
static void (*at_exit)(void);
static void run(void) { at_exit(); }
void arm(void (*fn)(void)) { at_exit = fn; atexit(run); }
