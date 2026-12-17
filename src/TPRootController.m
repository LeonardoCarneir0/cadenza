#import "TPRootController.h"
#import "TPLockScreen.h"
#import "TPControllers.h"
#import "TPPlayer.h"
#import "TPTheme.h"
#import "TPLibrary.h"
#import "TPArtwork.h"
#import "TPArtistImages.h"
#import <QuartzCore/QuartzCore.h>

#if __IPHONE_OS_VERSION_MAX_ALLOWED < 50000
@interface UIViewController (TPLayoutHook)          // iOS 5+; the 4.3 SDK does not know it (UIKit never calls it on iOS 4)
- (void)viewDidLayoutSubviews;
@end
#endif

#if __IPHONE_OS_VERSION_MAX_ALLOWED < 110000
@interface UIViewController (TPSafeAreaHook)        // iOS 11+; only ever called there
- (void)viewSafeAreaInsetsDidChange;
@end
#endif

static const CGFloat kTabH = 49;
static const CGFloat kMiniH = 58;

@implementation TPRootController

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [miniTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [tabControllers release];
    [nowPlaying release];
    [super dealloc];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationPortrait;
}

- (UIStatusBarStyle)preferredStatusBarStyle { return [TPTheme statusBarStyle]; }     // iOS 7+

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    self.view = v;
    [v release];
    [self buildInterface];
}

// Everything that has a theme colour: built once at launch and again (from scratch) when the theme is switched.
// Nothing is re-coloured in place, so normal use pays nothing for theming.
- (void)buildInterface {
    UIView *v = self.view;
    v.backgroundColor = [TPTheme background];
    // On iOS 7+ UIKit lets the root view run under the status bar (and, on iPhones with a notch or Dynamic Island, under
    // that too, plus the home indicator at the bottom). Everything of ours lives in `content`, which is moved clear of the
    // top; the tab bar grows downwards under the home indicator (see updateInsets).
    [self measureInsetsTop:&topInset bottom:&bottomInset];
    content = [[UIView alloc] initWithFrame:CGRectMake(0, topInset, v.bounds.size.width, v.bounds.size.height - topInset)];
    content.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [v addSubview:content];
    [content release];
    v = content;
    CGFloat W = v.bounds.size.width, H = v.bounds.size.height;
    CGFloat tabH = kTabH + bottomInset;

    container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H - tabH)];
    container.backgroundColor = [TPTheme background];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [v addSubview:container];
    [container release];

    mini = [[TPMiniPlayer alloc] initWithFrame:CGRectMake(0, H - tabH - kMiniH, W, kMiniH)];
    mini.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    mini.hidden = YES;
    [mini setOpenTarget:self action:@selector(showNowPlaying)];
    [v addSubview:mini];
    [mini release];

    NSArray *titles = [NSArray arrayWithObjects:@"Albums", @"Artists", @"Songs", @"Settings", nil];
    NSArray *icons = [NSArray arrayWithObjects:
                      [NSNumber numberWithInt:TPIconTabAlbums],
                      [NSNumber numberWithInt:TPIconTabArtists],
                      [NSNumber numberWithInt:TPIconTabSongs],
                      [NSNumber numberWithInt:TPIconTabSettings], nil];
    tabBar = [[TPTabBar alloc] initWithFrame:CGRectMake(0, H - tabH, W, tabH) titles:titles icons:icons];
    tabBar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    tabBar.delegate = self;
    [v addSubview:tabBar];
    [tabBar release];

    // thin scan progress strip along the top edge, only while the library is being scanned
    scanBar = [[TPProgressBar alloc] initWithFrame:CGRectMake(0, 0, W, 3)];
    scanBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    scanBar.layer.cornerRadius = 0;
    scanBar.hidden = YES;
    [v addSubview:scanBar];
    [scanBar release];

    tabControllers = [[NSMutableArray alloc] initWithObjects:[NSNull null], [NSNull null], [NSNull null], [NSNull null], nil];
}

// How far the screen furniture covers the root view, in points.
//  top:    status bar, notch or Dynamic Island: 20 / 44 / 47 / 59 on iOS 7+ (the view is full screen there), 0 where UIKit
//          already puts the view below the bar (iOS 4 - 6) and while the view is not in a window yet.
//  bottom: home indicator (34 on iPhones without a Home button), else 0.
// Measured against where the view really sits in the window, so it is right whichever way UIKit lays the root view out;
// a taller bar (call in progress) is covered by the same code.
- (void)measureInsetsTop:(CGFloat *)top bottom:(CGFloat *)bottom {
    *top = 0; *bottom = 0;
    UIWindow *win = self.view.window;
    if (!win) return;
    UIApplication *app = [UIApplication sharedApplication];
    UIEdgeInsets safe = TPWindowSafeInsets(win);
    CGFloat bar = 0;
    if (!app.statusBarHidden) {
        CGRect sb = app.statusBarFrame;
        bar = sb.size.height < sb.size.width ? sb.size.height : sb.size.width;
    }
    if (safe.top > bar) bar = safe.top;
    CGRect r = [self.view convertRect:self.view.bounds toView:nil];
    CGFloat gap = win.bounds.size.height - CGRectGetMaxY(r);
    if (gap < 0) gap = 0;
    *top = bar > r.origin.y ? bar - r.origin.y : 0;
    *bottom = safe.bottom > gap ? safe.bottom - gap : 0;
}

- (TPNowPlayingController *)newNowPlaying {
    TPNowPlayingController *np = [[TPNowPlayingController alloc] init];
    np.delegate = self;
    np.sheetSize = content.bounds.size;
    np.bottomInset = bottomInset;
    return np;
}

- (void)updateInsets {
    CGFloat t, b;
    [self measureInsetsTop:&t bottom:&b];
    if (!content || (t == topInset && b == bottomInset)) return;
    topInset = t;
    bottomInset = b;
    CGRect bo = self.view.bounds;
    content.frame = CGRectMake(0, t, bo.size.width, bo.size.height - t);
    CGFloat W = content.bounds.size.width, H = content.bounds.size.height, tabH = kTabH + b;
    tabBar.frame = CGRectMake(0, H - tabH, W, tabH);
    mini.frame = CGRectMake(0, H - tabH - kMiniH, W, kMiniH);
    container.frame = CGRectMake(0, 0, W, H - tabH - (miniVisible ? kMiniH : 0));
    [tabBar setNeedsDisplay];
    if (nowPlaying && !nowPlayingVisible) {      // laid out for the old size: build it again when needed
        [nowPlaying.view removeFromSuperview];
        [nowPlaying release];
        nowPlaying = nil;
        if (miniVisible) [self performSelector:@selector(prepareNowPlaying) withObject:nil afterDelay:0.3];
    } else if (nowPlaying) {
        nowPlaying.view.frame = content.bounds;
    }
}

- (void)viewDidLayoutSubviews {          // iOS 5+; on iOS 4 the view is already below the bar
    [super viewDidLayoutSubviews];
    [self updateInsets];
}

- (void)viewSafeAreaInsetsDidChange {      // iOS 11+
    [super viewSafeAreaInsetsDidChange];
    [self updateInsets];
}

- (void)statusBarFrameChanged { [self.view setNeedsLayout]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(statusBarFrameChanged) name:UIApplicationDidChangeStatusBarFrameNotification object:nil];
    [nc addObserver:self selector:@selector(trackChanged) name:TPPlayerTrackChangedNotification object:nil];
    [nc addObserver:self selector:@selector(stateChanged) name:TPPlayerStateChangedNotification object:nil];
    [nc addObserver:self selector:@selector(scanProgress:) name:TPLibraryScanProgressNotification object:nil];
    [nc addObserver:self selector:@selector(themeChanged) name:TPThemeDidChangeNotification object:nil];
    [self showSavedTab];
}

// Open on Albums, or on Songs if the user was there last time.
- (void)showSavedTab {
    int last = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"TPLastTab"];
    if (last < 0 || last > 3) last = 0;
    [self selectTab:last];
    tabBar.selected = last;
    [self updateMiniVisibility];
}

#pragma mark - theme switch

- (void)themeChanged {
    UIView *v = self.view;
    // the old look, as a picture that fades out over the new one
    UIGraphicsBeginImageContextWithOptions(v.bounds.size, YES, 0);
    [v.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *old = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    // Settings -> Theme was open: open it again afterwards so the check mark is seen moving
    BOOL reopenPicker = NO;
    id cur = (selectedTab >= 0 && selectedTab < 4) ? [tabControllers objectAtIndex:selectedTab] : nil;
    if (selectedTab == 3 && [cur isKindOfClass:[UINavigationController class]])
        reopenPicker = [[(UINavigationController *)cur topViewController] isKindOfClass:[TPThemeController class]];

    [[TPArtworkStore shared] themeChanged];
    [[TPArtistImages shared] themeChanged];
    if (nowPlaying) {
        [nowPlaying.view removeFromSuperview];
        [nowPlaying didHide];
        [nowPlaying release];
        nowPlaying = nil;
    }
    nowPlayingVisible = NO;
    [miniTimer invalidate];
    miniTimer = nil;
    miniVisible = NO;

    for (UIView *sv in [[v.subviews copy] autorelease]) [sv removeFromSuperview];
    [tabControllers release];
    tabControllers = nil;
    content = nil; container = nil; mini = nil; tabBar = nil; scanBar = nil;

    v.window.backgroundColor = [TPTheme background];
    [[UIApplication sharedApplication] setStatusBarStyle:[TPTheme statusBarStyle]];
    [self buildInterface];
    [self showSavedTab];
    [self scanProgress:nil];
    [self stateChanged];
    if (reopenPicker) {
        UINavigationController *nav = (UINavigationController *)[self controllerForTab:3];
        TPThemeController *tc = [[TPThemeController alloc] initWithBackTitle:@"Settings"];
        [nav pushViewController:tc animated:NO];
        [tc release];
    }

    UIImageView *snap = [[UIImageView alloc] initWithImage:old];
    snap.frame = v.bounds;
    [v addSubview:snap];
    [UIView beginAnimations:@"themeFade" context:snap];
    [UIView setAnimationDuration:0.3];
    [UIView setAnimationDelegate:self];
    [UIView setAnimationDidStopSelector:@selector(themeFadeDone:finished:context:)];
    snap.alpha = 0;
    [UIView commitAnimations];
}

- (void)themeFadeDone:(NSString *)anim finished:(NSNumber *)f context:(void *)ctx {
    UIView *snap = (UIView *)ctx;
    [snap removeFromSuperview];
    [snap release];
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (![TPLockScreen handlesRemoteCommands]) {
        [[UIApplication sharedApplication] beginReceivingRemoteControlEvents];
        [self becomeFirstResponder];
    }
}

- (void)remoteControlReceivedWithEvent:(UIEvent *)event {
    if ([TPLockScreen handlesRemoteCommands]) return;
    [[TPPlayer shared] handleRemoteEvent:event];
}

#pragma mark - tabs

- (UIViewController *)controllerForTab:(int)i {
    id c = [tabControllers objectAtIndex:i];
    if (c != [NSNull null]) return c;
    UIViewController *root = nil;
    switch (i) {
        case 0: root = [[TPAlbumsController alloc] init]; break;
        case 1: root = [[TPArtistsController alloc] init]; break;
        case 2: root = [[TPSongsController alloc] init]; break;
        default: root = [[TPSettingsController alloc] init]; break;
    }
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    [root release];
    nav.navigationBarHidden = YES;
    nav.view.backgroundColor = [TPTheme background];
    [tabControllers replaceObjectAtIndex:i withObject:nav];
    [nav release];
    return nav;
}

- (void)selectTab:(int)i {
    UIViewController *vc = [self controllerForTab:i];
    UIViewController *old = (selectedTab >= 0 && selectedTab < 4) ? [tabControllers objectAtIndex:selectedTab] : nil;
    if ((id)old == [NSNull null]) old = nil;
    if (old && old != vc && [old isViewLoaded]) [old.view removeFromSuperview];
    vc.view.frame = container.bounds;
    vc.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if (vc.view.superview != container) {
        [vc viewWillAppear:NO];
        [container addSubview:vc.view];
        [vc viewDidAppear:NO];
    }
    selectedTab = i;
    [[NSUserDefaults standardUserDefaults] setInteger:i forKey:@"TPLastTab"];
}

- (void)tabBar:(TPTabBar *)bar didSelectIndex:(int)index {
    if (index == selectedTab) {
        // tapping the active tab pops to its root
        UINavigationController *nav = (UINavigationController *)[self controllerForTab:index];
        [nav popToRootViewControllerAnimated:YES];
        return;
    }
    [self selectTab:index];
}

#pragma mark - mini player

- (void)updateMiniVisibility {
    BOOL want = ([[TPPlayer shared] currentTrack] != nil);
    if (want == miniVisible) return;
    miniVisible = want;
    if (want && !nowPlaying) [self performSelector:@selector(prepareNowPlaying) withObject:nil afterDelay:0.8];
    CGFloat W = content.bounds.size.width, H = content.bounds.size.height;
    mini.hidden = !want;
    container.frame = CGRectMake(0, 0, W, H - kTabH - bottomInset - (want ? kMiniH : 0));
}

- (void)trackChanged {
    [self updateMiniVisibility];
    [mini refresh];
}

- (void)stateChanged {
    [mini refresh];
    BOOL playing = [[TPPlayer shared] isPlaying];
    if (playing && !miniTimer && !nowPlayingVisible) {
        miniTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(miniTick) userInfo:nil repeats:YES];
    } else if (!playing && miniTimer) {
        [miniTimer invalidate];
        miniTimer = nil;
    }
}

- (void)miniTick { [mini updateProgress]; }

- (void)scanProgress:(NSNotification *)n {
    TPLibrary *lib = [TPLibrary shared];
    BOOL show = lib.scanning && lib.scanTotal > 0;
    scanBar.hidden = !show;
    if (show) {
        scanBar.progress = (float)lib.scanCount / (float)lib.scanTotal;
    }
}

#pragma mark - now playing sheet

- (void)showNowPlaying {
    if (nowPlayingVisible || ![[TPPlayer shared] currentTrack]) return;
    if (!nowPlaying) {
        nowPlaying = [self newNowPlaying];
    }
    nowPlayingVisible = YES;
    UIView *v = nowPlaying.view;
    CGRect b = content.bounds;
    // Parked with 1 pt showing, not fully off screen: the cached bitmaps below are only built for layers that are on
    // screen, and building them is what made the first frames of the slide stutter. Do it now, then slide.
    v.frame = CGRectMake(0, b.size.height - 1, b.size.width, b.size.height);
    [content addSubview:v];
    [nowPlaying willShow];
    [miniTimer invalidate];
    miniTimer = nil;
    [self setSlideRasterized:YES];
    // common modes: while a list is still coasting the run loop is in tracking mode, where an ordinary timer waits
    [self performSelector:@selector(startShowSlide) withObject:nil afterDelay:0.07
                  inModes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
}

- (void)startShowSlide {
    if (!nowPlayingVisible) return;
    CGRect b = content.bounds;
    [UIView beginAnimations:@"np" context:NULL];
    [UIView setAnimationDuration:0.32];
    [UIView setAnimationCurve:UIViewAnimationCurveEaseOut];
    [UIView setAnimationDelegate:self];
    [UIView setAnimationDidStopSelector:@selector(showFinished:finished:context:)];
    nowPlaying.view.frame = b;
    [UIView commitAnimations];
}

// While the sheet slides, the page under it and the sheet itself are each drawn as ONE cached bitmap instead of a tree of
// dozens of layers (rows, tiles, labels, buttons) that the iPod touch 2G's GPU would have to blend again every frame.
// Switched off again at the end, so nothing stays cached.
- (void)setSlideRasterized:(BOOL)on {
    CGFloat sc = [[UIScreen mainScreen] scale];
    UIView *list[4] = { container, mini, tabBar, nowPlaying ? nowPlaying.view : nil };
    for (int i = 0; i < 4; i++) {
        if (!list[i]) continue;
        list[i].layer.rasterizationScale = sc;
        list[i].layer.shouldRasterize = on;
    }
}

- (void)showFinished:(NSString *)anim finished:(NSNumber *)f context:(void *)ctx {
    if (!nowPlayingVisible) return;        // dismissed again mid-slide: the hide animation looks after everything
    [self setSlideRasterized:NO];
    [nowPlaying beginUpdates];
}

// Built ahead of time (a moment after the mini player first appears) so the first press does not also pay for creating
// the whole view.
- (void)prepareNowPlaying {
    if (nowPlaying || ![[TPPlayer shared] currentTrack]) return;
    nowPlaying = [self newNowPlaying];
    [nowPlaying view];
}

- (void)hideNowPlaying {
    if (!nowPlayingVisible) return;
    nowPlayingVisible = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(startShowSlide) object:nil];
    CGRect b = content.bounds;
    [nowPlaying didHide];                  // stop the scrubber timer before sliding
    [self setSlideRasterized:YES];
    [UIView beginAnimations:@"npHide" context:NULL];
    [UIView setAnimationDuration:0.28];
    [UIView setAnimationCurve:UIViewAnimationCurveEaseIn];
    [UIView setAnimationDelegate:self];
    [UIView setAnimationDidStopSelector:@selector(hideFinished:finished:context:)];
    nowPlaying.view.frame = CGRectMake(0, b.size.height, b.size.width, b.size.height);
    [UIView commitAnimations];
}

- (void)hideFinished:(NSString *)anim finished:(NSNumber *)f context:(void *)ctx {
    if (nowPlayingVisible) return;       // reopened mid-animation
    [self setSlideRasterized:NO];
    [nowPlaying.view removeFromSuperview];
    [nowPlaying didHide];
    [self stateChanged];                 // restart the mini timer if still playing
    [mini refresh];
}

- (void)nowPlayingRequestsDismiss { [self hideNowPlaying]; }

// Cover / artist tapped on the Now Playing sheet: slide it away and open the page on the matching tab, so Back goes to
// that tab's list.
- (void)openOnTab:(int)tab viewController:(UIViewController *)vc {
    [self hideNowPlaying];
    [self selectTab:tab];
    tabBar.selected = tab;
    UINavigationController *nav = (UINavigationController *)[self controllerForTab:tab];
    [nav popToRootViewControllerAnimated:NO];
    [nav pushViewController:vc animated:NO];
}

- (void)nowPlayingRequestsAlbum:(TPAlbum *)album {
    if (!album) return;
    TPAlbumDetailController *vc = [[TPAlbumDetailController alloc] initWithAlbum:album backTitle:@"Albums"];
    [self openOnTab:0 viewController:vc];
    [vc release];
}

- (void)nowPlayingRequestsArtistNamed:(NSString *)name {
    TPArtist *found = nil;
    for (TPArtist *a in [TPLibrary shared].artists)
        if ([a.name caseInsensitiveCompare:name] == NSOrderedSame) { found = a; break; }
    if (!found) return;
    TPArtistDetailController *vc = [[TPArtistDetailController alloc] initWithArtist:found backTitle:@"Artists"];
    [self openOnTab:1 viewController:vc];
    [vc release];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
}
@end
