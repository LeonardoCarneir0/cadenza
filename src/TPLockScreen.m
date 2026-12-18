#import "TPLockScreen.h"
#import "TPPlayer.h"
#import "TPArtwork.h"
#import "TPModels.h"
#import <UIKit/UIKit.h>
#include <dlfcn.h>

@protocol TPMPRemoteCommand <NSObject>
- (void)setEnabled:(BOOL)enabled;
- (void)addTarget:(id)target action:(SEL)action;
- (void)removeTarget:(id)target;
@end

@protocol TPMPChangePlaybackPositionCommandEvent <NSObject>
- (NSTimeInterval)positionTime;
@end

@protocol TPMPRemoteCommandCenter <NSObject>
- (id<TPMPRemoteCommand>)playCommand;
- (id<TPMPRemoteCommand>)pauseCommand;
- (id<TPMPRemoteCommand>)togglePlayPauseCommand;
- (id<TPMPRemoteCommand>)stopCommand;
- (id<TPMPRemoteCommand>)nextTrackCommand;
- (id<TPMPRemoteCommand>)previousTrackCommand;
@optional
- (id<TPMPRemoteCommand>)changePlaybackPositionCommand;
@end

static NSString *TPMPKey(void *handle, const char *symbol, NSString *fallback) {
    NSString **p = handle ? (NSString **)dlsym(handle, symbol) : NULL;
    return (p && *p) ? *p : fallback;
}

@implementation TPLockScreen

static TPLockScreen *sShared = nil;

+ (void)start {
    if (sShared) return;
    if ([[[UIDevice currentDevice] systemVersion] floatValue] < 5.0f) return;
    TPLockScreen *l = [[TPLockScreen alloc] init];
    if (!l->center) { [l release]; return; }
    sShared = l;
}

+ (BOOL)handlesRemoteCommands {
    return sShared && sShared->commandCenter != nil;
}

- (id)init {
    if ((self = [super init])) {
        void *h = dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
        Class c = NSClassFromString(@"MPNowPlayingInfoCenter");
        artworkClass = NSClassFromString(@"MPMediaItemArtwork");
        if (c && [c respondsToSelector:@selector(defaultCenter)]) center = [[c performSelector:@selector(defaultCenter)] retain];
        // the real constants if we can find them, their documented values otherwise
        kTitle = [TPMPKey(h, "MPMediaItemPropertyTitle", @"title") retain];
        kArtist = [TPMPKey(h, "MPMediaItemPropertyArtist", @"artist") retain];
        kAlbum = [TPMPKey(h, "MPMediaItemPropertyAlbumTitle", @"albumTitle") retain];
        kDuration = [TPMPKey(h, "MPMediaItemPropertyPlaybackDuration", @"playbackDuration") retain];
        kArtwork = [TPMPKey(h, "MPMediaItemPropertyArtwork", @"artwork") retain];
        kTrackNumber = [TPMPKey(h, "MPMediaItemPropertyAlbumTrackNumber", @"albumTrackNumber") retain];
        kElapsed = [TPMPKey(h, "MPNowPlayingInfoPropertyElapsedPlaybackTime", @"MPNowPlayingInfoPropertyElapsedPlaybackTime") retain];
        kRate = [TPMPKey(h, "MPNowPlayingInfoPropertyPlaybackRate", @"MPNowPlayingInfoPropertyPlaybackRate") retain];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(schedule) name:TPPlayerTrackChangedNotification object:nil];
        [nc addObserver:self selector:@selector(schedule) name:TPPlayerStateChangedNotification object:nil];
        [nc addObserver:self selector:@selector(artworkLoaded:) name:TPArtworkDidLoadNotification object:nil];
        [self setupRemoteCommands];
        [self schedule];
    }
    return self;
}

- (void)setupRemoteCommands {
    Class rcc = NSClassFromString(@"MPRemoteCommandCenter");
    if (!rcc || ![rcc respondsToSelector:@selector(sharedCommandCenter)]) return;
    id<TPMPRemoteCommandCenter> cc = [rcc performSelector:@selector(sharedCommandCenter)];
    if (!cc) return;
    commandCenter = [cc retain];

    id<TPMPRemoteCommand> cmds[] = {
        [cc playCommand], [cc pauseCommand], [cc togglePlayPauseCommand],
        [cc stopCommand], [cc nextTrackCommand], [cc previousTrackCommand]
    };
    SEL sels[] = {
        @selector(cmdPlay:), @selector(cmdPause:), @selector(cmdTogglePlayPause:),
        @selector(cmdStop:), @selector(cmdNext:), @selector(cmdPrevious:)
    };
    for (int i = 0; i < 6; i++) {
        if (cmds[i]) {
            [cmds[i] addTarget:self action:sels[i]];
            [cmds[i] setEnabled:YES];
        }
    }
    if ([cc respondsToSelector:@selector(changePlaybackPositionCommand)]) {
        id<TPMPRemoteCommand> seek = [cc changePlaybackPositionCommand];
        if (seek) {
            [seek addTarget:self action:@selector(cmdSeek:)];
            [seek setEnabled:YES];
        }
    }
}

- (NSInteger)cmdPlay:(id)event { [[TPPlayer shared] play]; return 0; }
- (NSInteger)cmdPause:(id)event { [[TPPlayer shared] pause]; return 0; }
- (NSInteger)cmdTogglePlayPause:(id)event { [[TPPlayer shared] togglePlayPause]; return 0; }
- (NSInteger)cmdStop:(id)event { [[TPPlayer shared] pause]; return 0; }
- (NSInteger)cmdNext:(id)event { [[TPPlayer shared] next]; return 0; }
- (NSInteger)cmdPrevious:(id)event { [[TPPlayer shared] previous]; return 0; }
- (NSInteger)cmdSeek:(id)event {
    if ([event respondsToSelector:@selector(positionTime)]) {
        [[TPPlayer shared] seekToTime:[(id<TPMPChangePlaybackPositionCommandEvent>)event positionTime]];
        [self schedule];
    }
    return 0;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    if (commandCenter) {
        id<TPMPRemoteCommandCenter> cc = commandCenter;
        [[cc playCommand] removeTarget:self];
        [[cc pauseCommand] removeTarget:self];
        [[cc togglePlayPauseCommand] removeTarget:self];
        [[cc stopCommand] removeTarget:self];
        [[cc nextTrackCommand] removeTarget:self];
        [[cc previousTrackCommand] removeTarget:self];
        if ([cc respondsToSelector:@selector(changePlaybackPositionCommand)])
            [[cc changePlaybackPositionCommand] removeTarget:self];
        [commandCenter release];
    }
    [center release];
    [kTitle release]; [kArtist release]; [kAlbum release]; [kDuration release];
    [kArtwork release]; [kElapsed release]; [kRate release]; [kTrackNumber release];
    [super dealloc];
}

// Several notifications usually arrive together (track + state + queue): publish once.
- (void)schedule {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(publish) object:nil];
    [self performSelector:@selector(publish) withObject:nil afterDelay:0.05];
}

- (void)artworkLoaded:(NSNotification *)n {
    TPTrack *t = [[TPPlayer shared] currentTrack];
    NSString *key = [[n userInfo] objectForKey:@"key"];
    if (t && t.albumRef && [key isEqualToString:t.albumRef.key]) [self schedule];
}

- (void)publish {
    TPPlayer *p = [TPPlayer shared];
    TPTrack *t = [p currentTrack];
    if (!t) {
        [center performSelector:@selector(setNowPlayingInfo:) withObject:nil];
        return;
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if ([t.title length]) [d setObject:t.title forKey:kTitle];
    if ([t.artist length]) [d setObject:t.artist forKey:kArtist];
    if ([t.album length]) [d setObject:t.album forKey:kAlbum];
    if (t.trackNumber > 0) [d setObject:[NSNumber numberWithInt:t.trackNumber] forKey:kTrackNumber];
    NSTimeInterval dur = [p duration];
    if (dur > 0) [d setObject:[NSNumber numberWithDouble:dur] forKey:kDuration];
    [d setObject:[NSNumber numberWithDouble:[p currentTime]] forKey:kElapsed];
    [d setObject:[NSNumber numberWithDouble:[p isPlaying] ? 1.0 : 0.0] forKey:kRate];
    if (artworkClass && t.albumRef) {
        UIImage *img = [[TPArtworkStore shared] largeForAlbum:t.albumRef];   // cached, or loads and notifies
        if (img) {
            id art = [(id)[artworkClass alloc] initWithImage:img];
            if (art) { [d setObject:art forKey:kArtwork]; [art release]; }
        }
    }
    [center performSelector:@selector(setNowPlayingInfo:) withObject:d];
}

@end
