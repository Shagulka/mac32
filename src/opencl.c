// OpenCL is not offered to programs: a context cannot be made, as on a Mac
// with no OpenCL device. Programs that use OpenCL only as an extra (Deus Ex:
// Human Revolution asks for a context shared with its OpenGL one) go on
// without it.
#include "thunks.h"

enum { CL_SUCCESS = 0, CL_DEVICE_NOT_FOUND = -1, CL_INVALID_CONTEXT = -34 };

static g32 w_clCreateContextFromType(g32 properties, uint64_t device_type, g32 notify, g32 user_data, int32_t *error)
{
	(void)properties, (void)device_type, (void)notify, (void)user_data;
	if (error) *error = CL_DEVICE_NOT_FOUND;
	return 0;
}

static g32 w_clCreateContext(g32 properties, uint32_t count, g32 devices, g32 notify, g32 user_data, int32_t *error)
{
	(void)properties, (void)count, (void)devices, (void)notify, (void)user_data;
	if (error) *error = CL_DEVICE_NOT_FOUND;
	return 0;
}

static int32_t w_cl_invalid_context(void) { return CL_INVALID_CONTEXT; }
static void w_clLogMessagesToStdoutAPPLE(void) {}

static struct hfn opencl_entries[] = {
	G("_clCreateContextFromType", w_clCreateContextFromType, "u:uluup"),
	G("_clCreateContext", w_clCreateContext, "u:uuuuup"),
	G("_clGetContextInfo", w_cl_invalid_context, "i:"),
	G("_clRetainContext", w_cl_invalid_context, "i:"),
	G("_clReleaseContext", w_cl_invalid_context, "i:"),
	G("_clLogMessagesToStdoutAPPLE", w_clLogMessagesToStdoutAPPLE, "v:"),
};

void thunks_opencl_init(void) { REGISTER(opencl_entries); }
