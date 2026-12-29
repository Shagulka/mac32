// The layout files of the menu and loading backgrounds in this GoldSrc build say
// "fit", but the code that reads them only knows "scaled". It takes "fit" tiles as
// not scaled, so they leave gaps, which show as black stripes. Here both words mean
// the same. The two libraries each have their own copy of that comparison.
// From Valve32 by Gabor Pinkova, https://github.com/vakesz/Valve32-MacOS (GPL-3.0-or-later).
#include "../src/patches.h"
#include <string.h>
#include <strings.h>

static int layout_word(const char *word, const char *expected)
{
	if (!strcasecmp(expected, "scaled") && !strcasecmp(word, "fit")) return 0;
	return strcasecmp(word, expected);
}
static struct hfn compare = G("strcasecmp for background tiles (mac32 patch)", layout_word, "i:pp");

// the call of strcasecmp at this place in fn
static int redirect(struct image *img, const char *fn, uint32_t place, const uint8_t call[5])
{
	const g32 start = macho_local_sym(img, fn), at = start + place;
	if (!start || memcmp(G2H(at), call, 5)) return 0;
	const int32_t rel = (int32_t)(hfn_stub(&compare) - (at + 5));
	memcpy(G2H(at + 1), &rel, sizeof rel);
	return 1;
}
static int menu(struct image *img)
{
	return redirect(img, "__ZN10CBasePanel19ApplySchemeSettingsEPN5vgui27ISchemeE", 0x43f, (const uint8_t[]){ 0xe8, 0x0a, 0x7d, 0x09, 0x00 });
}
static int loading(struct image *img)
{
	return redirect(img, "__ZN17CVideoMode_Common18LoadStartupGraphicEv", 0x32b, (const uint8_t[]){ 0xe8, 0x88, 0x7a, 0x06, 0x00 });
}

const struct guest_patch patch_goldsrc_menu_background = {
	.library = "gameui.dylib",
	.sha256 = "c0366f1be3ee65834d3dca0c6afbe42a5308da6248fa75dd008665d844ca9109",
	.game = "GoldSrc",
	.what = "the tiles of the menu background are scaled together",
	.apply = menu,
};
const struct guest_patch patch_goldsrc_loading_background = {
	.library = "hw.dylib",
	.sha256 = "df2a9e439cd6bbd0110741336e96b97824c777e092e6c4cb8e6fce75c41fbd6a",
	.game = "GoldSrc",
	.what = "the tiles of the loading background are scaled together",
	.apply = loading,
};
