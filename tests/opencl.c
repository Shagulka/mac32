// OpenCL: no device, so no context, with the error a Mac without OpenCL
// gives; the program goes on without it.
typedef long cl_context_properties;
typedef unsigned long long cl_device_type;
extern void *clCreateContextFromType(const cl_context_properties *, cl_device_type, void *notify, void *user_data, int *error);
extern int clGetContextInfo(void *context, unsigned name, unsigned long size, void *value, unsigned long *size_ret);
extern int clReleaseContext(void *context);
extern void clLogMessagesToStdoutAPPLE(const char *, const void *, unsigned long, void *);

enum { CL_DEVICE_TYPE_GPU = 4, CL_CONTEXT_PROPERTY_USE_CGL_SHAREGROUP_APPLE = 0x10000000 };

int main(void)
{
	cl_context_properties properties[] = { CL_CONTEXT_PROPERTY_USE_CGL_SHAREGROUP_APPLE, 0x1234, 0 };
	int error = 0;
	void *context = clCreateContextFromType(properties, CL_DEVICE_TYPE_GPU, clLogMessagesToStdoutAPPLE, 0, &error);
	if (context || error != -1) return 1;						// CL_DEVICE_NOT_FOUND
	if (clCreateContextFromType(0, (cl_device_type)1 << 32 | CL_DEVICE_TYPE_GPU, 0, 0, 0)) return 2;
	if (clGetContextInfo(0, 0x1081, 0, 0, 0) != -34 || clReleaseContext(0) != -34) return 3;	// CL_INVALID_CONTEXT
	return 0;
}
