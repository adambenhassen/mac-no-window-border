// wbounds: print "<wid> <x> <y> <w> <h>" for one window id, in CoreGraphics coordinates
// (origin at the top-left of the main display). tests/e2e.sh uses it to put a screencapture -R
// strip across a window's left edge; tests/winpixels reads the window itself by id, which needs no
// position, so this is only for region captures. `wbounds -p <pid>` prints the same line for the
// pid's first on-screen layer-0 window (tests/platform.sh finds Chess's window with it).
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "-p") == 0) {
        int want = atoi(argv[2]);
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
        for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
            CFDictionaryRef window = CFArrayGetValueAtIndex(list, i);
            int pid = 0, layer = -1;
            unsigned int wid = 0;
            CFNumberGetValue(CFDictionaryGetValue(window, kCGWindowOwnerPID), kCFNumberIntType, &pid);
            CFNumberGetValue(CFDictionaryGetValue(window, kCGWindowLayer), kCFNumberIntType, &layer);
            CFNumberGetValue(CFDictionaryGetValue(window, kCGWindowNumber), kCFNumberIntType, &wid);
            CGRect b;
            if (pid != want || layer != 0 ||
                !CGRectMakeWithDictionaryRepresentation(CFDictionaryGetValue(window, kCGWindowBounds), &b)) continue;
            printf("%u %.0f %.0f %.0f %.0f\n", wid, b.origin.x, b.origin.y, b.size.width, b.size.height);
            return 0;
        }
        fprintf(stderr, "wbounds: no window for pid %d\n", want);
        return 1;
    }
    if (argc != 2) {
        fprintf(stderr, "usage: wbounds <wid> | wbounds -p <pid>\n");
        return 2;
    }
    unsigned int want = (unsigned int)atoi(argv[1]);
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        CFDictionaryRef window = CFArrayGetValueAtIndex(list, i);
        CFNumberRef number = CFDictionaryGetValue(window, kCGWindowNumber);
        unsigned int wid = 0;
        if (!number || !CFNumberGetValue(number, kCFNumberIntType, &wid) || wid != want) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation(CFDictionaryGetValue(window, kCGWindowBounds), &bounds)) {
            fprintf(stderr, "wbounds: %u has no bounds\n", want);
            return 1;
        }
        printf("%u %.0f %.0f %.0f %.0f\n", want, bounds.origin.x, bounds.origin.y,
               bounds.size.width, bounds.size.height);
        return 0;
    }
    fprintf(stderr, "wbounds: no window %u\n", want);
    return 1;
}
