// Format dispatch for tag reading: MP3 (ID3), Ogg Opus and FLAC (Vorbis comments), M4A (MP4 atoms).
#import <Foundation/Foundation.h>
#import "TPID3.h"

// Returns nil if the file cannot be opened or is not a playable file of its type.
TPID3Info *TPReadTagsForPath(NSString *path, unsigned long long fileSize);
// Raw JPEG/PNG bytes of the embedded cover, or nil.
NSData *TPReadArtworkForPath(NSString *path);
// The lyrics inside the file, whatever the format (MP3: USLT, Opus / FLAC: LYRICS or UNSYNCEDLYRICS comment, M4A: the lyrics atom),
// plain text or LRC. nil if there are none. Reads the file on demand; call from a worker thread.
NSString *TPReadEmbeddedLyricsForPath(NSString *path);
// YES for .opus / .ogg (extension only; Opus-in-MP4 still reads tags via tp_mp4.c)
BOOL TPPathIsOpus(NSString *path);
// YES for .opus / .ogg, or an .m4a / .m4b whose audio track is Opus
BOOL TPPathIsOpusAudio(NSString *path);
// YES for .flac
BOOL TPPathIsFlac(NSString *path);
// YES for .m4a / .m4b (AAC, Apple Lossless, Opus)
BOOL TPPathIsMp4(NSString *path);
