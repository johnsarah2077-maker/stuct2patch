//  DylibStore.h - dylibs the user imported (Documents/Dylibs) and the per-app selection.
#import <Foundation/Foundation.h>

NSArray<NSString *> *dylib_list(void);                  // file names in Documents/Dylibs, sorted
NSString *dylib_dir(void);
// 0 = arm64, 1 = arm64e, -1 = not a Mach-O dylib / unreadable
int dylib_arch(NSString *name);
BOOL dylib_import(NSURL *url, NSError **error);         // copies into Documents/Dylibs (same name replaces)
void dylib_delete(NSString *name);
NSArray<NSString *> *dylib_selected(NSString *bundle);  // names chosen for that app
void dylib_set_selected(NSString *bundle, NSArray<NSString *> *names);
