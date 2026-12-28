// The old Mac Toolbox underneath Apple's 32-bit QuickTime 7 (toolbox.c,
// tbfiles.m). Registered only when MAC32_QUICKTIME names a copy of it.
#pragma once
#include "thunks.h"

#define P32(a) (*(uint32_t *)G2H(a))
#define P16(a) (*(uint16_t *)G2H(a))
#define P8(a)  (*(uint8_t *)G2H(a))

// Memory Manager: a handle is a guest address of a master pointer
g32 tb_newhandle(uint32_t n);
g32 tb_handle_from(const void *data, uint32_t n);
void tb_disposehandle(g32 h);
uint32_t tb_handlesize(g32 h);
int tb_sethandlesize(g32 h, uint32_t n);
void tb_memerr(int e);

g32 tb_get_resource(uint32_t type, int id);

// files
int tb_fork_open(const char *path, int rsrc, int perm);	// a refnum > 0, or an OSErr
int tb_read_whole(const char *path, int rsrc, uint8_t **data, size_t *n);
g32 tb_call_pascal(g32 fn, int nargs, ...);

const char *macho_quicktime_root(void);
void toolbox_components_init(void);
void thunks_toolbox_init(void);
void thunks_tbfiles_init(void);
