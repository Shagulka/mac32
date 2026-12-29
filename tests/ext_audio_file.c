// AudioFileOpenWithCallbacks reads a WAV file from memory through the
// program's callbacks; ExtAudioFile wraps it, converts to float, and reads.
typedef struct { double rate; unsigned format, flags, bytes_per_packet, frames_per_packet, bytes_per_frame, channels, bits, reserved; } ASBD;
_Static_assert(sizeof(ASBD) == 40, "ASBD size");
struct ABL { unsigned count; struct { unsigned channels, bytes; void *data; } b[1]; };

extern int AudioFileOpenWithCallbacks(void *, void *, void *, void *, void *, unsigned, void **);
extern int AudioFileClose(void *);
extern int ExtAudioFileWrapAudioFileID(void *, unsigned char, void **);
extern int ExtAudioFileGetProperty(void *, unsigned, unsigned *, void *);
extern int ExtAudioFileSetProperty(void *, unsigned, unsigned, const void *);
extern int ExtAudioFileRead(void *, unsigned *, struct ABL *);
extern int ExtAudioFileDispose(void *);

enum { FRAMES = 100 };
static unsigned char wav[44 + FRAMES * 2];
static int reads;

static void le(unsigned char *p, unsigned v, int n) { for (int i = 0; i < n; i++) p[i] = (unsigned char)(v >> (8 * i)); }
static void make_wav(void)
{
	unsigned char *p = wav;
	__builtin_memcpy(p, "RIFF", 4); le(p + 4, sizeof wav - 8, 4); __builtin_memcpy(p + 8, "WAVEfmt ", 8);
	le(p + 16, 16, 4); le(p + 20, 1, 2); le(p + 22, 1, 2); le(p + 24, 8000, 4); le(p + 28, 16000, 4);
	le(p + 32, 2, 2); le(p + 34, 16, 2); __builtin_memcpy(p + 36, "data", 4); le(p + 40, FRAMES * 2, 4);
	for (int i = 0; i < FRAMES; i++) le(p + 44 + 2 * i, (unsigned)(i * 256), 2);
}
static int read_cb(void *user, long long pos, unsigned n, void *buf, unsigned *got)
{
	if (user != wav) return -1;
	reads++;
	if (pos >= (long long)sizeof wav) { *got = 0; return 0; }
	if (pos + n > sizeof wav) n = (unsigned)(sizeof wav - pos);
	__builtin_memcpy(buf, wav + pos, n);
	*got = n;
	return 0;
}
static long long size_cb(void *user) { return user == wav ? (long long)sizeof wav : 0; }

int main(void)
{
	make_wav();
	void *af = 0, *x = 0, *inner = 0;
	if (AudioFileOpenWithCallbacks(wav, read_cb, 0, size_cb, 0, 'WAVE', &af) || !af || !reads) return 1;
	if (ExtAudioFileWrapAudioFileID(af, 0, &x) || !x) return 2;
	ASBD f;
	unsigned n = sizeof f;
	if (ExtAudioFileGetProperty(x, 'ffmt', &n, &f) || n != 40 || f.rate != 8000 || f.channels != 1 || f.bits != 16) return 3;
	long long frames = 0;
	n = 8;
	if (ExtAudioFileGetProperty(x, '#frm', &n, &frames) || frames != FRAMES) return 4;
	n = 4;
	if (ExtAudioFileGetProperty(x, 'afil', &n, &inner) || n != 4 || !inner) return 5;

	ASBD c = { 8000, 'lpcm', 1 | 8 /* float, packed */, 4, 1, 4, 1, 32, 0 };
	if (ExtAudioFileSetProperty(x, 'cfmt', sizeof c, &c)) return 6;
	static float out[FRAMES];
	struct ABL abl = { 1, { { 1, sizeof out, out } } };
	unsigned want = FRAMES;
	if (ExtAudioFileRead(x, &want, &abl) || want != FRAMES || abl.b[0].bytes != FRAMES * 4) return 7;
	for (int i = 0; i < FRAMES; i++) {
		float d = out[i] - (float)(i * 256) / 32768.0f;
		if (d > 0.001f || d < -0.001f) return 8;
	}
	if (ExtAudioFileDispose(x) || AudioFileClose(af)) return 9;
	return 0;
}
