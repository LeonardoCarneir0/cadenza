#import <Foundation/Foundation.h>

// Publishes the current song (title, artist, album, cover, position) to the lock screen and the
// multitasking bar via MPNowPlayingInfoCenter. That API exists on iOS 5+ only, so MediaPlayer.framework is
// loaded at run time (dlopen) and nothing happens on iOS 4 (iPod touch 2G keeps its own, simpler path).
@interface TPLockScreen : NSObject {
    id center;                       // MPNowPlayingInfoCenter, or nil
    id commandCenter;                // MPRemoteCommandCenter (iOS 7.1+), or nil
    Class artworkClass;              // MPMediaItemArtwork
    NSString *kTitle, *kArtist, *kAlbum, *kDuration, *kArtwork, *kElapsed, *kRate, *kTrackNumber;
}
+ (void)start;
+ (BOOL)handlesRemoteCommands;
@end
