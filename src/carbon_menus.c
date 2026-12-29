// Carbon Menu Manager functions that 64-bit HIToolbox no longer has. The
// rest of the Menu Manager goes to the host (src/carbon_thunks.c): its menus
// are kept beside the Cocoa menu bar, so the program can build and query its
// menus, while the menu bar on screen stays the one AppKit made.
#include <Carbon/Carbon.h>
#include "thunks.h"
#include "../tools/carbon_protos.h"

// the first item with this command, in inMenu and its submenus (NULL: all menus)
static int find_command(MenuRef menu, MenuCommand command, MenuRef *found, MenuItemIndex *index)
{
	return GetIndMenuItemWithCommandID(menu, command, 1, found, index) == noErr;
}

static void w_EnableMenuCommand(MenuRef menu, MenuCommand command)
{
	MenuRef found;
	MenuItemIndex index;
	if (find_command(menu, command, &found, &index)) EnableMenuItem(found, index);
}

static Boolean w_IsMenuCommandEnabled(MenuRef menu, MenuCommand command)
{
	MenuRef found;
	MenuItemIndex index;
	return find_command(menu, command, &found, &index) && IsMenuItemEnabled(found, index);
}

static OSStatus w_SetMenuCommandMark(MenuRef menu, MenuCommand command, UniChar mark)
{
	MenuRef found;
	MenuItemIndex index;
	if (!find_command(menu, command, &found, &index)) return menuItemNotFoundErr;
	SetItemMark(found, index, mark);
	return noErr;
}

// The Help menu the system would add: made once, the last menu in the root menu.
static OSStatus w_HMGetHelpMenu(MenuRef *help_menu, MenuItemIndex *first_custom)
{
	static MenuRef help;
	if (!help) {
		MenuRef root = AcquireRootMenu();
		MenuRef menu;
		MenuItemIndex index;
		if (!root || CreateNewMenu(0, 0, &menu) != noErr) return paramErr;
		SetMenuTitleWithCFString(menu, CFSTR("Help"));
		if (AppendMenuItemTextWithCFString(root, CFSTR("Help"), 0, 0, &index) != noErr ||
		    SetMenuItemHierarchicalMenu(root, index, menu) != noErr) {
			CFRelease(menu);
			return paramErr;
		}
		help = menu;
	}
	if (help_menu) *help_menu = help;
	if (first_custom) *first_custom = 1;
	return noErr;
}

// SetMenuBar installs a menu bar that GetNewMBar read from a resource. There
// are no resources here, so GetNewMBar (src/libc3.c) returns none and
// programs make their menus one by one.
static void w_SetMenuBar(void *menu_bar) { (void)menu_bar; }

static struct hfn carbon_menu_entries[] = {
	G("_EnableMenuCommand", w_EnableMenuCommand, "v:ou"),
	G("_IsMenuCommandEnabled", w_IsMenuCommandEnabled, "b:ou"),
	G("_SetMenuCommandMark", w_SetMenuCommandMark, "i:ouu"),
	G("_HMGetHelpMenu", w_HMGetHelpMenu, "i:Op"),
	G("_SetMenuBar", w_SetMenuBar, "v:p"),
};

void thunks_carbon_menus_init(void) { REGISTER(carbon_menu_entries); }
