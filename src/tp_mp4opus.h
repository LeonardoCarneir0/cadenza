/* Opus-in-MP4 / M4A reader: locates the Opus audio track in an MP4 container, parses its sample tables and exposes the
 * packets as a simple packet iterator with sample-accurate seeking. Plain C so it can be tested on the host. Audio
 * decoding itself is libopus (through tp_opusfile.c). */
#ifndef TP_MP4OPUS_H
#define TP_MP4OPUS_H

#include <stdint.h>
#include <stddef.h>

typedef struct TPMp4Opus TPMp4Opus;

/* 1 if the file is an MP4/M4A whose audio track is Opus we can play (mono/stereo, mapping family 0). */
int tp_mp4opus_probe(const char *path);

/* Opens the file for packet iteration. Returns NULL if it is not a playable Opus-in-MP4. */
TPMp4Opus *tp_mp4opus_open(const char *path);
void tp_mp4opus_close(TPMp4Opus *f);

int tp_mp4opus_channels(const TPMp4Opus *f);
int tp_mp4opus_pre_skip(const TPMp4Opus *f);
int tp_mp4opus_gain_q8(const TPMp4Opus *f);             /* output gain, signed Q7.8 dB */
int64_t tp_mp4opus_total_samples(const TPMp4Opus *f);  /* 48 kHz samples after pre-skip */

/* Next audio packet. Returns 1 and sets data/len (data valid until the next call),
 * 0 at end of stream, -1 on error. */
int tp_mp4opus_next_packet(TPMp4Opus *f, const uint8_t **data, int *len);

/* granule = 48 kHz samples *including* pre-skip (same convention as tp_opus_seek in tp_opusfile.h).
 * Positions so the next tp_mp4opus_next_packet returns the packet with the greatest start granule <= granule
 * (or the first packet for granule <= 0). Returns that packet's start granule, or -1 on error. */
int64_t tp_mp4opus_seek(TPMp4Opus *f, int64_t granule);

/* Rewinds to the first packet (granule 0). */
void tp_mp4opus_rewind(TPMp4Opus *f);

#endif
