#include "tp_mp4opus.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FOURCC(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d))
#define MAX_SAMPLES 5000000u
#define MAX_TABLE_ENTRIES 2000000u
#define MAX_PACKET (16u * 1024u * 1024u)

static uint16_t be16(const uint8_t *p) { return (uint16_t)(((uint16_t)p[0] << 8) | p[1]); }
static uint32_t be32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static uint64_t be64(const uint8_t *p) { return ((uint64_t)be32(p) << 32) | be32(p + 4); }

typedef struct { int64_t pos, payload, end; uint32_t type; } Box;

/* Reads the box header at `pos`; a box that claims to run past `limit` is cut there (truncated files). */
static int ReadBox(FILE *f, int64_t pos, int64_t limit, Box *b) {
    uint8_t h[16];
    if (pos < 0 || pos > limit || limit - pos < 8) return 0;
    if (fseeko(f, (off_t)pos, SEEK_SET) != 0 || fread(h, 1, 8, f) != 8) return 0;
    uint64_t size = be32(h);
    int64_t hl = 8;
    b->type = be32(h + 4);
    if (size == 1) {
        if (limit - pos < 16 || fread(h + 8, 1, 8, f) != 8) return 0;
        size = be64(h + 8);
        hl = 16;
    } else if (size == 0) {
        size = (uint64_t)(limit - pos);
    }
    if (size < (uint64_t)hl) return 0;
    b->pos = pos;
    b->payload = pos + hl;
    b->end = (size > (uint64_t)(limit - pos)) ? limit : pos + (int64_t)size;
    return 1;
}

static int ReadBytes(FILE *f, int64_t off, void *dst, size_t n) {
    if (n == 0) return 1;
    if (off < 0 || fseeko(f, (off_t)off, SEEK_SET) != 0) return 0;
    return fread(dst, 1, n, f) == n;
}

struct TPMp4Opus {
    FILE *f;
    int64_t fileSize;
    int channels, preSkip, gainQ8;
    int64_t total;

    uint32_t count;
    uint32_t uniformSize;
    uint32_t *sizes;            /* NULL when uniformSize applies to every sample */
    int64_t *offsets;           /* file offset per sample */
    int64_t *starts;            /* count + 1 cumulative 48 kHz granules (including pre-skip) */
    uint32_t idx;

    uint8_t *buf;
    size_t bufCap;
};

typedef struct { uint32_t sampleCount, sampleDelta; } SttsEntry;
typedef struct { uint32_t firstChunk, samplesPerChunk; } StscEntry;

typedef struct {
    int hasHdlr, isSound;
    int hasMdhd;
    uint32_t timescale;
    int hasOpus;
    int channels, preSkip, gainQ8;

    int hasStts;
    SttsEntry *stts;
    uint32_t nStts;

    int hasStsc;
    StscEntry *stsc;
    uint32_t nStsc;

    int hasStsz;
    uint32_t stszCount, stszUniform;
    uint32_t *sizes;

    int hasChunks;
    int64_t *chunkOff;
    uint32_t nChunks;
} Track;

static void track_free(Track *t) {
    free(t->stts);
    free(t->stsc);
    free(t->sizes);
    free(t->chunkOff);
    memset(t, 0, sizeof(*t));
}

static int parse_mdhd(FILE *f, const Box *b, Track *t) {
    uint8_t h[32];
    int64_t len = b->end - b->payload;
    if (len < 0) return 0;
    size_t want = len > (int64_t)sizeof(h) ? sizeof(h) : (size_t)len;
    if (want < 20 || !ReadBytes(f, b->payload, h, want)) return 0;
    uint32_t scale;
    if (h[0] == 1) {
        if (want < 32) return 0;
        scale = be32(h + 20);
    } else if (h[0] == 0) {
        scale = be32(h + 12);
    } else {
        return 0;
    }
    if (!scale) return 0;
    t->timescale = scale;
    t->hasMdhd = 1;
    return 1;
}

static int parse_hdlr(FILE *f, const Box *b, Track *t) {
    uint8_t h[12];
    if (b->end - b->payload < 12 || !ReadBytes(f, b->payload, h, 12)) return 0;
    t->isSound = (be32(h + 8) == FOURCC('s', 'o', 'u', 'n'));
    t->hasHdlr = 1;
    return 1;
}

static int parse_dops(FILE *f, const Box *b, Track *t) {
    uint8_t h[11];
    if (b->end - b->payload < 11 || !ReadBytes(f, b->payload, h, 11)) return 0;
    if (h[0] != 0) return 0;                       /* Version */
    int ch = h[1];
    if (ch < 1 || ch > 2) return 0;
    if (h[10] != 0) return 0;                      /* ChannelMappingFamily must be 0 for mono/stereo */
    t->channels = ch;
    t->preSkip = be16(h + 2);
    t->gainQ8 = (int16_t)be16(h + 8);
    t->hasOpus = 1;
    return 1;
}

/* Parses the children of an AudioSampleEntry for 'dOps'. */
static int parse_audio_entry(FILE *f, const Box *entry, Track *t) {
    uint8_t h[28];
    int64_t len = entry->end - entry->payload;
    if (len < 28 || !ReadBytes(f, entry->payload, h, 28)) return 0;
    int version = be16(h + 8);
    int64_t childOff;
    if (version == 0) childOff = 28;
    else if (version == 1) childOff = 28 + 16;
    else if (version == 2) childOff = 28 + 36;
    else return 0;
    if (len < childOff) return 0;

    Box c;
    int64_t p = entry->payload + childOff;
    int found = 0;
    while (ReadBox(f, p, entry->end, &c)) {
        if (c.type == FOURCC('d', 'O', 'p', 's')) {
            if (!parse_dops(f, &c, t)) return 0;
            found = 1;
            break;
        }
        p = c.end;
    }
    return found;
}

static int parse_stsd(FILE *f, const Box *b, Track *t) {
    if (t->hasOpus) return 1;
    uint8_t h[8];
    if (b->end - b->payload < 8 || !ReadBytes(f, b->payload, h, 8)) return 0;
    uint32_t entryCount = be32(h + 4);
    Box e;
    int64_t p = b->payload + 8;
    for (uint32_t i = 0; i < entryCount; i++) {
        if (!ReadBox(f, p, b->end, &e)) break;
        if (e.type == FOURCC('O', 'p', 'u', 's') || e.type == FOURCC('o', 'p', 'u', 's')) {
            if (!parse_audio_entry(f, &e, t)) return 0;
            break;
        }
        p = e.end;
    }
    return 1;
}

static int parse_stts(FILE *f, const Box *b, Track *t) {
    if (t->hasStts) return 0;
    uint8_t h[8];
    if (b->end - b->payload < 8 || !ReadBytes(f, b->payload, h, 8)) return 0;
    uint32_t n = be32(h + 4);
    if (n == 0 || n > MAX_TABLE_ENTRIES) return 0;
    if ((int64_t)n * 8 > b->end - b->payload - 8) return 0;
    SttsEntry *arr = (SttsEntry *)malloc((size_t)n * sizeof(*arr));
    if (!arr) return 0;
    if (fseeko(f, (off_t)(b->payload + 8), SEEK_SET) != 0) { free(arr); return 0; }
    for (uint32_t i = 0; i < n; i++) {
        uint8_t e[8];
        if (fread(e, 1, 8, f) != 8) { free(arr); return 0; }
        arr[i].sampleCount = be32(e);
        arr[i].sampleDelta = be32(e + 4);
    }
    t->stts = arr;
    t->nStts = n;
    t->hasStts = 1;
    return 1;
}

static int parse_stsc(FILE *f, const Box *b, Track *t) {
    if (t->hasStsc) return 0;
    uint8_t h[8];
    if (b->end - b->payload < 8 || !ReadBytes(f, b->payload, h, 8)) return 0;
    uint32_t n = be32(h + 4);
    if (n == 0 || n > MAX_TABLE_ENTRIES) return 0;
    if ((int64_t)n * 12 > b->end - b->payload - 8) return 0;
    StscEntry *arr = (StscEntry *)malloc((size_t)n * sizeof(*arr));
    if (!arr) return 0;
    if (fseeko(f, (off_t)(b->payload + 8), SEEK_SET) != 0) { free(arr); return 0; }
    for (uint32_t i = 0; i < n; i++) {
        uint8_t e[12];
        if (fread(e, 1, 12, f) != 12) { free(arr); return 0; }
        uint32_t firstChunk = be32(e);
        uint32_t spc = be32(e + 4);
        if (firstChunk == 0 || spc == 0 || (i > 0 && firstChunk <= arr[i - 1].firstChunk)) {
            free(arr);
            return 0;
        }
        arr[i].firstChunk = firstChunk;
        arr[i].samplesPerChunk = spc;
    }
    t->stsc = arr;
    t->nStsc = n;
    t->hasStsc = 1;
    return 1;
}

static int parse_stsz(FILE *f, const Box *b, Track *t) {
    if (t->hasStsz) return 0;
    uint8_t h[12];
    if (b->end - b->payload < 12 || !ReadBytes(f, b->payload, h, 12)) return 0;
    uint32_t uniform = be32(h + 4);
    uint32_t count = be32(h + 8);
    if (count > MAX_SAMPLES) return 0;
    if (uniform > MAX_PACKET) return 0;
    t->stszCount = count;
    t->stszUniform = uniform;
    if (uniform == 0 && count > 0) {
        if ((int64_t)count * 4 > b->end - b->payload - 12) return 0;
        uint32_t *sizes = (uint32_t *)malloc((size_t)count * sizeof(*sizes));
        if (!sizes) return 0;
        if (fseeko(f, (off_t)(b->payload + 12), SEEK_SET) != 0) { free(sizes); return 0; }
        uint32_t done = 0;
        uint8_t buf[4096];
        while (done < count) {
            uint32_t batch = count - done;
            if (batch > sizeof(buf) / 4) batch = (uint32_t)(sizeof(buf) / 4);
            if (fread(buf, 1, (size_t)batch * 4, f) != (size_t)batch * 4) { free(sizes); return 0; }
            for (uint32_t i = 0; i < batch; i++) {
                uint32_t sz = be32(buf + i * 4);
                if (sz > MAX_PACKET) { free(sizes); return 0; }
                sizes[done + i] = sz;
            }
            done += batch;
        }
        t->sizes = sizes;
    }
    t->hasStsz = 1;
    return 1;
}

static int parse_chunks(FILE *f, const Box *b, Track *t, int is64) {
    if (t->hasChunks) return 0;
    uint8_t h[8];
    if (b->end - b->payload < 8 || !ReadBytes(f, b->payload, h, 8)) return 0;
    uint32_t count = be32(h + 4);
    if (count == 0 || count > MAX_SAMPLES) return 0;
    int entrySize = is64 ? 8 : 4;
    if ((int64_t)count * entrySize > b->end - b->payload - 8) return 0;
    int64_t *offs = (int64_t *)malloc((size_t)count * sizeof(*offs));
    if (!offs) return 0;
    if (fseeko(f, (off_t)(b->payload + 8), SEEK_SET) != 0) { free(offs); return 0; }
    uint32_t done = 0;
    uint8_t buf[4096];
    while (done < count) {
        uint32_t batch = count - done;
        uint32_t maxBatch = (uint32_t)(sizeof(buf) / (size_t)entrySize);
        if (batch > maxBatch) batch = maxBatch;
        if (fread(buf, 1, (size_t)batch * (size_t)entrySize, f) != (size_t)batch * (size_t)entrySize) {
            free(offs);
            return 0;
        }
        for (uint32_t i = 0; i < batch; i++) {
            const uint8_t *p = buf + (size_t)i * (size_t)entrySize;
            uint64_t v = is64 ? be64(p) : be32(p);
            if (v > (uint64_t)INT64_MAX) { free(offs); return 0; }
            offs[done + i] = (int64_t)v;
        }
        done += batch;
    }
    t->chunkOff = offs;
    t->nChunks = count;
    t->hasChunks = 1;
    return 1;
}

static int parse_stbl(FILE *f, const Box *stbl, Track *t) {
    Box c;
    int64_t p = stbl->payload;
    while (ReadBox(f, p, stbl->end, &c)) {
        int ok = 1;
        if (c.type == FOURCC('s', 't', 's', 'd')) ok = parse_stsd(f, &c, t);
        else if (c.type == FOURCC('s', 't', 't', 's')) ok = parse_stts(f, &c, t);
        else if (c.type == FOURCC('s', 't', 's', 'c')) ok = parse_stsc(f, &c, t);
        else if (c.type == FOURCC('s', 't', 's', 'z')) ok = parse_stsz(f, &c, t);
        else if (c.type == FOURCC('s', 't', 'c', 'o')) ok = parse_chunks(f, &c, t, 0);
        else if (c.type == FOURCC('c', 'o', '6', '4')) ok = parse_chunks(f, &c, t, 1);
        if (!ok) return 0;
        p = c.end;
    }
    return 1;
}

static int parse_minf(FILE *f, const Box *minf, Track *t) {
    Box c;
    int64_t p = minf->payload;
    while (ReadBox(f, p, minf->end, &c)) {
        if (c.type == FOURCC('s', 't', 'b', 'l')) {
            if (!parse_stbl(f, &c, t)) return 0;
        }
        p = c.end;
    }
    return 1;
}

static int parse_mdia(FILE *f, const Box *mdia, Track *t) {
    Box c;
    int64_t p = mdia->payload;
    while (ReadBox(f, p, mdia->end, &c)) {
        int ok = 1;
        if (c.type == FOURCC('m', 'd', 'h', 'd')) ok = parse_mdhd(f, &c, t);
        else if (c.type == FOURCC('h', 'd', 'l', 'r')) ok = parse_hdlr(f, &c, t);
        else if (c.type == FOURCC('m', 'i', 'n', 'f')) ok = parse_minf(f, &c, t);
        if (!ok) return 0;
        p = c.end;
    }
    return 1;
}

static int parse_trak(FILE *f, const Box *trak, Track *t) {
    Box c;
    int64_t p = trak->payload;
    while (ReadBox(f, p, trak->end, &c)) {
        if (c.type == FOURCC('m', 'd', 'i', 'a')) {
            if (!parse_mdia(f, &c, t)) return 0;
        }
        p = c.end;
    }
    return 1;
}

/* Converts a validated Track into the reader state. On success transfers sample sizes. */
static int finalize_track(FILE *f, Track *t, int64_t fileSize, TPMp4Opus *out) {
    (void)f;
    if (!t->hasHdlr || !t->isSound || !t->hasMdhd || !t->hasOpus ||
        !t->hasStts || !t->hasStsc || !t->hasStsz || !t->hasChunks) return 0;
    uint32_t count = t->stszCount;
    if (count == 0 || count > MAX_SAMPLES) return 0;
    if (t->nStsc == 0 || t->stsc[0].firstChunk != 1) return 0;
    if (t->nChunks == 0) return 0;

    /* stts sample counts must cover exactly the samples in stsz. */
    uint64_t sum = 0;
    for (uint32_t i = 0; i < t->nStts; i++) {
        sum += t->stts[i].sampleCount;
        if (sum > count) return 0;
    }
    if (sum != count) return 0;

    int64_t *offsets = (int64_t *)malloc((size_t)count * sizeof(*offsets));
    int64_t *starts = (int64_t *)malloc(((size_t)count + 1) * sizeof(*starts));
    if (!offsets || !starts) {
        free(offsets);
        free(starts);
        return 0;
    }

    /* Map chunks -> samples via stsc, building each sample's file offset. */
    uint32_t sampleIdx = 0;
    uint32_t scIdx = 0;
    int ok = 1;
    for (uint32_t ci = 0; ci < t->nChunks && ok; ci++) {
        uint32_t chunkNo = ci + 1;
        while (scIdx + 1 < t->nStsc && t->stsc[scIdx + 1].firstChunk <= chunkNo) scIdx++;
        uint32_t spc = t->stsc[scIdx].samplesPerChunk;
        if (spc == 0 || spc > count) { ok = 0; break; }
        int64_t cur = t->chunkOff[ci];
        if (cur < 0 || cur > fileSize) { ok = 0; break; }
        for (uint32_t k = 0; k < spc; k++) {
            if (sampleIdx >= count) { ok = 0; break; }
            uint32_t sz = t->sizes ? t->sizes[sampleIdx] : t->stszUniform;
            if (sz > MAX_PACKET) { ok = 0; break; }
            if (cur > fileSize || (int64_t)sz > fileSize - cur) { ok = 0; break; }
            offsets[sampleIdx] = cur;
            cur += sz;
            sampleIdx++;
        }
    }
    if (!ok || sampleIdx != count) {
        free(offsets);
        free(starts);
        return 0;
    }

    /* Cumulative starts in 48 kHz samples, including pre-skip. */
    starts[0] = 0;
    uint32_t si = 0;
    if (t->timescale == 48000) {
        int64_t cur = 0;
        for (uint32_t i = 0; i < t->nStts && ok; i++) {
            uint32_t sc = t->stts[i].sampleCount;
            int64_t d = (int64_t)t->stts[i].sampleDelta;
            for (uint32_t j = 0; j < sc; j++) {
                if (si >= count) { ok = 0; break; }
                cur += d;
                starts[++si] = cur;
            }
        }
    } else {
        uint64_t ticks = 0;
        uint64_t ts = t->timescale;
        for (uint32_t i = 0; i < t->nStts && ok; i++) {
            uint32_t sc = t->stts[i].sampleCount;
            uint64_t d = t->stts[i].sampleDelta;
            for (uint32_t j = 0; j < sc; j++) {
                if (si >= count) { ok = 0; break; }
                if (ticks > UINT64_MAX - d) { ok = 0; break; }
                ticks += d;
                uint64_t q = ticks / ts;
                uint64_t r = ticks % ts;
                if (q > (uint64_t)(INT64_MAX / 48000)) { ok = 0; break; }
                uint64_t v = q * 48000 + (r * 48000) / ts;
                if (v > (uint64_t)INT64_MAX) { ok = 0; break; }
                starts[++si] = (int64_t)v;
            }
        }
    }
    if (!ok || si != count) {
        free(offsets);
        free(starts);
        return 0;
    }

    int64_t total = starts[count] > (int64_t)t->preSkip ? starts[count] - (int64_t)t->preSkip : 0;
    if (total <= 0) {
        free(offsets);
        free(starts);
        return 0;
    }

    out->channels = t->channels;
    out->preSkip = t->preSkip;
    out->gainQ8 = t->gainQ8;
    out->total = total;
    out->count = count;
    out->uniformSize = t->stszUniform;
    out->offsets = offsets;
    out->starts = starts;
    if (t->stszUniform == 0) {
        out->sizes = t->sizes;
        t->sizes = NULL;
    } else {
        out->sizes = NULL;
    }
    out->idx = 0;
    out->fileSize = fileSize;
    return 1;
}

static int parse_moov(FILE *f, const Box *moov, int64_t fileSize, TPMp4Opus *out) {
    Box c;
    int64_t p = moov->payload;
    int n = 0;
    while (n++ < 4096 && ReadBox(f, p, moov->end, &c)) {
        if (c.type == FOURCC('t', 'r', 'a', 'k')) {
            Track t;
            memset(&t, 0, sizeof(t));
            int ok = parse_trak(f, &c, &t);
            if (ok && t.isSound && t.hasOpus) {
                if (finalize_track(f, &t, fileSize, out)) {
                    track_free(&t);
                    return 1;
                }
            }
            track_free(&t);
        }
        p = c.end;
    }
    return 0;
}

TPMp4Opus *tp_mp4opus_open(const char *path) {
    if (!path) return NULL;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseeko(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    off_t endOff = ftello(f);
    if (endOff < 0) { fclose(f); return NULL; }
    int64_t size = (int64_t)endOff;
    if (size < 8 || fseeko(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }

    TPMp4Opus *out = (TPMp4Opus *)calloc(1, sizeof(*out));
    if (!out) { fclose(f); return NULL; }
    out->f = f;
    out->fileSize = size;

    Box b;
    int64_t p = 0;
    int n = 0, ok = 0;
    while (n++ < 128 && p < size && ReadBox(f, p, size, &b)) {
        if (n == 1 && b.type != FOURCC('f', 't', 'y', 'p') && b.type != FOURCC('m', 'o', 'o', 'v')) break;
        if (b.type == FOURCC('m', 'o', 'o', 'v')) {
            ok = parse_moov(f, &b, size, out);
            break;
        }
        p = b.end;
    }
    if (!ok) {
        tp_mp4opus_close(out);
        return NULL;
    }
    return out;
}

void tp_mp4opus_close(TPMp4Opus *f) {
    if (!f) return;
    if (f->f) fclose(f->f);
    free(f->sizes);
    free(f->offsets);
    free(f->starts);
    free(f->buf);
    free(f);
}

int tp_mp4opus_probe(const char *path) {
    TPMp4Opus *f = tp_mp4opus_open(path);
    if (!f) return 0;
    tp_mp4opus_close(f);
    return 1;
}

int tp_mp4opus_channels(const TPMp4Opus *f) { return f ? f->channels : 0; }
int tp_mp4opus_pre_skip(const TPMp4Opus *f) { return f ? f->preSkip : 0; }
int tp_mp4opus_gain_q8(const TPMp4Opus *f) { return f ? f->gainQ8 : 0; }
int64_t tp_mp4opus_total_samples(const TPMp4Opus *f) { return f ? f->total : 0; }

int tp_mp4opus_next_packet(TPMp4Opus *f, const uint8_t **data, int *len) {
    if (!f || !data || !len) return -1;
    while (f->idx < f->count) {
        uint32_t i = f->idx++;
        int64_t off = f->offsets[i];
        uint32_t sz = f->sizes ? f->sizes[i] : f->uniformSize;
        if (sz == 0) continue;
        if (sz > MAX_PACKET || off < 0 || off > f->fileSize || (int64_t)sz > f->fileSize - off) return -1;
        if (sz > f->bufCap) {
            size_t cap = f->bufCap ? f->bufCap : 4096;
            while (cap < sz) cap *= 2;
            uint8_t *nb = (uint8_t *)realloc(f->buf, cap);
            if (!nb) return -1;
            f->buf = nb;
            f->bufCap = cap;
        }
        if (fseeko(f->f, (off_t)off, SEEK_SET) != 0 || fread(f->buf, 1, sz, f->f) != sz) return -1;
        *data = f->buf;
        *len = (int)sz;
        return 1;
    }
    return 0;
}

int64_t tp_mp4opus_seek(TPMp4Opus *f, int64_t granule) {
    if (!f || f->count == 0) return -1;
    if (granule <= 0) {
        f->idx = 0;
        return 0;
    }
    uint32_t lo = 0, hi = f->count - 1, best = 0;
    while (lo <= hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        if (f->starts[mid] <= granule) {
            best = mid;
            lo = mid + 1;
        } else {
            if (mid == 0) break;
            hi = mid - 1;
        }
    }
    f->idx = best;
    return f->starts[best];
}

void tp_mp4opus_rewind(TPMp4Opus *f) {
    if (f) f->idx = 0;
}
