// bzip2 decompression with the i386 bz_stream (48 bytes), in two output
// pieces so the stream is synced between calls. The data is
// "Deus Ex bzip2 test line.\n" 40 times, from bzip2 -9.
typedef struct {
	char *next_in;
	unsigned avail_in, total_in_lo32, total_in_hi32;
	char *next_out;
	unsigned avail_out, total_out_lo32, total_out_hi32;
	void *state, *bzalloc, *bzfree, *opaque;
} bz_stream;
_Static_assert(sizeof(bz_stream) == 48, "i386 bz_stream size");

extern int BZ2_bzDecompressInit(bz_stream *, int, int);
extern int BZ2_bzDecompress(bz_stream *);
extern int BZ2_bzDecompressEnd(bz_stream *);

static const unsigned char data[] = {
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x51, 0xab, 0x19, 0xc0, 0x00, 0x00,
	0x9f, 0xdd, 0x80, 0x00, 0x10, 0x40, 0x01, 0x10, 0x00, 0x06, 0x00, 0x12, 0x25, 0x4e, 0x50, 0x20,
	0x00, 0x70, 0x50, 0xd3, 0x4c, 0x00, 0x05, 0x2a, 0xa6, 0x86, 0x87, 0xa8, 0xd8, 0xa7, 0x02, 0x7e,
	0x13, 0x42, 0x64, 0x4e, 0x44, 0xc0, 0x99, 0x13, 0xd0, 0x9e, 0xc2, 0x64, 0x4e, 0x44, 0xc0, 0x99,
	0x13, 0x62, 0x79, 0x13, 0x41, 0x36, 0x26, 0x04, 0xe8, 0x4f, 0x02, 0x70, 0x26, 0x84, 0xd8, 0x9f,
	0xc5, 0xdc, 0x91, 0x4e, 0x14, 0x24, 0x14, 0x6a, 0xc6, 0x70, 0x00,
};
static const char line[] = "Deus Ex bzip2 test line.\n";

int main(void)
{
	static char out[2000];
	bz_stream s = { 0 };
	if (BZ2_bzDecompressInit(&s, 0, 0) || !s.state) return 1;
	s.next_in = (char *)data;
	s.avail_in = sizeof data;
	s.next_out = out;
	s.avail_out = 500;
	if (BZ2_bzDecompress(&s) != 0 /* BZ_OK */ || s.avail_out || s.next_out != out + 500) return 2;
	s.avail_out = sizeof out - 500;
	if (BZ2_bzDecompress(&s) != 4 /* BZ_STREAM_END */ || s.total_out_lo32 != 1000 || s.total_in_lo32 != sizeof data) return 3;
	for (int i = 0; i < 1000; i++) if (out[i] != line[i % 25]) return 4;
	if (BZ2_bzDecompressEnd(&s) || s.state) return 5;
	return 0;
}
