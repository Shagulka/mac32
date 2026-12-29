// Carbon menus: a program builds its menu bar item by item, then finds,
// enables, disables and marks items by their command IDs.
typedef unsigned short MenuItemIndex;
typedef void *MenuRef;
extern const void *CFStringCreateWithCString(const void *, const char *, unsigned);
extern long CFStringCompare(const void *, const void *, unsigned long);
extern MenuRef AcquireRootMenu(void);
extern long CreateNewMenu(short id, unsigned long attributes, MenuRef *menu);
extern long SetMenuTitleWithCFString(MenuRef, const void *title);
extern long AppendMenuItemTextWithCFString(MenuRef, const void *text, unsigned long attributes,
	unsigned long command, MenuItemIndex *index);
extern long InsertMenuItemTextWithCFString(MenuRef, const void *text, MenuItemIndex after,
	unsigned long attributes, unsigned long command);
extern long SetMenuItemHierarchicalMenu(MenuRef, MenuItemIndex, MenuRef);
extern long GetMenuItemHierarchicalMenu(MenuRef, MenuItemIndex, MenuRef *);
extern long GetIndMenuItemWithCommandID(MenuRef, unsigned long command, unsigned long n, MenuRef *, MenuItemIndex *);
extern short GetMenuItemCommandID(MenuRef, MenuItemIndex, unsigned long *command);
extern long CopyMenuItemTextAsCFString(MenuRef, MenuItemIndex, const void **text);
extern long SetMenuItemTextWithCFString(MenuRef, MenuItemIndex, const void *text);
extern void EnableMenuCommand(MenuRef, unsigned long command);
extern void DisableMenuCommand(MenuRef, unsigned long command);
extern unsigned char IsMenuCommandEnabled(MenuRef, unsigned long command);
extern long SetMenuCommandMark(MenuRef, unsigned long command, unsigned short mark);
extern long HMGetHelpMenu(MenuRef *, MenuItemIndex *);
extern short SetMenuItemCommandKey(MenuRef, MenuItemIndex, unsigned char virtual_key, unsigned short key);
extern short SetMenuItemModifiers(MenuRef, MenuItemIndex, unsigned char modifiers);
extern void DeleteMenuItem(MenuRef, MenuItemIndex);
extern void SetMenuBar(void *);

#define STR(s) CFStringCreateWithCString(0, s, 0x08000100)

int main(void)
{
	MenuRef root = AcquireRootMenu(), edit = 0, found = 0;
	MenuItemIndex index = 0, copy = 0;
	if (!root) return 1;
	if (CreateNewMenu(130, 0, &edit) || !edit) return 2;
	if (SetMenuTitleWithCFString(edit, STR("Edit"))) return 3;
	if (AppendMenuItemTextWithCFString(edit, STR("Cut"), 0, 'cut ', &index) || index != 1) return 4;
	if (AppendMenuItemTextWithCFString(edit, STR("Copie"), 0, 'copy', &copy) || copy != 2) return 5;
	if (InsertMenuItemTextWithCFString(edit, STR("Undo"), 0, 0, 'undo')) return 6;	// now first
	if (SetMenuItemTextWithCFString(edit, 3, STR("Copy"))) return 7;
	if (SetMenuItemCommandKey(edit, 3, 0, 'C') || SetMenuItemModifiers(edit, 3, 0)) return 8;

	if (AppendMenuItemTextWithCFString(root, STR("Edit"), 0, 0, &index)) return 9;
	if (SetMenuItemHierarchicalMenu(root, index, edit)) return 10;
	if (GetMenuItemHierarchicalMenu(root, index, &found) || found != edit) return 11;

	// found from the root menu, through the submenu
	found = 0; index = 0;
	if (GetIndMenuItemWithCommandID(0, 'copy', 1, &found, &index) || found != edit || index != 3) return 12;
	unsigned long command = 0;
	if (GetMenuItemCommandID(edit, 1, &command) || command != 'undo') return 13;
	const void *text = 0;
	if (CopyMenuItemTextAsCFString(edit, 3, &text) || CFStringCompare(text, STR("Copy"), 0)) return 14;

	// commands the 64-bit system no longer has
	if (!IsMenuCommandEnabled(0, 'copy')) return 15;
	DisableMenuCommand(0, 'copy');
	if (IsMenuCommandEnabled(0, 'copy')) return 16;
	EnableMenuCommand(edit, 'copy');
	if (!IsMenuCommandEnabled(edit, 'copy')) return 17;
	if (IsMenuCommandEnabled(0, 'none')) return 18;
	if (SetMenuCommandMark(0, 'cut ', 0x12)) return 19;			// checkMark
	if (SetMenuCommandMark(0, 'none', 0x12) == 0) return 20;

	MenuRef help = 0, again = 0;
	MenuItemIndex first = 0;
	if (HMGetHelpMenu(&help, &first) || !help || first != 1) return 21;
	if (HMGetHelpMenu(&again, 0) || again != help) return 22;
	if (AppendMenuItemTextWithCFString(help, STR("Manual"), 0, 'manu', &index) || index != 1) return 23;
	if (GetIndMenuItemWithCommandID(0, 'manu', 1, &found, &index) || found != help) return 24;

	DeleteMenuItem(edit, 1);
	if (GetIndMenuItemWithCommandID(0, 'undo', 1, &found, &index) == 0) return 25;
	SetMenuBar(0);
	return 0;
}
