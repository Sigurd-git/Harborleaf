#import <dispatch/dispatch.h>

extern void CloudMountSheruInstall(void);

__attribute__((constructor))
static void CloudMountSheruBootstrap(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CloudMountSheruInstall();
    });
}
