// OpenAL: extension and enum queries, functions looked up by name, and the
// float-vector setters. The device part is skipped on a Mac with no sound
// output.
extern char alcIsExtensionPresent(void *device, const char *name);
extern int alcGetEnumValue(void *device, const char *name);
extern void *alcGetProcAddress(void *device, const char *name);
extern void *alcOpenDevice(const char *name);
extern char alcCloseDevice(void *device);
extern void *alcCreateContext(void *device, const int *attributes);
extern char alcMakeContextCurrent(void *context);
extern void alcDestroyContext(void *context);
extern int alGetError(void);
extern float alGetFloat(int name);
extern void alDistanceModel(int model);
extern void alListenerfv(int name, const float *values);
extern void alSourcefv(unsigned source, int name, const float *values);
extern void alGenSources(int n, unsigned *sources);
extern void alDeleteSources(int n, const unsigned *sources);

enum { ALC_FREQUENCY = 0x1007, AL_POSITION = 0x1004, AL_ORIENTATION = 0x100F,
       AL_DOPPLER_FACTOR = 0xC000, AL_INVERSE_DISTANCE_CLAMPED = 0xD002 };

int main(void)
{
	if (!alcIsExtensionPresent(0, "ALC_EXT_CAPTURE")) return 1;
	if (alcIsExtensionPresent(0, "ALC_EXT_no_such_extension")) return 2;
	if (alcGetEnumValue(0, "ALC_FREQUENCY") != ALC_FREQUENCY) return 3;

	// a bridged function comes back as something this program can call
	int (*get_error)(void) = alcGetProcAddress(0, "alGetError");
	if (!get_error) return 4;
	if (alcGetProcAddress(0, "alNoSuchFunction")) return 5;

	void *device = alcOpenDevice(0);
	if (!device) return 0;
	void *context = alcCreateContext(device, 0);
	if (!context || !alcMakeContextCurrent(context)) return 6;
	if (get_error()) return 7;

	if (alGetFloat(AL_DOPPLER_FACTOR) != 1.0f) return 8;
	alDistanceModel(AL_INVERSE_DISTANCE_CLAMPED);
	float orientation[6] = { 0, 0, -1, 0, 1, 0 }, position[3] = { 1, 2, 3 };
	alListenerfv(AL_ORIENTATION, orientation);
	unsigned source = 0;
	alGenSources(1, &source);
	alSourcefv(source, AL_POSITION, position);
	if (alGetError()) return 9;
	alSourcefv(source, 0x7777, position);		// not a property: AL_INVALID_ENUM
	if (alGetError() != 0xA002) return 10;
	alDeleteSources(1, &source);

	alcMakeContextCurrent(0);
	alcDestroyContext(context);
	alcCloseDevice(device);
	return 0;
}
