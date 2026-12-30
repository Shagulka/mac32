// libcurl: the Mac's own, for games that fetch files over HTTP (Source gets the maps
// and sounds of a server with it). Options that take a pointer are passed on only when
// it is known what they point at; the others are answered with "unknown option".
// From Valve32 by Gabor Pinkova, https://github.com/vakesz/Valve32-MacOS (GPL-3.0-or-later).
#include "thunks.h"
#include <curl/curl.h>
#include <stdlib.h>
#include <string.h>

struct transfer {
	CURL *curl;
	g32 write_fn, write_data, header_fn, header_data, progress_fn, progress_data;
	g32 buffer, text;			// what callbacks read, and the last string told
	size_t room;
};

static struct transfer *transfer_of(g32 handle) { return handle ? *(struct transfer **)G2H(handle) : NULL; }

static size_t deliver(struct transfer *t, g32 fn, g32 to, const char *data, size_t n)
{
	if (!fn) return 0;
	if (n > t->room) {
		if (t->buffer) gfree(t->buffer);
		t->buffer = gmalloc((uint32_t)n);
		t->room = t->buffer ? n : 0;
		if (!t->buffer) return 0;
	}
	memcpy(G2H(t->buffer), data, n);
	return (uint32_t)gcall(fn, 4, t->buffer, 1, (uint32_t)n, to);
}
static size_t on_write(char *data, size_t size, size_t n, void *of)
{
	struct transfer *t = of;
	if (!t->write_fn) return fwrite(data, 1, size * n, t->write_data ? gfile_host(t->write_data) : stdout);	// curl's own way
	return deliver(t, t->write_fn, t->write_data, data, size * n);
}
static size_t on_header(char *data, size_t size, size_t n, void *of)
{
	struct transfer *t = of;
	return deliver(t, t->header_fn, t->header_data, data, size * n);
}
static int on_progress(void *of, curl_off_t total, curl_off_t now, curl_off_t up_total, curl_off_t up_now)
{
	struct transfer *t = of;
	const double amounts[4] = { (double)total, (double)now, (double)up_total, (double)up_now };
	uint32_t w[8];
	memcpy(w, amounts, sizeof w);
	return (int)gcall(t->progress_fn, 9, t->progress_data, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
}

static void t_global_init(uint32_t *args, struct hres *r) { (void)args; RET(curl_global_init(CURL_GLOBAL_DEFAULT)); }
static void t_easy_init(uint32_t *args, struct hres *r)
{
	(void)args;
	struct transfer *t = calloc(1, sizeof *t);
	const g32 handle = gcalloc(1, sizeof t);
	if (!t || !handle || !(t->curl = curl_easy_init())) {
		free(t);
		if (handle) gfree(handle);
		RET(0);
		return;
	}
	curl_easy_setopt(t->curl, CURLOPT_WRITEFUNCTION, on_write);
	curl_easy_setopt(t->curl, CURLOPT_WRITEDATA, t);
	*(struct transfer **)G2H(handle) = t;
	RET(handle);
}
static void t_easy_cleanup(uint32_t *args, struct hres *r)
{
	struct transfer *t = transfer_of(args[0]);
	RET(0);
	if (!t) return;
	curl_easy_cleanup(t->curl);
	if (t->buffer) gfree(t->buffer);
	if (t->text) gfree(t->text);
	free(t);
	gfree(args[0]);
}
static void t_easy_setopt(uint32_t *args, struct hres *r)
{
	struct transfer *t = transfer_of(args[0]);
	const uint32_t option = args[1], value = args[2];
	if (!t) { RET(CURLE_BAD_FUNCTION_ARGUMENT); return; }
	RET(CURLE_OK);
	switch (option) {
	case CURLOPT_WRITEFUNCTION: t->write_fn = value; return;
	case CURLOPT_WRITEDATA: t->write_data = value; return;
	case CURLOPT_HEADERDATA: t->header_data = value; return;
	case CURLOPT_HEADERFUNCTION:
		t->header_fn = value;
		curl_easy_setopt(t->curl, CURLOPT_HEADERFUNCTION, value ? on_header : NULL);
		curl_easy_setopt(t->curl, CURLOPT_HEADERDATA, value ? t : NULL);
		return;
	case 20056:				// CURLOPT_PROGRESSFUNCTION
		t->progress_fn = value;
		curl_easy_setopt(t->curl, CURLOPT_XFERINFOFUNCTION, value ? on_progress : NULL);
		curl_easy_setopt(t->curl, CURLOPT_XFERINFODATA, t);
		return;
	case CURLOPT_XFERINFODATA: t->progress_data = value; return;	// also CURLOPT_PROGRESSDATA
	case CURLOPT_URL: case CURLOPT_PROXY: case CURLOPT_REFERER: case CURLOPT_USERAGENT:
	case CURLOPT_USERPWD: case CURLOPT_PROXYUSERPWD: case CURLOPT_ACCEPT_ENCODING: case CURLOPT_COOKIE:
		RET(curl_easy_setopt(t->curl, (CURLoption)option, value ? (const char *)G2H(value) : NULL));
		return;
	}
	if (option < CURLOPTTYPE_OBJECTPOINT) { RET(curl_easy_setopt(t->curl, (CURLoption)option, (long)(int32_t)value)); return; }
	if (option >= CURLOPTTYPE_OFF_T && option < CURLOPTTYPE_BLOB) {
		RET(curl_easy_setopt(t->curl, (CURLoption)option, (curl_off_t)(value | (uint64_t)args[3] << 32)));
		return;
	}
	static int told;
	if (!told++) fprintf(stderr, "[mac32] libcurl: option %u is not bridged\n", option);
	RET(CURLE_UNKNOWN_OPTION);
}
static void t_easy_perform(uint32_t *args, struct hres *r)
{
	struct transfer *t = transfer_of(args[0]);
	RET(t ? curl_easy_perform(t->curl) : CURLE_BAD_FUNCTION_ARGUMENT);
}
static void t_easy_getinfo(uint32_t *args, struct hres *r)
{
	struct transfer *t = transfer_of(args[0]);
	const CURLINFO info = (CURLINFO)args[1];
	void *out = G2H(args[2]);
	CURLcode result = CURLE_UNKNOWN_OPTION;
	if (!t || !args[2]) { RET(CURLE_BAD_FUNCTION_ARGUMENT); return; }
	switch (args[1] & CURLINFO_TYPEMASK) {
	case CURLINFO_LONG: {
		long v = 0;
		if (!(result = curl_easy_getinfo(t->curl, info, &v))) *(int32_t *)out = (int32_t)v;
		break;
	}
	case CURLINFO_DOUBLE: {
		double v = 0;
		if (!(result = curl_easy_getinfo(t->curl, info, &v))) memcpy(out, &v, sizeof v);
		break;
	}
	case CURLINFO_STRING: {
		char *v = NULL;
		if ((result = curl_easy_getinfo(t->curl, info, &v))) break;
		if (t->text) gfree(t->text);
		*(g32 *)out = t->text = v ? gstrdup(v) : 0;
		break;
	}
	}
	RET(result);
}

static struct hfn z[] = {
	R("_curl_global_init", t_global_init), R("_curl_easy_init", t_easy_init), R("_curl_easy_cleanup", t_easy_cleanup),
	R("_curl_easy_setopt", t_easy_setopt), R("_curl_easy_perform", t_easy_perform), R("_curl_easy_getinfo", t_easy_getinfo),
};
void thunks_curl_init(void) { REGISTER(z); }
