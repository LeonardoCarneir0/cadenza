#import "TPPlayerCore.h"
#include <stdlib.h>
#include <dlfcn.h>
#import "TPTags.h"

// On iOS 7+ (both 32-bit like iPhone 5/5c and 64-bit), the C AudioSession API is only a deprecated shim over
// AVAudioSession. Talk to AVAudioSession directly through the runtime: no AVFoundation link, nothing needed on iOS 4-6.
@protocol TPAVAudioSession <NSObject>
- (BOOL)setCategory:(NSString *)category error:(NSError **)outError;
- (BOOL)setActive:(BOOL)active error:(NSError **)outError;
@end

static id<TPAVAudioSession> TPAVSession(void) {
    static id<TPAVAudioSession> session = nil;
    static BOOL tried = NO;
    if (!tried) {
        tried = YES;
        if (kCFCoreFoundationVersionNumber >= 847.20) {     // iOS 7.0+
            dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
            Class c = NSClassFromString(@"AVAudioSession");
            if (c && [c respondsToSelector:@selector(sharedInstance)]) session = [c performSelector:@selector(sharedInstance)];
        }
    }
    return session;
}

static void TPCoreInterruptionListener(void *ud, UInt32 state) {
    TPPlayerCore *c = (TPPlayerCore *)ud;
    SEL s = (state == kAudioSessionBeginInterruption) ? @selector(beginInterruption) : @selector(endInterruption);
    [c performSelectorOnMainThread:s withObject:nil waitUntilDone:NO];
}

static void TPCoreRouteListener(void *ud, AudioSessionPropertyID inID, UInt32 inDataSize, const void *inData) {
    if (inID != kAudioSessionProperty_AudioRouteChange || inData == NULL) return;
    CFDictionaryRef d = (CFDictionaryRef)inData;
    CFNumberRef reasonRef = (CFNumberRef)CFDictionaryGetValue(d, CFSTR(kAudioSession_AudioRouteChangeKey_Reason));
    SInt32 reason = 0;
    if (reasonRef) CFNumberGetValue(reasonRef, kCFNumberSInt32Type, &reason);
    if (reason == kAudioSessionRouteChangeReason_OldDeviceUnavailable)
        [(TPPlayerCore *)ud performSelectorOnMainThread:@selector(pause) withObject:nil waitUntilDone:NO];
}

@interface TPPlayerCore ()
- (void)rebuildOrderKeepingQueueIndex:(int)qi;
- (void)loadCurrentAndPlay:(BOOL)play;
- (void)engineFinished;
- (void)engineAdvanced;
- (void)updateGapless;
- (void)beginInterruption;
- (void)endInterruption;
@end

@implementation TPPlayerCore
@synthesize delegate;

- (id)init {
    if ((self = [super init])) {
        queue = [[NSMutableArray alloc] init];
        order = [[NSMutableArray alloc] init];
        orderPos = -1;
        AudioSessionInitialize(NULL, NULL, TPCoreInterruptionListener, self);
        UInt32 cat = kAudioSessionCategory_MediaPlayback;
        AudioSessionSetProperty(kAudioSessionProperty_AudioCategory, sizeof(cat), &cat);
        AudioSessionAddPropertyListener(kAudioSessionProperty_AudioRouteChange, TPCoreRouteListener, self);
        [TPAVSession() setCategory:@"AVAudioSessionCategoryPlayback" error:NULL];
    }
    return self;
}

#pragma mark - notifications

- (void)changed { [delegate coreDidChange]; }

- (void)bumpTrack { trackRev++; [self changed]; }
- (void)bumpState { stateRev++; [self changed]; }
- (void)bumpQueue { queueRev++; [self changed]; }

#pragma mark - state

- (int)currentQueueIndex {
    if (orderPos < 0 || orderPos >= (int)[order count]) return -1;
    return [[order objectAtIndex:orderPos] intValue];
}

- (NSString *)currentPath {
    int qi = [self currentQueueIndex];
    return (qi >= 0 && qi < (int)[queue count]) ? [queue objectAtIndex:qi] : nil;
}

- (NSDictionary *)state {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    BOOL playing = engine ? [engine isPlaying] : NO;
    [d setObject:[NSNumber numberWithBool:playing] forKey:@"playing"];
    [d setObject:[NSNumber numberWithDouble:engine ? [engine currentTime] : pendingSeek] forKey:@"time"];
    [d setObject:[NSNumber numberWithDouble:engine ? [engine duration] : 0] forKey:@"duration"];
    [d setObject:[NSNumber numberWithInt:[self currentQueueIndex]] forKey:@"qindex"];
    [d setObject:[NSNumber numberWithInt:(int)[queue count]] forKey:@"qcount"];
    [d setObject:[NSNumber numberWithInt:trackRev] forKey:@"trackRev"];
    [d setObject:[NSNumber numberWithInt:queueRev] forKey:@"queueRev"];
    [d setObject:[NSNumber numberWithInt:stateRev] forKey:@"stateRev"];
    [d setObject:[NSNumber numberWithBool:shuffle] forKey:@"shuffle"];
    [d setObject:[NSNumber numberWithInt:repeatMode] forKey:@"repeat"];
    NSString *p = [self currentPath];
    if (p) [d setObject:p forKey:@"path"];
    if (lastError) [d setObject:lastError forKey:@"error"];
    return d;
}

- (NSArray *)queuePaths { return [[queue copy] autorelease]; }

- (NSArray *)upcomingPaths {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = orderPos + 1; i < (int)[order count] && [out count] < 300; i++)
        [out addObject:[queue objectAtIndex:[[order objectAtIndex:i] intValue]]];
    return out;
}

#pragma mark - order

- (void)rebuildOrderKeepingQueueIndex:(int)qi {
    [order removeAllObjects];
    int n = (int)[queue count];
    if (n == 0) { orderPos = -1; return; }
    if (shuffle) {
        NSMutableArray *rest = [NSMutableArray arrayWithCapacity:n];
        for (int i = 0; i < n; i++) if (i != qi) [rest addObject:[NSNumber numberWithInt:i]];
        for (int i = (int)[rest count] - 1; i > 0; i--) {
            int j = (int)(arc4random() % (uint32_t)(i + 1));
            [rest exchangeObjectAtIndex:i withObjectAtIndex:j];
        }
        if (qi >= 0 && qi < n) [order addObject:[NSNumber numberWithInt:qi]];
        [order addObjectsFromArray:rest];
        orderPos = (qi >= 0 && qi < n) ? 0 : -1;
    } else {
        for (int i = 0; i < n; i++) [order addObject:[NSNumber numberWithInt:i]];
        orderPos = (qi >= 0 && qi < n) ? qi : -1;
    }
}

- (void)setShuffle:(BOOL)on {
    if (on == shuffle) return;
    shuffle = on;
    [self rebuildOrderKeepingQueueIndex:[self currentQueueIndex]];
    [self updateGapless];
    [self bumpQueue];
    [self bumpState];
}

- (void)setRepeat:(int)mode {
    repeatMode = mode < 0 || mode > 2 ? 0 : mode;
    [self updateGapless];
    [self bumpState];
}

#pragma mark - gapless

// The track to chain after the current one without a gap: only when an in-order run of the queue is playing
// (shuffle off, not repeating one track) and both tracks are Opus or both are FLAC. Anything else keeps the ordinary reload.
- (NSString *)gaplessCandidate {
    if (shuffle || repeatMode == TPRepeatOne) return nil;
    if (orderPos < 0 || orderPos + 1 >= (int)[order count]) return nil;
    int cur = [[order objectAtIndex:orderPos] intValue];
    int nxt = [[order objectAtIndex:orderPos + 1] intValue];
    if (nxt != cur + 1 || nxt >= (int)[queue count]) return nil;
    NSString *a = [queue objectAtIndex:cur], *b = [queue objectAtIndex:nxt];
    if (TPPathIsOpus(a) && TPPathIsOpus(b)) return b;
    if (TPPathIsFlac(a) && TPPathIsFlac(b)) return b;
    return nil;
}

// Keeps the engine's prepared "next track" in step with the play order.
- (void)updateGapless {
    if (!engine) return;
    NSString *want = [self gaplessCandidate];
    NSString *have = [engine nextPath];
    if (want == nil && have == nil) return;
    if (want && have && [want isEqualToString:have]) return;
    [engine cancelNext];
    if (want) [engine prepareNextPath:want];
}

// The engine just started playing the prepared track (no reload happened).
- (void)engineAdvanced {
    [self performSelector:@selector(advanceGapless) withObject:nil afterDelay:0];
}

- (void)advanceGapless {
    if (!engine) return;
    NSString *heard = [engine path];
    int np = orderPos + 1;
    BOOL match = NO;
    if (np < (int)[order count]) {
        int qi = [[order objectAtIndex:np] intValue];
        match = (qi < (int)[queue count] && [[queue objectAtIndex:qi] isEqualToString:heard]);
    }
    if (!match) {
        // The play order changed while the hand-over was in flight: find where the audio really is.
        np = -1;
        for (int i = 0; i < (int)[order count]; i++) {
            int qi = [[order objectAtIndex:i] intValue];
            if (qi < (int)[queue count] && [[queue objectAtIndex:qi] isEqualToString:heard]) { np = i; break; }
        }
        if (np < 0) { [self loadCurrentAndPlay:YES]; return; }
    }
    orderPos = np;
    consecutiveFailures = 0;
    [lastError release];
    lastError = nil;
    [self updateGapless];
    [self bumpTrack];
    [self bumpState];
}

#pragma mark - loading

- (void)activateSession {
    AudioSessionSetActive(true);
    [TPAVSession() setActive:YES error:NULL];
}

- (void)loadCurrentAndPlay:(BOOL)play {
    NSString *path = [self currentPath];
    if (!path) { [self bumpTrack]; return; }

    if (engine) {
        [engine setFinishTarget:nil action:NULL];
        [engine setAdvanceTarget:nil action:NULL];
        [engine stop];
        [engine release];
        engine = nil;
    }
    NSError *err = nil;
    id<TPAudioEngine> e = [TPNewEngineForPath(path) retain];
    if (![e loadPath:path error:&err]) {
        [e stop];
        [e release];
        consecutiveFailures++;
        [lastError release];
        lastError = [path copy];
        [self bumpTrack];
        if (consecutiveFailures < (int)[queue count] && play) {
            [self performSelector:@selector(next) withObject:nil afterDelay:0.05];
        } else {
            consecutiveFailures = 0;
            [self bumpState];
        }
        return;
    }
    consecutiveFailures = 0;
    [lastError release];
    lastError = nil;
    engine = e;
    [engine setFinishTarget:self action:@selector(engineFinished)];
    [engine setAdvanceTarget:self action:@selector(engineAdvanced)];
    if (pendingSeek > 0) {
        [engine setCurrentTime:pendingSeek];
        pendingSeek = 0;
    }
    if (play) {
        [self activateSession];
        [engine play];
    }
    [self updateGapless];
    [self bumpTrack];
    [self bumpState];
}

#pragma mark - control

- (void)setQueuePaths:(NSArray *)paths index:(int)index play:(BOOL)play time:(double)time shuffled:(BOOL)shuffled {
    if ([paths count] == 0) return;
    [queue setArray:paths];
    if (shuffled) {
        index = (int)(arc4random() % (uint32_t)[queue count]);
        shuffle = YES;
    }
    if (index < 0 || index >= (int)[queue count]) index = 0;
    pendingSeek = time;
    [self rebuildOrderKeepingQueueIndex:index];
    [self bumpQueue];
    [self loadCurrentAndPlay:play];
}

- (void)play {
    if (!engine) {
        if ([self currentPath]) [self loadCurrentAndPlay:YES];
        return;
    }
    [self activateSession];
    [engine play];
    [self bumpState];
}

- (void)pause {
    if (!engine) return;
    [engine pause];
    [self bumpState];
}

- (void)togglePlayPause {
    if (engine && [engine isPlaying]) [self pause]; else [self play];
}

- (void)advanceByUser:(BOOL)user {
    int n = (int)[order count];
    if (n == 0) return;
    if (repeatMode == TPRepeatOne && !user && engine) {
        [engine setCurrentTime:0];
        [engine play];
        [self bumpState];
        return;
    }
    int np = orderPos + 1;
    BOOL wrapped = NO;
    if (np >= n) {
        np = 0;
        wrapped = YES;
        if (shuffle) {
            [self rebuildOrderKeepingQueueIndex:-1];     // new shuffle round
            orderPos = 0;
            np = 0;
            [self bumpQueue];
        }
    }
    orderPos = np;
    BOOL keepPlaying = !(wrapped && !user && repeatMode == TPRepeatOff);
    [self loadCurrentAndPlay:keepPlaying];
}

// Called from inside the engine's callback chain: hop to the next run-loop pass.
- (void)engineFinished {
    [self performSelector:@selector(advanceAfterFinish) withObject:nil afterDelay:0];
}
- (void)advanceAfterFinish { [self advanceByUser:NO]; }

- (void)next { [self advanceByUser:YES]; }

- (void)previous {
    if (engine && [engine currentTime] > 3.0) {
        [engine setCurrentTime:0];
        [self bumpState];
        return;
    }
    if ([order count] == 0) return;
    int np = orderPos - 1;
    if (np < 0) np = (repeatMode == TPRepeatAll || shuffle) ? (int)[order count] - 1 : 0;
    orderPos = np;
    [self loadCurrentAndPlay:YES];
}

- (void)seekToTime:(double)t {
    if (!engine) { pendingSeek = t; return; }
    double d = [engine duration];
    if (t < 0) t = 0;
    if (d > 0 && t > d - 0.2) t = d - 0.2;
    [engine setCurrentTime:t];
    [self bumpState];
}

- (void)jumpToQueueIndex:(int)qi {
    for (int i = 0; i < (int)[order count]; i++) {
        if ([[order objectAtIndex:i] intValue] == qi) {
            orderPos = i;
            [self loadCurrentAndPlay:YES];
            return;
        }
    }
}

- (void)appendPath:(NSString *)p {
    if (!p) return;
    [queue addObject:p];
    [order addObject:[NSNumber numberWithInt:(int)[queue count] - 1]];
    if (orderPos < 0) { orderPos = 0; [self loadCurrentAndPlay:NO]; }
    [self updateGapless];
    [self bumpQueue];
}

- (void)insertNextPath:(NSString *)p {
    if (!p) return;
    if ([queue count] == 0) { [self appendPath:p]; return; }
    int at = [self currentQueueIndex] + 1;
    for (int i = 0; i < (int)[order count]; i++) {
        int v = [[order objectAtIndex:i] intValue];
        if (v >= at) [order replaceObjectAtIndex:i withObject:[NSNumber numberWithInt:v + 1]];
    }
    [queue insertObject:p atIndex:at];
    [order insertObject:[NSNumber numberWithInt:at] atIndex:orderPos + 1];
    [self updateGapless];
    [self bumpQueue];
}

#pragma mark - interruptions

- (void)beginInterruption {
    wasPlayingBeforeInterruption = engine ? [engine isPlaying] : NO;
    if (wasPlayingBeforeInterruption) [engine pause];
    [self bumpState];
}

- (void)endInterruption {
    [self activateSession];
    if (wasPlayingBeforeInterruption && engine) {
        [engine play];
        wasPlayingBeforeInterruption = NO;
    }
    [self bumpState];
}

#pragma mark - command dispatcher

- (NSDictionary *)handleCommand:(NSDictionary *)c {
    NSString *cmd = [c objectForKey:@"cmd"];
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    [r setObject:[NSNumber numberWithBool:YES] forKey:@"ok"];

    if ([cmd isEqualToString:@"setQueue"]) {
        NSNumber *sh = [c objectForKey:@"shuffle"];
        if (sh) shuffle = [sh boolValue];
        [self setQueuePaths:[c objectForKey:@"paths"]
                      index:[[c objectForKey:@"index"] intValue]
                       play:[[c objectForKey:@"play"] boolValue]
                       time:[[c objectForKey:@"time"] doubleValue]
                   shuffled:[[c objectForKey:@"shuffled"] boolValue]];
    } else if ([cmd isEqualToString:@"play"]) { [self play];
    } else if ([cmd isEqualToString:@"pause"]) { [self pause];
    } else if ([cmd isEqualToString:@"toggle"]) { [self togglePlayPause];
    } else if ([cmd isEqualToString:@"next"]) { [self next];
    } else if ([cmd isEqualToString:@"prev"]) { [self previous];
    } else if ([cmd isEqualToString:@"seek"]) { [self seekToTime:[[c objectForKey:@"time"] doubleValue]];
    } else if ([cmd isEqualToString:@"jump"]) { [self jumpToQueueIndex:[[c objectForKey:@"index"] intValue]];
    } else if ([cmd isEqualToString:@"append"]) { [self appendPath:[c objectForKey:@"path"]];
    } else if ([cmd isEqualToString:@"insertNext"]) { [self insertNextPath:[c objectForKey:@"path"]];
    } else if ([cmd isEqualToString:@"setShuffle"]) { [self setShuffle:[[c objectForKey:@"value"] boolValue]];
    } else if ([cmd isEqualToString:@"setRepeat"]) { [self setRepeat:[[c objectForKey:@"value"] intValue]];
    } else if ([cmd isEqualToString:@"setEQ"]) {
        // {on: bool, bands: 5|10, gains: [dB...]} -> the global equalizer the engines read (tp_eq.c)
        TPEQConfig cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.enabled = [[c objectForKey:@"on"] boolValue];
        cfg.bands = [[c objectForKey:@"bands"] intValue] == 10 ? 10 : 5;
        NSArray *g = [c objectForKey:@"gains"];
        for (int i = 0; i < cfg.bands && i < (int)[g count]; i++) cfg.gains[i] = [[g objectAtIndex:(NSUInteger)i] floatValue];
        TPEQSetConfig(&cfg);
    } else if ([cmd isEqualToString:@"queue"]) { [r setObject:[self queuePaths] forKey:@"paths"];
    } else if ([cmd isEqualToString:@"upcoming"]) { [r setObject:[self upcomingPaths] forKey:@"paths"];
    } else if ([cmd isEqualToString:@"stop"]) {
        [self pause];
    } else if (![cmd isEqualToString:@"state"] && ![cmd isEqualToString:@"ping"]) {
        [r setObject:[NSNumber numberWithBool:NO] forKey:@"ok"];
    }
    [r setObject:[self state] forKey:@"state"];
    return r;
}
@end
