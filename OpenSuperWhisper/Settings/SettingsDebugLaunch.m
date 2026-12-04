// Debug builds only: `-LSDebugOpenSettings YES` opens Settings shortly after launch, so the sheet
// can be checked and screenshotted without clicking. Combine with `-LSDebugSettingsPane speechModel`
// and `-LSDebugModelsRoot <scratch folder>` (see SettingsView.swift and SpeechModelLibrary.swift).
// An Objective-C constructor because no Settings code runs at launch otherwise.

#if DEBUG
#import <AppKit/AppKit.h>

__attribute__((constructor))
static void LSInstallDebugOpenSettings(void) {
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        if (![[NSUserDefaults standardUserDefaults] boolForKey:@"LSDebugOpenSettings"]) {
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            // Same name as Notification.Name.openSettings.
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OpenSettings" object:nil];
        });
    }];
}
#endif
