#import "TPTags.h"
#include "tp_opusfile.h"
#include "tp_flac.h"
#include "tp_mp4.h"
#include "tp_mp4opus.h"
#include <stdlib.h>

BOOL TPPathIsOpus(NSString *path) {
    NSString *e = [[path pathExtension] lowercaseString];
    return [e isEqualToString:@"opus"] || [e isEqualToString:@"ogg"];
}

BOOL TPPathIsFlac(NSString *path) {
    return [[[path pathExtension] lowercaseString] isEqualToString:@"flac"];
}

BOOL TPPathIsMp4(NSString *path) {
    NSString *e = [[path pathExtension] lowercaseString];
    return [e isEqualToString:@"m4a"] || [e isEqualToString:@"m4b"];
}

BOOL TPPathIsOpusAudio(NSString *path) {
    if (TPPathIsOpus(path)) return YES;
    if (!TPPathIsMp4(path)) return NO;
    const char *p = [path fileSystemRepresentation];
    return (p && tp_mp4opus_probe(p)) ? YES : NO;
}

static NSString *TPUTF8(const char *s) {
    if (!s || !*s) return nil;
    NSString *r = [NSString stringWithUTF8String:s];
    if (!r) r = [[[NSString alloc] initWithBytes:s length:strlen(s) encoding:NSISOLatin1StringEncoding] autorelease];
    r = [r stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [r length] ? r : nil;
}

// Vorbis-comment tag set (Opus and FLAC share it) -> TPID3Info; duration is filled in by the caller.
static TPID3Info *TPInfoFromVorbisTags(const TPOpusTags *t) {
    TPID3Info *info = [[[TPID3Info alloc] init] autorelease];
    info.title = TPUTF8(t->title);
    info.artist = TPUTF8(t->artist);
    info.albumArtist = TPUTF8(t->albumArtist);
    info.album = TPUTF8(t->album);
    info.trackNumber = t->track;
    info.discNumber = t->disc;
    info.year = t->year;
    info.hasArtwork = t->hasPicture ? YES : NO;
    return info;
}

static TPID3Info *TPReadOpusTags(NSString *path) {
    TPOpusFile *f = tp_opus_open([path fileSystemRepresentation]);
    if (!f) return nil;
    TPID3Info *info = TPInfoFromVorbisTags(tp_opus_tags(f));
    info.duration = tp_opus_total_samples(f) / 48000.0;
    tp_opus_close(f);
    return info;
}

static TPID3Info *TPReadFlacTags(NSString *path) {
    TPFlac *f = tp_flac_open([path fileSystemRepresentation]);
    if (!f) return nil;
    TPID3Info *info = TPInfoFromVorbisTags(tp_flac_tags(f));
    info.duration = (double)tp_flac_total_frames(f) / (double)tp_flac_sample_rate(f);
    tp_flac_close(f);
    return info;
}

// M4A / M4B (AAC or Apple Lossless in an MP4 container).
static TPID3Info *TPReadMp4Tags(NSString *path) {
    TPMp4Info m;
    if (!tp_mp4_read([path fileSystemRepresentation], &m)) return nil;
    TPID3Info *info = [[[TPID3Info alloc] init] autorelease];
    info.title = TPUTF8(m.title);
    info.artist = TPUTF8(m.artist);
    info.albumArtist = TPUTF8(m.albumArtist);
    info.album = TPUTF8(m.album);
    info.trackNumber = m.track;
    info.discNumber = m.disc;
    info.year = m.year;
    info.duration = m.duration;
    info.hasArtwork = m.hasPicture ? YES : NO;
    tp_mp4_free(&m);
    return info;
}

TPID3Info *TPReadTagsForPath(NSString *path, unsigned long long fileSize) {
    if (TPPathIsOpus(path)) return TPReadOpusTags(path);
    if (TPPathIsFlac(path)) return TPReadFlacTags(path);
    if (TPPathIsMp4(path)) return TPReadMp4Tags(path);
    return [TPID3Info readFileAtPath:path fileSize:fileSize];
}

NSData *TPReadArtworkForPath(NSString *path) {
    if (TPPathIsOpus(path)) {
        size_t n = 0;
        uint8_t *p = tp_opus_read_picture([path fileSystemRepresentation], &n);
        if (!p) return nil;
        NSData *d = [NSData dataWithBytes:p length:n];
        free(p);
        return d;
    }
    if (TPPathIsFlac(path)) {
        size_t n = 0;
        uint8_t *p = tp_flac_read_picture([path fileSystemRepresentation], &n);
        if (!p) return nil;
        NSData *d = [NSData dataWithBytes:p length:n];
        free(p);
        return d;
    }
    if (TPPathIsMp4(path)) {
        size_t n = 0;
        uint8_t *p = tp_mp4_read_cover([path fileSystemRepresentation], &n);
        if (!p) return nil;
        NSData *d = [NSData dataWithBytes:p length:n];
        free(p);
        return d;
    }
    return [TPID3Info artworkDataForFileAtPath:path];
}

static NSString *TPLyricsString(const char *c) {
    if (!c || !*c) return nil;
    NSString *r = [NSString stringWithUTF8String:c];
    if (!r) r = [[[NSString alloc] initWithBytes:c length:strlen(c) encoding:NSISOLatin1StringEncoding] autorelease];
    return [r length] ? r : nil;
}

NSString *TPReadEmbeddedLyricsForPath(NSString *path) {
    if (TPPathIsOpus(path)) {
        TPOpusFile *f = tp_opus_open([path fileSystemRepresentation]);
        if (!f) return nil;
        NSString *r = TPLyricsString(tp_opus_tags(f)->lyrics);
        tp_opus_close(f);
        return r;
    }
    if (TPPathIsFlac(path)) {
        TPFlac *f = tp_flac_open([path fileSystemRepresentation]);
        if (!f) return nil;
        NSString *r = TPLyricsString(tp_flac_tags(f)->lyrics);
        tp_flac_close(f);
        return r;
    }
    if (TPPathIsMp4(path)) {
        char *c = tp_mp4_read_lyrics([path fileSystemRepresentation]);
        NSString *r = TPLyricsString(c);
        free(c);
        return r;
    }
    return [TPID3Info lyricsForFileAtPath:path];
}
