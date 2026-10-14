// A small QuickTime Movie Toolbox, enough to play Standard MIDI files and to
// fail cleanly everywhere else: 64-bit macOS has no QuickTime.
//
// OpenTTD's qtmidi driver is the user. It opens a .gm file (a Standard MIDI
// file with another extension) with OpenMovieFile/NewMovieFromFile and polls
// IsMovieDone/GetMovieTime. Here a Movie is a token that names a host
// MusicSequence plus a MusicPlayer; time is in a scale of 600 per second.
// Anything that is not a MIDI file gets noMovieFound, so a program that tries
// QuickTime for video or sound sees "no movie" and takes its own path.
//
// The rest (image decompression for ScummVM, the Tune/Note Allocator for
// SDL_mixer, movie recording and GWorlds for Valve's video_quicktime.dylib)
// returns an error and clears the out-pointers it knows: those programs check
// the result and carry on without QuickTime.
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include "thunks.h"
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// error codes come from the SDK (MacErrors.h)
enum { TIME_SCALE = 600, MAX_MIDI = 16 << 20 };

#define U16AT(a) (*(uint16_t *)G2H(a))
#define U32AT(a) (*(uint32_t *)G2H(a))

static pthread_mutex_t qlk = PTHREAD_MUTEX_INITIALIZER;	// any guest thread may call these
static int last_err;						// what GetMoviesError reports

static void set_err(int e) { __atomic_store_n(&last_err, e, __ATOMIC_RELAXED); }

// ---- open files -----------------------------------------------------------------------------
// OpenMovieFile gives a reference number; NewMovieFromFile reads the file it names.
struct mfile { int16_t ref; char *path; struct mfile *next; };
static struct mfile *files;
static int16_t next_ref = 1;

static struct mfile *file_find(int16_t ref)
{
	struct mfile *f = files;
	while (f && f->ref != ref) f = f->next;
	return f;
}

static void t_OpenMovieFile(uint32_t *args, struct hres *r)
{
	// (const FSSpec *spec, short *resRefNum, SInt8 permission)
	@autoreleasepool {
		if (A(1)) U16AT(A(1)) = 0;
		if (!A(0) || !A(1)) { set_err(paramErr); RET(paramErr); return; }
		char path[PATH_MAX];
		int e = mac32_fsspec_path(G2H(A(0)), path, sizeof path);
		if (!e && access(path, R_OK)) e = errno == ENOENT || errno == ENOTDIR ? fnfErr : permErr;
		if (!e) {
			struct mfile *f = calloc(1, sizeof *f);
			f->path = strdup(path);
			pthread_mutex_lock(&qlk);
			while (!next_ref || file_find(next_ref)) next_ref = next_ref >= 0x7fff ? 1 : next_ref + 1;
			f->ref = next_ref++;
			f->next = files;
			files = f;
			pthread_mutex_unlock(&qlk);
			U16AT(A(1)) = (uint16_t)f->ref;
		}
		LOG("quicktime: OpenMovieFile -> %d\n", e);
		set_err(e);
		RET(e);
	}
}

static void t_CloseMovieFile(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	int16_t ref = (int16_t)A(0);
	struct mfile **pp = &files;
	while (*pp && (*pp)->ref != ref) pp = &(*pp)->next;
	struct mfile *f = *pp;
	if (f) *pp = f->next;
	pthread_mutex_unlock(&qlk);
	if (f) { free(f->path); free(f); }
	set_err(f ? noErr : paramErr);
	RET(f ? noErr : paramErr);
}

// ---- movies ---------------------------------------------------------------------------------
// The Movie handed to the guest is a token, never a pointer: nothing in the program
// dereferences a Movie, and a token that was disposed is simply not found again.
struct movie {
	uint32_t tok;
	MusicSequence seq;
	MusicPlayer player;
	Float64 dur_sec;	// length of the longest track
	int32_t dur;		// the same in TIME_SCALE units, rounded up
	int16_t vol;		// 8.8 fixed; 0x0100 is full volume
	int mute;
	struct movie *next;
};
static struct movie *movies;
static uint32_t next_tok = 0x514d0010;	// 'QM' in the high half so a stray value is easy to spot

static struct movie *movie_find(uint32_t tok)
{
	struct movie *m = movies;
	while (m && m->tok != tok) m = m->next;
	set_err(m ? noErr : invalidMovie);
	return m;
}

// The graph of a MusicSequence is a synth, an output unit and a limiter. The
// output unit's volume scales everything. Its units exist once a preroll has
// opened the graph, so the volume is applied again after each preroll.
static void apply_volume(struct movie *m)
{
	AUGraph g = NULL;
	Boolean open = 0;
	if (MusicSequenceGetAUGraph(m->seq, &g) || !g || AUGraphIsOpen(g, &open) || !open) return;
	float v = m->mute || m->vol <= 0 ? 0 : m->vol / 256.0f;
	if (v > 1) v = 1;
	UInt32 n = 0;
	AUGraphGetNodeCount(g, &n);
	for (UInt32 i = 0; i < n; i++) {
		AUNode node;
		AudioComponentDescription d;
		AudioUnit u = NULL;
		if (AUGraphGetIndNode(g, i, &node) || AUGraphNodeInfo(g, node, &d, &u) || !u) continue;
		if (d.componentType == kAudioUnitType_Output)
			AudioUnitSetParameter(u, kHALOutputParam_Volume, kAudioUnitScope_Global, 0, v, 0);
	}
}

static void movie_free(struct movie *m)
{
	if (m->player) {
		MusicPlayerStop(m->player);
		DisposeMusicPlayer(m->player);
	}
	if (m->seq) DisposeMusicSequence(m->seq);
	free(m);
}

static Float64 movie_seconds(struct movie *m)
{
	MusicTimeStamp beats = 0;
	Float64 sec = 0;
	if (MusicPlayerGetTime(m->player, &beats) || MusicSequenceGetSecondsForBeats(m->seq, beats, &sec)) return 0;
	return sec < 0 ? 0 : sec;
}

static int movie_done(struct movie *m) { return movie_seconds(m) >= m->dur_sec; }

static int32_t movie_time(struct movie *m)
{
	if (movie_done(m)) return m->dur;	// exactly the duration once done, as callers compare for equality
	int32_t t = (int32_t)floor(movie_seconds(m) * TIME_SCALE);
	return t < m->dur ? t : m->dur;
}

static void movie_seek(struct movie *m, Float64 sec)
{
	MusicTimeStamp beats = 0;
	if (sec < 0) sec = 0;
	if (!MusicSequenceGetBeatsForSeconds(m->seq, sec, &beats)) MusicPlayerSetTime(m->player, beats);
}

static void t_NewMovieFromFile(uint32_t *args, struct hres *r)
{
	// (Movie *theMovie, short resRefNum, short *resId, StringPtr resName,
	//  short newMovieFlags, Boolean *dataRefWasChanged)
	@autoreleasepool {
		if (A(0)) U32AT(A(0)) = 0;
		if (A(2)) U16AT(A(2)) = 0;
		if (A(5)) *(uint8_t *)G2H(A(5)) = 0;
		int e = paramErr;
		struct movie *m = NULL;
		if (A(0)) {
			pthread_mutex_lock(&qlk);
			struct mfile *f = file_find((int16_t)A(1));
			NSString *path = f ? [NSString stringWithUTF8String:f->path] : nil;
			pthread_mutex_unlock(&qlk);
			e = noMovieFound;
			// stat first: a program may point this at any file, and only a small MIDI file is worth reading
			struct stat sb;
			NSData *data = path && !stat(path.fileSystemRepresentation, &sb) && S_ISREG(sb.st_mode) && sb.st_size <= MAX_MIDI
				? [NSData dataWithContentsOfFile:path] : nil;
			if (!path) e = paramErr;
			// only a Standard MIDI file; by content, because OpenTTD's songs end in .gm
			if (data && data.length >= 4 && data.length <= MAX_MIDI && !memcmp(data.bytes, "MThd", 4)) {
				m = calloc(1, sizeof *m);
				m->vol = 0x0100;
				UInt32 n = 0;
				MusicTimeStamp mx = 0;
				if (NewMusicSequence(&m->seq) || MusicSequenceFileLoadData(m->seq, (CFDataRef)data, kMusicSequenceFile_MIDIType, 0)
				    || NewMusicPlayer(&m->player) || MusicPlayerSetSequence(m->player, m->seq)
				    || MusicSequenceGetTrackCount(m->seq, &n)) {
					movie_free(m);
					m = NULL;
				} else {
					// the tempo track counts too: it can run past the note tracks
					MusicTrack tempo = NULL;
					MusicSequenceGetTempoTrack(m->seq, &tempo);
					for (UInt32 i = 0; i <= n; i++) {
						MusicTrack t = tempo;
						MusicTimeStamp len = 0;
						UInt32 sz = sizeof len;
						if (i < n && MusicSequenceGetIndTrack(m->seq, i, &t)) continue;
						if (t && !MusicTrackGetProperty(t, kSequenceTrackProperty_TrackLength, &len, &sz) && len > mx) mx = len;
					}
					if (MusicSequenceGetSecondsForBeats(m->seq, mx, &m->dur_sec)) m->dur_sec = 0;
					m->dur = (int32_t)ceil(m->dur_sec * TIME_SCALE);
					e = noErr;
				}
			}
			if (m) {
				pthread_mutex_lock(&qlk);
				m->tok = next_tok;
				next_tok += 0x10;
				if (next_tok < 0x514d0010) next_tok = 0x514d0010;
				m->next = movies;
				movies = m;
				pthread_mutex_unlock(&qlk);
				U32AT(A(0)) = m->tok;
			} else if (e == noErr) {
				e = noMovieFound;
			}
		}
		LOG("quicktime: NewMovieFromFile -> %d (movie %#x)\n", e, m ? m->tok : 0);
		set_err(e);
		RET(e);
	}
}

static void t_DisposeMovie(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0)), **pp = &movies;
		while (m && *pp != m) pp = &(*pp)->next;
		if (m) *pp = m->next;
		pthread_mutex_unlock(&qlk);
		if (m) movie_free(m);
	}
}

static void t_SetMovieVolume(uint32_t *args, struct hres *r)
{
	// (Movie, short volume): a NULL or stale movie after a failed open is a no-op
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) {
			m->vol = (int16_t)A(1);
			apply_volume(m);
		}
		pthread_mutex_unlock(&qlk);
	}
}

static void t_GetMovieVolume(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	struct movie *m = movie_find(A(0));
	RET(m ? (uint16_t)m->vol : 0);
	pthread_mutex_unlock(&qlk);
}

static void t_SetMovieAudioMute(uint32_t *args, struct hres *r)
{
	// (Movie, Boolean mute, QTAudioMuteFlags)
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) {
			m->mute = A(1) & 0xff;
			apply_volume(m);
		}
		pthread_mutex_unlock(&qlk);
		RET(m ? noErr : invalidMovie);
	}
}

static void movie_preroll(struct movie *m)
{
	MusicPlayerPreroll(m->player);
	apply_volume(m);
}

static void t_StartMovie(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) {
			movie_preroll(m);
			MusicPlayerStart(m->player);
			apply_volume(m);
		}
		pthread_mutex_unlock(&qlk);
	}
}

static void t_StopMovie(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) MusicPlayerStop(m->player);
		pthread_mutex_unlock(&qlk);
	}
}

static void t_PrerollMovie(uint32_t *args, struct hres *r)
{
	// (Movie, TimeValue time, Fixed rate)
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) movie_preroll(m);
		pthread_mutex_unlock(&qlk);
		RET(m ? noErr : invalidMovie);
	}
}

static void t_GoToBeginningOfMovie(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) movie_seek(m, 0);
		pthread_mutex_unlock(&qlk);
	}
}

static void t_SetMovieTimeValue(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m) movie_seek(m, (int32_t)A(1) / (Float64)TIME_SCALE);
		pthread_mutex_unlock(&qlk);
	}
}

static void t_SetMovieTime(uint32_t *args, struct hres *r)
{
	// (Movie, const TimeRecord *): value is 8 bytes, then the scale
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		if (m && A(1)) {
			int64_t v = *(int64_t *)G2H(A(1));
			int32_t sc = (int32_t)U32AT(A(1) + 8);
			if (sc > 0) movie_seek(m, (Float64)v / sc);
		}
		pthread_mutex_unlock(&qlk);
	}
}

static void t_MoviesTask(uint32_t *args, struct hres *r)
{
	// the MusicPlayer runs on its own; there is nothing to give time to
	(void)args;
	(void)r;
}

static void t_IsMovieDone(uint32_t *args, struct hres *r)
{
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		RET(m ? movie_done(m) : 1);	// nothing left to play in a movie that is not there
		pthread_mutex_unlock(&qlk);
	}
}

static void t_GetMovieTime(uint32_t *args, struct hres *r)
{
	// (Movie, TimeRecord *) -> TimeValue. i386 TimeRecord: wide value (8), TimeScale (4), TimeBase (4)
	@autoreleasepool {
		pthread_mutex_lock(&qlk);
		struct movie *m = movie_find(A(0));
		int32_t t = m ? movie_time(m) : 0;
		pthread_mutex_unlock(&qlk);
		if (A(1)) {
			*(int64_t *)G2H(A(1)) = t;
			U32AT(A(1) + 8) = TIME_SCALE;
			U32AT(A(1) + 12) = 0;
		}
		RET(t);
	}
}

static void t_GetMovieDuration(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	struct movie *m = movie_find(A(0));
	RET(m ? m->dur : 0);
	pthread_mutex_unlock(&qlk);
}

static void t_GetMovieTimeScale(uint32_t *args, struct hres *r) { (void)args; RET(TIME_SCALE); }

static void t_GetMoviePreferredRate(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	RET(movie_find(A(0)) ? 0x10000 : 0);	// 1.0 as Fixed
	pthread_mutex_unlock(&qlk);
}

static void t_UpdateMovie(uint32_t *args, struct hres *r)
{
	pthread_mutex_lock(&qlk);
	int e = movie_find(A(0)) ? noErr : invalidMovie;
	pthread_mutex_unlock(&qlk);
	RET(e);
}

static void t_EnterMovies(uint32_t *args, struct hres *r) { (void)args; set_err(noErr); RET(noErr); }
// OpenTTD calls ExitMovies after every song and EnterMovies again for the next, so it keeps no state
static void t_ExitMovies(uint32_t *args, struct hres *r) { (void)args; (void)r; }
static void t_GetMoviesError(uint32_t *args, struct hres *r) { (void)args; RET(__atomic_load_n(&last_err, __ATOMIC_RELAXED)); }

// ---- calls that do nothing ------------------------------------------------------------------
static void t_void(uint32_t *args, struct hres *r) { (void)args; (void)r; }
static void t_zero(uint32_t *args, struct hres *r) { (void)args; RET(0); }

// ---- calls that fail ------------------------------------------------------------------------
// Each clears the out-pointers it takes (argument index, byte count) and returns an error.
struct zout { int8_t arg; uint8_t size; };
static void zero_outs(const uint32_t *args, const struct zout *z, size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (z[i].size && args[z[i].arg]) memset(G2H(args[z[i].arg]), 0, z[i].size);
}
#define FAIL(fn, err, ...) \
	static void fn(uint32_t *args, struct hres *r) \
	{ \
		static const struct zout z[] = { { 0, 0 }, __VA_ARGS__ }; \
		zero_outs(args, z, sizeof z / sizeof z[0]); \
		set_err(err); \
		RET(err); \
	}

// image compression (ScummVM decodes QuickTime-compressed PICT images with these)
FAIL(t_FindCodec, codecUnimpErr, { 2, 4 }, { 3, 4 })		// (type, spec, *compressor, *decompressor)
FAIL(t_DecompressSequenceBeginS, codecUnimpErr, { 0, 4 })	// (*ImageSequence, desc, data, size, port, ...)
FAIL(t_DecompressSequenceFrameS, codecUnimpErr, { 4, 2 })	// (seq, data, size, inFlags, CodecFlags *outFlags, proc): 2 bytes
FAIL(t_CDSequenceEnd, paramErr)
FAIL(t_SetDSequenceMatrix, paramErr)
FAIL(t_CompressImage, codecUnimpErr)
FAIL(t_GetCodecInfo, codecUnimpErr)				// (*CodecInfo, type, codec): size not needed to fail
FAIL(t_GetMaxCompressionSize, codecUnimpErr, { 6, 4 })	// (..., long *size)
FAIL(t_ICMImageDescriptionSetProperty, codecUnimpErr)

// components: SDL_mixer asks for the Note Allocator and Music Component; with
// no component it falls back to its other MIDI players, so none is offered
FAIL(t_GetComponentInfo, invalidComponentID, { 1, 20 })	// (component, ComponentDescription *, name, info, icon)
FAIL(t_Tune, badComponentInstance)				// every Tune* and NA* call on an instance that cannot exist

// Movie recording, data references and GWorlds (Valve's video_quicktime.dylib)
FAIL(t_NewMovieFromDataRef, couldNotResolveDataRef, { 0, 4 }, { 2, 2 })	// (Movie *, flags, short *id, dataRef, type)
FAIL(t_QTNewDataReferenceFromFullPathCFString, paramErr, { 3, 4 }, { 4, 4 })	// (path, style, flags, *ref, *type)
FAIL(t_QTNewGWorld, memFullErr, { 0, 4 })			// (*GWorldPtr, pixelFormat, bounds, ctab, gdev, flags)
FAIL(t_QTSetPixMapHandleGammaLevel, paramErr)
FAIL(t_QTAudioContextCreateForAudioDevice, paramErr, { 3, 4 })	// (allocator, deviceUID, options, *ctx)
FAIL(t_SetMovieAudioContext, paramErr)
FAIL(t_QTSoundDescriptionCreate, paramErr, { 6, 4 })		// (..., SoundDescriptionHandle *)
FAIL(t_MediaGetPublicInfo, paramErr)
FAIL(t_MediaHasCharacteristic, paramErr, { 2, 1 })		// (Media, characteristic, Boolean *)
FAIL(t_MovieRecord, paramErr)					// AddMediaSample(2), AddMovieToStorage, BeginMediaEdits, ...
FAIL(t_CreateMovieStorage, paramErr, { 5, 4 }, { 6, 4 })	// (dataRef, type, creator, tag, flags, *handler, *movie)
FAIL(t_CloseMovieStorage, paramErr)

static void t_GetMovieNaturalBoundsRect(uint32_t *args, struct hres *r)
{
	(void)r;
	if (A(1)) memset(G2H(A(1)), 0, 8);	// an empty Rect
}

static void t_MovieNextInteresting(uint32_t *args, struct hres *r)
{
	// GetMovieNextInterestingTime: -1 as the time means there is none
	(void)r;
	if (A(6)) U32AT(A(6)) = (uint32_t)-1;
	if (A(7)) U32AT(A(7)) = 0;
}
static void t_MediaNextInteresting(uint32_t *args, struct hres *r)
{
	// GetMediaNextInterestingDisplayTime(Media, short flags, TimeValue64 decodeTime,
	// Fixed rate, TimeValue64 *time, TimeValue64 *duration). The 64-bit decodeTime takes
	// two stack slots (A(2), A(3)), so rate is A(4) and the out pointers are A(5), A(6).
	// Same answer: none.
	(void)r;
	int64_t none = -1, zero = 0;
	if (A(5)) memcpy(G2H(A(5)), &none, 8);
	if (A(6)) memcpy(G2H(A(6)), &zero, 8);
}

static void t_FixRatio(uint32_t *args, struct hres *r)
{
	// Fixed FixRatio(short numer, short denom): numer / denom in 16.16, saturating
	int32_t n = (int16_t)A(0), d = (int16_t)A(1);
	if (!d) { RET(n < 0 ? 0x80000000u : 0x7fffffffu); return; }
	int64_t v = ((int64_t)n << 16) / d;
	RET(v > 0x7fffffff ? 0x7fffffff : v < (int64_t)INT32_MIN ? (uint32_t)INT32_MIN : (uint32_t)v);
}

static struct hfn qt[] = {
	R("_EnterMovies", t_EnterMovies), R("_ExitMovies", t_ExitMovies), R("_GetMoviesError", t_GetMoviesError),
	R("_OpenMovieFile", t_OpenMovieFile), R("_CloseMovieFile", t_CloseMovieFile),
	R("_NewMovieFromFile", t_NewMovieFromFile), R("_DisposeMovie", t_DisposeMovie),
	R("_SetMovieVolume", t_SetMovieVolume), R("_GetMovieVolume", t_GetMovieVolume),
	R("_SetMovieAudioMute", t_SetMovieAudioMute),
	R("_StartMovie", t_StartMovie), R("_StopMovie", t_StopMovie), R("_PrerollMovie", t_PrerollMovie),
	R("_GoToBeginningOfMovie", t_GoToBeginningOfMovie), R("_SetMovieTimeValue", t_SetMovieTimeValue),
	R("_SetMovieTime", t_SetMovieTime), R("_MoviesTask", t_MoviesTask), R("_IsMovieDone", t_IsMovieDone),
	R("_GetMovieTime", t_GetMovieTime), R("_GetMovieDuration", t_GetMovieDuration),
	R("_GetMovieTimeScale", t_GetMovieTimeScale), R("_GetMoviePreferredRate", t_GetMoviePreferredRate),
	R("_UpdateMovie", t_UpdateMovie),

	// ScummVM
	R("_FindCodec", t_FindCodec), R("_DecompressSequenceBeginS", t_DecompressSequenceBeginS),
	R("_DecompressSequenceFrameS", t_DecompressSequenceFrameS), R("_CDSequenceEnd", t_CDSequenceEnd),
	R("_SetDSequenceMatrix", t_SetDSequenceMatrix), R("_GetComponentInfo", t_GetComponentInfo),
	R("_OpenDefaultComponent", t_zero),

	// SDL_mixer's Tune and Note Allocator calls (never reached: OpenDefaultComponent gives no instance)
	R("_NAStuffToneDescription", t_Tune), R("_TuneGetStatus", t_Tune), R("_TunePreroll", t_Tune),
	R("_TuneQueue", t_Tune), R("_TuneSetHeader", t_Tune), R("_TuneSetTimeScale", t_Tune),
	R("_TuneSetVolume", t_Tune), R("_TuneStop", t_Tune), R("_TuneUnroll", t_Tune),

	// Valve's video_quicktime.dylib
	R("_NewMovieFromDataRef", t_NewMovieFromDataRef),
	R("_QTNewDataReferenceFromFullPathCFString", t_QTNewDataReferenceFromFullPathCFString),
	R("_QTNewGWorld", t_QTNewGWorld), R("_QTGetPixMapHandleRowBytes", t_zero),
	R("_QTSetPixMapHandleGammaLevel", t_QTSetPixMapHandleGammaLevel),
	R("_QTSetPixMapHandleRequestedGammaLevel", t_QTSetPixMapHandleGammaLevel),
	R("_QTAudioContextCreateForAudioDevice", t_QTAudioContextCreateForAudioDevice),
	R("_QTAudioContextRelease", t_void), R("_SetMovieAudioContext", t_SetMovieAudioContext),
	R("_QTSoundDescriptionCreate", t_QTSoundDescriptionCreate),
	R("_SetMovieBox", t_void), R("_SetMovieGWorld", t_void),
	R("_GetMovieNaturalBoundsRect", t_GetMovieNaturalBoundsRect),
	R("_GetMovieNextInterestingTime", t_MovieNextInteresting),
	R("_GetMediaNextInterestingDisplayTime", t_MediaNextInteresting),
	R("_GetMovieIndTrackType", t_zero), R("_GetTrackMedia", t_zero), R("_GetMediaHandler", t_zero),
	R("_GetMediaDuration", t_zero), R("_GetMediaDisplayDuration", t_zero),
	R("_GetMediaSampleCount", t_zero), R("_GetMediaTimeScale", t_zero),
	R("_NewMovieTrack", t_zero), R("_NewTrackMedia", t_zero),
	R("_MediaGetPublicInfo", t_MediaGetPublicInfo), R("_MediaHasCharacteristic", t_MediaHasCharacteristic),
	R("_AddMediaSample", t_MovieRecord), R("_AddMediaSample2", t_MovieRecord),
	R("_AddMovieToStorage", t_MovieRecord), R("_BeginMediaEdits", t_MovieRecord),
	R("_EndMediaEdits", t_MovieRecord), R("_InsertMediaIntoTrack", t_MovieRecord),
	R("_CreateMovieStorage", t_CreateMovieStorage), R("_CloseMovieStorage", t_CloseMovieStorage),
	R("_CompressImage", t_CompressImage), R("_GetCodecInfo", t_GetCodecInfo),
	R("_GetMaxCompressionSize", t_GetMaxCompressionSize),
	R("_ICMImageDescriptionSetProperty", t_ICMImageDescriptionSetProperty),
	R("_FixRatio", t_FixRatio),
};

void thunks_qt_init(void) { REGISTER(qt); }
