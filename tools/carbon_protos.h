// Prototypes of Carbon functions that still ship in macOS's libraries but are
// no longer declared in the SDK headers (32-bit only APIs, removed headers).
// Read by tools/gen_api.py carbon and included by src/carbon_thunks.c.
#pragma once
#include <CoreServices/CoreServices.h>

extern OSErr FSFindFolder(FSVolumeRefNum vRefNum, OSType folderType, Boolean createFolder, FSRef *foundRef);

// Menu Manager: 64-bit HIToolbox still exports these and they work (Carbon
// menus there are kept beside the Cocoa menu bar), but the SDK declares them
// for 32-bit only now.
#include <Carbon/Carbon.h>
extern MenuRef AcquireRootMenu(void);
extern OSStatus CreateNewMenu(MenuID inMenuID, MenuAttributes inMenuAttributes, MenuRef *outMenuRef);
extern OSStatus SetMenuTitleWithCFString(MenuRef inMenu, CFStringRef inString);
extern OSStatus AppendMenuItemTextWithCFString(MenuRef inMenu, CFStringRef inString, MenuItemAttributes inAttributes,
	MenuCommand inCommandID, MenuItemIndex *outNewItem);
extern OSStatus InsertMenuItemTextWithCFString(MenuRef inMenu, CFStringRef inString, MenuItemIndex inAfterItem,
	MenuItemAttributes inAttributes, MenuCommand inCommandID);
extern OSStatus SetMenuItemTextWithCFString(MenuRef inMenu, MenuItemIndex inItem, CFStringRef inString);
extern OSStatus CopyMenuItemTextAsCFString(MenuRef inMenu, MenuItemIndex inItem, CFStringRef *outString);
extern void DeleteMenu(MenuID menuID);
extern void DeleteMenuItem(MenuRef theMenu, MenuItemIndex item);
extern OSStatus DeleteMenuItems(MenuRef inMenu, MenuItemIndex inFirstItem, ItemCount inNumItems);
extern void EnableMenuItem(MenuRef theMenu, MenuItemIndex item);
extern void DisableMenuItem(MenuRef theMenu, MenuItemIndex item);
extern Boolean IsMenuItemEnabled(MenuRef menu, MenuItemIndex item);
extern void DisableMenuCommand(MenuRef inMenu, MenuCommand inCommandID);
extern OSStatus GetIndMenuItemWithCommandID(MenuRef inMenu, MenuCommand inCommandID, UInt32 inItemIndex,
	MenuRef *outMenu, MenuItemIndex *outIndex);
extern OSErr GetMenuItemCommandID(MenuRef inMenu, MenuItemIndex inItem, MenuCommand *outCommandID);
extern OSStatus GetMenuItemHierarchicalMenu(MenuRef inMenu, MenuItemIndex inItem, MenuRef *outHierMenu);
extern OSStatus SetMenuItemHierarchicalMenu(MenuRef inMenu, MenuItemIndex inItem, MenuRef inHierMenu);
extern OSStatus GetMenuItemProperty(MenuRef menu, MenuItemIndex item, OSType propertyCreator, OSType propertyTag,
	ByteCount bufferSize, ByteCount *actualSize, void *propertyBuffer);
extern OSErr SetMenuItemCommandKey(MenuRef inMenu, MenuItemIndex inItem, Boolean inSetVirtualKey, UInt16 inKey);
extern OSErr SetMenuItemModifiers(MenuRef inMenu, MenuItemIndex inItem, UInt8 inModifiers);
extern void SetItemMark(MenuRef theMenu, MenuItemIndex item, CharParameter markChar);

// Carbon events, declared for 32-bit only now
extern OSStatus InstallStandardEventHandler(EventTargetRef inTarget);
// Carbon event loop (exported by 64-bit HIToolbox, declared 32-bit only)
extern void RunApplicationEventLoop(void);
extern void QuitApplicationEventLoop(void);
extern EventTargetRef GetWindowEventTarget(WindowRef inWindow);
extern EventTargetRef GetControlEventTarget(ControlRef inControl);
extern UInt32 GetDblTime(void);
extern UInt32 GetCaretTime(void);
