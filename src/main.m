#import <UIKit/UIKit.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

#import "AppDelegate.h"
#import "UpdateController.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc >= 3 && strcmp(argv[1], "--root-action") == 0) {
            setuid(0);
            setgid(0);

            NSMutableString *log = [NSMutableString string];
            int rc = 1;
            if (strcmp(argv[2], "disable") == 0) {
                rc = [UpdateController executeDisableUpdates:log];
            } else if (strcmp(argv[2], "restore") == 0) {
                rc = [UpdateController executeRestoreUpdates:log];
            } else if (strcmp(argv[2], "clear-cache") == 0) {
                rc = [UpdateController executeClearUpdateInfo:log];
            } else {
                [log appendFormat:@"[ERR] Unknown action: %s\n", argv[2]];
                rc = 2;
            }

            if (log.length > 0) {
                fprintf(stdout, "%s", log.UTF8String);
                fflush(stdout);
            }
            return rc;
        }

        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
