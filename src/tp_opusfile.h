/* Minimal Ogg Opus (RFC 7845) / Opus-in-MP4 container reader: header/tags
 * parsing, packet iteration, duration and seeking. Plain C so it can be tested
 * on the host. Audio decoding itself is libopus. */
#ifndef TP_OPUSFILE_H
#define TP_OPUSFILE_H

#include <stdint.h>
#include <stddef.h>

typedef struct TPOpusFile TPOpusFile;

typedef struct {
    char *title, *artist, *albumArtist, *album;
    char *lyrics;               /* LYRICS / UNSYNCEDLYRICS comment (plain text or LRC), NULL if none; up to 64 KB */
    int track, disc, year;
    int hasPicture;
} TPOpusTags;

/* Feeds one Vorbis comment ("KEY=value", not NUL-terminated) into a tag set; also used for FLAC. */
void tp_vorbis_comment(TPOpusTags *t, const uint8_t *s, size_t n);
/* Frees the strings of a tag set. */
void tp_opus_tags_free(TPOpusTags *t);

/* Opens an Ogg Opus stream (reads OpusHead + OpusTags, embedded pictures are skipped, only
 * flagged) or an Opus-in-MP4/M4A file (tags empty; metadata comes from tp_mp4.c). Returns NULL
 * if it is not an Opus stream we can play (mono/stereo). */
TPOpusFile *tp_opus_open(const char *path);
void tp_opus_close(TPOpusFile *f);

int tp_opus_channels(const TPOpusFile *f);
int tp_opus_pre_skip(const TPOpusFile *f);
int tp_opus_gain_q8(const TPOpusFile *f);              /* output gain, Q7.8 dB */
int64_t tp_opus_total_samples(const TPOpusFile *f);    /* 48 kHz samples after pre-skip, 0 if unknown */
const TPOpusTags *tp_opus_tags(const TPOpusFile *f);

/* Next audio packet. Returns 1 and sets data/len (valid until the next call),
 * 0 at end of stream, -1 on error. */
int tp_opus_next_packet(TPOpusFile *f, const uint8_t **data, int *len);

/* Positions the reader so that decoding can start at or just before `granule`
 * (a position counted in 48 kHz samples *including* pre-skip). Returns the
 * granule of the first packet that will be returned, or -1 on error. */
int64_t tp_opus_seek(TPOpusFile *f, int64_t granule);

/* Rewinds to the first audio packet (granule 0). */
void tp_opus_rewind(TPOpusFile *f);

/* Cover art from METADATA_BLOCK_PICTURE in an Ogg Opus file (prefers front cover). malloc'd, caller frees. */
uint8_t *tp_opus_read_picture(const char *path, size_t *outLen);

#endif
