#import "TPEngines.h"
#import "TPTags.h"
#include "tp_opusfile.h"
#include "tp_flac.h"
#include "opus.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

// kSwapFrames: once the current track is fully decoded, the decoder moves on to the prepared one when no more than this
// much of the old track is left in the ring (+ up to kNumBufs buffers inside the AudioQueue), so the first frames of
// the new track are always decoded well before they are needed.
enum { kBufFrames = 2048, kNumBufs = 4, kReadFrames = 4096, kSwapFrames = 8192 };

static void TPQueueCallback(void *ud, AudioQueueRef q, AudioQueueBufferRef buf);

#pragma mark - PCM engine

@interface TPPCMEngine ()
- (void)queueBufferDone:(AudioQueueBufferRef)buf;
- (void)decodeMain;
@end

static void TPQueueCallback(void *ud, AudioQueueRef q, AudioQueueBufferRef buf) {
    [(TPPCMEngine *)ud queueBufferDone:buf];
}

@implementation TPPCMEngine

- (id)initWithSource:(id<TPPCMSource>)src {
    if ((self = [super init])) {
        source = [(id)src retain];
        pthread_mutex_init(&mu, NULL);
        pthread_cond_init(&cv, NULL);
        pthread_cond_init(&doneCV, NULL);
        TPEQFilterInit(&eq);
    }
    return self;
}

- (void)dealloc {
    [(id)source release];
    [(id)nextSource release];
    [curPath release]; [nextPathStr release]; [swapPath release];
    free(ring);
    TPEQFilterFree(&eq);
    pthread_mutex_destroy(&mu);
    pthread_cond_destroy(&cv);
    pthread_cond_destroy(&doneCV);
    [super dealloc];
}

- (BOOL)loadPath:(NSString *)path error:(NSError **)err {
    if (![source openPath:path]) {
        if (err) *err = [NSError errorWithDomain:@"TPEngine" code:1 userInfo:nil];
        return NO;
    }
    channels = [source channels];
    rate = [source sampleRate];
    totalFrames = [source totalFrames];
    if (channels < 1 || channels > 2 || rate < 8000) {
        if (err) *err = [NSError errorWithDomain:@"TPEngine" code:2 userInfo:nil];
        return NO;
    }
    sourceClass = [(id)source class];
    gaplessOK = [source respondsToSelector:@selector(supportsGapless)] && [(id)source supportsGapless];
    curPath = [path copy];
    ringCap = (int)rate;                               // one second of audio
    ring = (int16_t *)malloc((size_t)ringCap * channels * sizeof(int16_t));
    if (!ring) return NO;
    loaded = YES;
    threadRunning = YES;
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(decodeMain) object:nil];
    [t setStackSize:512 * 1024];
    [t start];
    [t release];
    return YES;
}

#pragma mark decode thread

- (void)decodeMain {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [NSThread setThreadPriority:0.75];
    int16_t *tmp = (int16_t *)malloc((size_t)kReadFrames * channels * sizeof(int16_t));

    for (;;) {
        int gen;
        long long target = 0;
        BOOL doSeek = NO;

        id<TPPCMSource> retired = nil;
        pthread_mutex_lock(&mu);
        for (;;) {
            if (quit) break;
            if (seekPending) break;
            if (decEOF) {
                if (nextSource && !gaplessLive && ringCount <= kSwapFrames) break;     // time to chain the next track
            } else if (ringCap - ringCount >= kReadFrames) {
                break;
            }
            pthread_cond_wait(&cv, &mu);
        }
        if (quit) { pthread_mutex_unlock(&mu); break; }
        if (seekPending) {
            seekPending = NO;
            decEOF = NO;
            target = seekTarget;
            doSeek = YES;
        } else if (decEOF && nextSource && !gaplessLive) {
            // Gapless: continue decoding the prepared track into the same ring. What is still in the ring (and in the
            // AudioQueue) belongs to the old track; fillAndEnqueue: never mixes the two in one buffer.
            retired = source;
            source = nextSource;
            nextSource = nil;
            [swapPath release];
            swapPath = nextPathStr;
            nextPathStr = nil;
            swapTotal = [source totalFrames];
            gaplessLive = YES;
            bndInRing = ringCount;
            bndAbsSet = (ringCount == 0);
            if (bndAbsSet) bndAbs = consumed;
            decEOF = NO;
        }
        gen = seekGen;
        pthread_mutex_unlock(&mu);

        if (retired) {
            [(id)retired release];
            continue;
        }

        if (doSeek) {
            [source seekToFrame:target];
            continue;
        }

        int n = [source readFrames:tmp max:kReadFrames];
        if (n <= 0) {
            pthread_mutex_lock(&mu);
            decEOF = YES;
            pthread_mutex_unlock(&mu);
            continue;
        }
        pthread_mutex_lock(&mu);
        if (gen == seekGen && !quit) {
            int first = ringCap - ringWr;
            if (first > n) first = n;
            memcpy(ring + (size_t)ringWr * channels, tmp, (size_t)first * channels * sizeof(int16_t));
            if (n > first)
                memcpy(ring, tmp + (size_t)first * channels, (size_t)(n - first) * channels * sizeof(int16_t));
            ringWr = (ringWr + n) % ringCap;
            ringCount += n;
        }
        pthread_mutex_unlock(&mu);
    }

    free(tmp);
    pthread_mutex_lock(&mu);
    threadRunning = NO;
    pthread_cond_broadcast(&doneCV);
    pthread_mutex_unlock(&mu);
    [pool drain];
}

#pragma mark audio queue

// `mu` must be held.
- (BOOL)fillAndEnqueue:(AudioQueueBufferRef)buf {
    int bpf = channels * (int)sizeof(int16_t);
    int avail = ringCount;
    if (gaplessLive && !bndAbsSet) {
        if (bndInRing <= 0) { bndAbs = consumed; bndAbsSet = YES; }    // nothing of the old track is left to hand out
        else if (avail > bndInRing) avail = bndInRing;                  // a buffer never straddles the boundary
    }
    int n = avail < kBufFrames ? avail : kBufFrames;
    int16_t *dst = (int16_t *)buf->mAudioData;
    int bytes;
    int real = n;
    if (n > 0) {
        int first = ringCap - ringRd;
        if (first > n) first = n;
        memcpy(dst, ring + (size_t)ringRd * channels, (size_t)first * bpf);
        if (n > first) memcpy(dst + (size_t)first * channels, ring, (size_t)(n - first) * bpf);
        TPEQProcess(&eq, dst, n, channels, (int)rate);        // no-op unless the equalizer is on and not flat
        ringRd = (ringRd + n) % ringCap;
        ringCount -= n;
        consumed += n;
        queued += n;
        bytes = n * bpf;
        if (gaplessLive && !bndAbsSet) {
            bndInRing -= n;
            if (bndInRing <= 0) { bndAbs = consumed; bndAbsSet = YES; }
        }
        pthread_cond_signal(&cv);
    } else if (!decEOF || nextSource) {
        bytes = 1024 * bpf;                     // underrun: short gap of silence
        memset(dst, 0, (size_t)bytes);
        real = 0;
    } else {
        return NO;
    }
    buf->mAudioDataByteSize = (UInt32)bytes;
    buf->mUserData = (void *)(intptr_t)real;
    if (AudioQueueEnqueueBuffer(queue, buf, 0, NULL) != noErr) {
        queued -= real;
        return NO;
    }
    outstanding++;
    return YES;
}

- (void)queueBufferDone:(AudioQueueBufferRef)buf {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    BOOL finished = NO, advanced = NO;
    pthread_mutex_lock(&mu);
    queued -= (int)(intptr_t)buf->mUserData;
    outstanding--;
    if (!quit && queue) {
        // Everything of the old track has now been played: the prepared track is what the listener hears.
        if (gaplessLive && bndAbsSet && consumed - queued >= bndAbs) {
            trackBase = bndAbs;
            totalFrames = swapTotal;
            [curPath release];
            curPath = swapPath;
            swapPath = nil;
            gaplessLive = NO;
            bndAbsSet = NO;
            advanced = YES;
            pthread_cond_broadcast(&cv);                // the decoder may chain yet another track now
        }
        [self fillAndEnqueue:buf];
        if (decEOF && !nextSource && ringCount == 0 && outstanding == 0 && !finishSent && !seekPending) {
            finishSent = YES;
            userPlaying = NO;
            finished = YES;
        }
    }
    pthread_mutex_unlock(&mu);
    if (advanced) [self performSelectorOnMainThread:@selector(signalAdvanced) withObject:nil waitUntilDone:NO];
    if (finished) [self performSelectorOnMainThread:@selector(signalFinished) withObject:nil waitUntilDone:NO];
    [pool drain];
}

- (void)signalAdvanced {
    if (!quit && advanceTarget && advanceAction) [advanceTarget performSelector:advanceAction];
}

- (void)signalFinished {
    if (!quit && finishTarget && finishAction) [finishTarget performSelector:finishAction];
}

- (void)startQueue {
    if (queue || !loaded) return;
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mChannelsPerFrame = (UInt32)channels;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = (UInt32)channels * 2;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = fmt.mBytesPerFrame;
    AudioQueueRef q = NULL;
    if (AudioQueueNewOutput(&fmt, TPQueueCallback, self, NULL, NULL, 0, &q) != noErr || !q) return;
    pthread_mutex_lock(&mu);
    queue = q;
    outstanding = 0;
    queued = 0;
    for (int i = 0; i < kNumBufs; i++) {
        if (AudioQueueAllocateBuffer(q, kBufFrames * fmt.mBytesPerFrame, &bufs[i]) != noErr) { bufs[i] = NULL; continue; }
        [self fillAndEnqueue:bufs[i]];
    }
    pthread_mutex_unlock(&mu);
    AudioQueueStart(q, NULL);
}

- (void)destroyQueue {
    AudioQueueRef q;
    pthread_mutex_lock(&mu);
    q = queue;
    queue = NULL;
    pthread_mutex_unlock(&mu);
    if (q) {
        AudioQueueStop(q, true);
        AudioQueueDispose(q, true);
    }
}

#pragma mark TPAudioEngine

- (void)play {
    if (!loaded) return;
    userPlaying = YES;
    finishSent = NO;
    if (!queue) [self startQueue];
    else AudioQueueStart(queue, NULL);
}

- (void)pause {
    userPlaying = NO;
    if (queue) AudioQueuePause(queue);
}

- (void)stop {
    userPlaying = NO;
    [self destroyQueue];
    if (!threadRunning) return;
    pthread_mutex_lock(&mu);
    quit = YES;
    pthread_cond_broadcast(&cv);
    while (threadRunning) pthread_cond_wait(&doneCV, &mu);
    pthread_mutex_unlock(&mu);
}

- (BOOL)isPlaying { return userPlaying; }

- (NSTimeInterval)currentTime {
    pthread_mutex_lock(&mu);
    long long f = consumed - queued - trackBase;
    pthread_mutex_unlock(&mu);
    if (f < 0) f = 0;
    return rate > 0 ? (NSTimeInterval)f / rate : 0;
}

- (NSTimeInterval)duration {
    pthread_mutex_lock(&mu);
    long long tf = totalFrames;
    pthread_mutex_unlock(&mu);
    return (tf > 0 && rate > 0) ? (NSTimeInterval)tf / rate : 0;
}

- (void)setCurrentTime:(NSTimeInterval)t {
    if (!loaded) return;
    pthread_mutex_lock(&mu);
    BOOL handingOver = gaplessLive;
    long long tf = totalFrames;
    pthread_mutex_unlock(&mu);
    if (handingOver) return;       // the decoder is already in the next track and the old one has a fraction of a second left
    BOOL was = userPlaying;
    [self destroyQueue];
    long long target = (long long)(t * rate);
    if (target < 0) target = 0;
    if (tf > 0 && target > tf) target = tf;
    pthread_mutex_lock(&mu);
    ringRd = ringWr = ringCount = 0;
    TPEQFilterReset(&eq);                        // no filter memory from the old position
    outstanding = 0;
    queued = 0;
    consumed = target;
    trackBase = 0;
    seekTarget = target;
    seekPending = YES;
    seekGen++;
    decEOF = NO;
    finishSent = NO;
    pthread_cond_broadcast(&cv);
    pthread_mutex_unlock(&mu);
    if (was) [self startQueue];
}

- (void)setFinishTarget:(id)target action:(SEL)action {
    finishTarget = target;
    finishAction = action;
}

- (void)setAdvanceTarget:(id)target action:(SEL)action {
    advanceTarget = target;
    advanceAction = action;
}

#pragma mark gapless

- (BOOL)prepareNextPath:(NSString *)path {
    if (!loaded || !gaplessOK || !path) return NO;
    pthread_mutex_lock(&mu);
    BOOL ok = !quit && !gaplessLive && !nextSource && !finishSent;
    pthread_mutex_unlock(&mu);
    if (!ok) return NO;

    id<TPPCMSource> n = [[sourceClass alloc] init];
    if (![n openPath:path] || [n channels] != channels || fabs([n sampleRate] - rate) > 0.5) {
        [(id)n release];
        return NO;
    }
    pthread_mutex_lock(&mu);
    ok = !quit && !gaplessLive && !nextSource && !finishSent;
    if (ok) {
        nextSource = n;
        nextPathStr = [path copy];
        pthread_cond_broadcast(&cv);                    // the old track may already be fully decoded
    }
    pthread_mutex_unlock(&mu);
    if (!ok) [(id)n release];
    return ok;
}

- (void)cancelNext {
    pthread_mutex_lock(&mu);
    id<TPPCMSource> n = nextSource;
    nextSource = nil;
    NSString *p = nextPathStr;
    nextPathStr = nil;
    pthread_mutex_unlock(&mu);
    [(id)n release];
    [p release];
}

- (NSString *)nextPath {
    pthread_mutex_lock(&mu);
    NSString *p = [[nextPathStr copy] autorelease];
    pthread_mutex_unlock(&mu);
    return p;
}

- (NSString *)path {
    pthread_mutex_lock(&mu);
    NSString *p = [[curPath copy] autorelease];
    pthread_mutex_unlock(&mu);
    return p;
}
@end

#pragma mark - Opus source

@interface TPOpusSource : NSObject <TPPCMSource> {
    TPOpusFile *file;
    OpusDecoder *dec;
    int channels, preSkip;
    long long total, pos, discardUntil, endGranule;
    int16_t *tmp;
    int tmpFrames, tmpOff;
    BOOL eof;
}
@end

enum { kOpusMaxFrame = 5760 };

@implementation TPOpusSource

- (void)dealloc {
    if (dec) opus_decoder_destroy(dec);
    if (file) tp_opus_close(file);
    free(tmp);
    [super dealloc];
}

- (BOOL)openPath:(NSString *)path {
    file = tp_opus_open([path fileSystemRepresentation]);
    if (!file) return NO;
    channels = tp_opus_channels(file);
    preSkip = tp_opus_pre_skip(file);
    total = tp_opus_total_samples(file);
    int e = 0;
    dec = opus_decoder_create(48000, channels, &e);
    if (!dec || e != OPUS_OK) return NO;
    opus_decoder_ctl(dec, OPUS_SET_GAIN(tp_opus_gain_q8(file)));
    tmp = (int16_t *)malloc((size_t)kOpusMaxFrame * channels * sizeof(int16_t));
    if (!tmp) return NO;
    discardUntil = preSkip;
    endGranule = total > 0 ? (long long)preSkip + total : 0x7FFFFFFFFFFFFFFFLL;
    return YES;
}

- (int)channels { return channels; }
- (double)sampleRate { return 48000; }
- (long long)totalFrames { return total; }
- (BOOL)supportsGapless { return YES; }

- (void)seekToFrame:(long long)target {
    long long want = target + preSkip - 3840;           // 80 ms pre-roll lets the decoder settle
    if (want < 0) want = 0;
    long long g0 = tp_opus_seek(file, want);
    if (g0 < 0) { tp_opus_rewind(file); g0 = 0; }
    pos = g0;
    discardUntil = target + preSkip;
    opus_decoder_ctl(dec, OPUS_RESET_STATE);
    tmpFrames = tmpOff = 0;
    eof = NO;
}

- (int)readFrames:(int16_t *)dst max:(int)maxFrames {
    while (tmpOff >= tmpFrames) {
        if (eof) return 0;
        const uint8_t *pkt = NULL;
        int len = 0;
        if (tp_opus_next_packet(file, &pkt, &len) != 1) { eof = YES; return 0; }
        int n = opus_decode(dec, pkt, len, tmp, kOpusMaxFrame, 0);
        if (n <= 0) continue;
        long long from = pos;
        pos += n;
        int skipHead = 0;
        if (discardUntil > from) {
            long long d = discardUntil - from;
            skipHead = d > n ? n : (int)d;
        }
        long long keepTo = pos < endGranule ? pos : endGranule;
        int out = (int)(keepTo - (from + skipHead));
        if (pos >= endGranule) eof = YES;               // nothing after the trimmed end
        if (out <= 0) continue;
        tmpOff = skipHead;
        tmpFrames = skipHead + out;
    }
    int n = tmpFrames - tmpOff;
    if (n > maxFrames) n = maxFrames;
    memcpy(dst, tmp + (size_t)tmpOff * channels, (size_t)n * channels * sizeof(int16_t));
    tmpOff += n;
    return n;
}
@end

#pragma mark - FLAC source (dr_flac)

@interface TPFlacSource : NSObject <TPPCMSource> {
    TPFlac *file;
    int channels;
    double rate;
    long long total;
}
@end

@implementation TPFlacSource

- (void)dealloc {
    if (file) tp_flac_close(file);
    [super dealloc];
}

- (BOOL)openPath:(NSString *)path {
    file = tp_flac_open([path fileSystemRepresentation]);
    if (!file) return NO;
    channels = tp_flac_channels(file);
    rate = tp_flac_sample_rate(file);
    total = tp_flac_total_frames(file);
    return YES;
}

- (int)channels { return channels; }
- (double)sampleRate { return rate; }
- (long long)totalFrames { return total; }
- (BOOL)supportsGapless { return YES; }                 // lossless, no encoder delay: files butt up exactly
- (int)readFrames:(int16_t *)dst max:(int)maxFrames { return tp_flac_read(file, dst, maxFrames); }
- (void)seekToFrame:(long long)frame { tp_flac_seek(file, frame); }
@end

#pragma mark - ExtAudioFile source (MP3 and anything else the OS can decode)

@interface TPExtSource : NSObject <TPPCMSource> {
    ExtAudioFileRef ext;
    int channels;
    double rate;
    long long total;
}
@end

@implementation TPExtSource

- (void)dealloc {
    if (ext) ExtAudioFileDispose(ext);
    [super dealloc];
}

- (BOOL)openPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    if (ExtAudioFileOpenURL((CFURLRef)url, &ext) != noErr || !ext) { ext = NULL; return NO; }
    AudioStreamBasicDescription fileFmt;
    UInt32 sz = sizeof(fileFmt);
    if (ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &sz, &fileFmt) != noErr) return NO;
    channels = (int)fileFmt.mChannelsPerFrame;
    rate = fileFmt.mSampleRate;
    if (channels < 1 || channels > 2 || rate < 8000) return NO;

    AudioStreamBasicDescription cf;
    memset(&cf, 0, sizeof(cf));
    cf.mSampleRate = rate;
    cf.mFormatID = kAudioFormatLinearPCM;
    cf.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    cf.mChannelsPerFrame = (UInt32)channels;
    cf.mBitsPerChannel = 16;
    cf.mBytesPerFrame = (UInt32)channels * 2;
    cf.mFramesPerPacket = 1;
    cf.mBytesPerPacket = cf.mBytesPerFrame;
    if (ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, sizeof(cf), &cf) != noErr) return NO;

    SInt64 frames = 0;
    sz = sizeof(frames);
    if (ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &sz, &frames) == noErr && frames > 0)
        total = (long long)frames;
    return YES;
}

- (int)channels { return channels; }
- (double)sampleRate { return rate; }
- (long long)totalFrames { return total; }

- (int)readFrames:(int16_t *)dst max:(int)maxFrames {
    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = (UInt32)channels;
    abl.mBuffers[0].mDataByteSize = (UInt32)(maxFrames * channels * 2);
    abl.mBuffers[0].mData = dst;
    UInt32 frames = (UInt32)maxFrames;
    if (ExtAudioFileRead(ext, &frames, &abl) != noErr) return 0;
    return (int)frames;
}

- (void)seekToFrame:(long long)frame {
    ExtAudioFileSeek(ext, (SInt64)frame);
}
@end

id<TPAudioEngine> TPNewEngineForPath(NSString *path) {
    id src = TPPathIsOpusAudio(path) ? (id)[[[TPOpusSource alloc] init] autorelease]
           : TPPathIsFlac(path) ? (id)[[[TPFlacSource alloc] init] autorelease]
                                : (id)[[[TPExtSource alloc] init] autorelease];
    return [[[TPPCMEngine alloc] initWithSource:src] autorelease];
}
