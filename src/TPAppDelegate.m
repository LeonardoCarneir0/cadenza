#import "TPAppDelegate.h"
#import "TPArtistImages.h"
#import "TPLyrics.h"
#import "TPRootController.h"
#import "TPLibrary.h"
#import "TPPlayer.h"
#import "TPArtwork.h"
#import "TPTheme.h"
#import "TPLockScreen.h"
#import "TPHistory.h"

@implementation TPAppDelegate

- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    app.statusBarStyle = [TPTheme statusBarStyle];
    [TPPlayer shared];                 // sets up the audio session
    [[TPHistory shared] start];         // what you play, for the Albums discovery shelves
    [TPLockScreen start];              // song / artist / cover + remote commands (iOS 5+), before viewDidAppear:

    window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    window.backgroundColor = [TPTheme background];
    root = [[TPRootController alloc] init];
    window.rootViewController = root;
    [window makeKeyAndVisible];

    [[TPLibrary shared] start];        // cached library first, then a background rescan
    return YES;
}

- (void)applicationWillResignActive:(UIApplication *)app {
    [[TPPlayer shared] saveState];
}

- (void)applicationDidEnterBackground:(UIApplication *)app {
    [[TPPlayer shared] saveState];
}

- (void)applicationWillTerminate:(UIApplication *)app {
    [[TPPlayer shared] saveState];
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)app {
    [[TPArtworkStore shared] purgeMemory];
    [[TPArtistImages shared] purgeMemory];
    [[TPLyricsStore shared] purgeMemory];
}

- (void)dealloc {
    [root release];
    [window release];
    [super dealloc];
}
@end
