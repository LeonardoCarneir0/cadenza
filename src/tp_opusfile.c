#include "tp_opusfile.h"
#include "tp_mp4opus.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct TPOpusFile {
    FILE *f;
    TPMp4Opus *mp4;                 /* non-NULL for Opus-in-MP4 (Ogg fields below stay unused) */
    long fileSize;
    uint32_t serial;
    int haveSerial;

    /* page cursor */
    uint8_t lacing[255];
    int nseg, seg;
    int havePage;
    int pageContinued;
    int64_t pageGranule;
    long bodyLen;

    /* packet buffer */
    uint8_t *pkt;
    size_t pktCap, pktLen;
    int pktTruncated;

    /* stream info */
    int channels, preSkip, gainQ8;
    int64_t total;
    long dataStart;
    TPOpusTags tags;

    /* byte-stream view of one packet (used for the potentially huge tags packet) */
    size_t segLeft;
    int segTerm;
};

static uint32_t le32(const uint8_t *p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static int64_t le64(const uint8_t *p) { return (int64_t)(((uint64_t)le32(p + 4) << 32) | le32(p)); }
static uint32_t be32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]; }

/* ------------------------------------------------------------------ pages */

/* Scans forward from the current position for "OggS" and leaves the file positioned on it. */
static int resync(TPOpusFile *f, long from) {
    uint8_t buf[4096 + 3];
    long pos = from;
    size_t carry = 0;
    if (fseek(f->f, pos, SEEK_SET) != 0) return 0;
    for (;;) {
        size_t n = fread(buf + carry, 1, 4096, f->f);
        if (n + carry < 4) return 0;
        size_t total = n + carry;
        for (size_t i = 0; i + 4 <= total; i++) {
            if (buf[i] == 'O' && buf[i + 1] == 'g' && buf[i + 2] == 'g' && buf[i + 3] == 'S') {
                long at = pos + (long)i - (long)carry;
                return fseek(f->f, at, SEEK_SET) == 0;
            }
        }
        if (n == 0) return 0;
        carry = 3;
        memmove(buf, buf + total - 3, 3);
        pos += (long)n;
    }
}

/* Loads the next page of our logical stream (header + lacing table); the body stays
 * unread, the file position is at the start of the body. */
static int read_page(TPOpusFile *f) {
    uint8_t h[27];
    for (;;) {
        long pos = ftell(f->f);
        if (fread(h, 1, 27, f->f) != 27) return 0;
        if (memcmp(h, "OggS", 4) != 0 || h[4] != 0) {
            if (!resync(f, pos + 1)) return 0;
            continue;
        }
        int nseg = h[26];
        if (fread(f->lacing, 1, (size_t)nseg, f->f) != (size_t)nseg) return 0;
        long body = 0;
        for (int i = 0; i < nseg; i++) body += f->lacing[i];
        uint32_t serial = le32(h + 14);
        if (!f->haveSerial) {
            f->serial = serial;
            f->haveSerial = 1;
        } else if (serial != f->serial) {
            fseek(f->f, body, SEEK_CUR);
            continue;
        }
        f->nseg = nseg;
        f->seg = 0;
        f->pageContinued = h[5] & 1;
        f->pageGranule = le64(h + 6);
        f->bodyLen = body;
        f->havePage = 1;
        return 1;
    }
}

/* ------------------------------------------------------------------ packets */

static int pkt_reserve(TPOpusFile *f, size_t need) {
    if (need <= f->pktCap) return 1;
    size_t cap = f->pktCap ? f->pktCap : 4096;
    while (cap < need) cap *= 2;
    uint8_t *n = (uint8_t *)realloc(f->pkt, cap);
    if (!n) return 0;
    f->pkt = n;
    f->pktCap = cap;
    return 1;
}

/* Reads the next complete packet, keeping at most keepMax bytes of it. Returns 1, 0 (EOF), -1. */
static int read_packet(TPOpusFile *f, size_t keepMax, int64_t *granuleOut) {
    int started = 0, discard = 0;
    f->pktLen = 0;
    f->pktTruncated = 0;
    if (granuleOut) *granuleOut = -1;
    for (;;) {
        if (!f->havePage || f->seg >= f->nseg) {
            if (f->havePage) f->havePage = 0;
            if (!read_page(f)) return started ? -1 : 0;
            if (!started && f->pageContinued) discard = 1;   /* tail of a packet we never saw */
        }
        size_t chunk = 0;
        int term = 0;
        while (f->seg < f->nseg) {
            uint8_t l = f->lacing[f->seg++];
            chunk += l;
            if (l < 255) { term = 1; break; }
        }
        started = 1;
        if (chunk) {
            if (discard) {
                fseek(f->f, (long)chunk, SEEK_CUR);
            } else {
                size_t room = keepMax > f->pktLen ? keepMax - f->pktLen : 0;
                size_t take = chunk < room ? chunk : room;
                if (take) {
                    if (!pkt_reserve(f, f->pktLen + take)) return -1;
                    if (fread(f->pkt + f->pktLen, 1, take, f->f) != take) return -1;
                    f->pktLen += take;
                }
                if (take < chunk) {
                    fseek(f->f, (long)(chunk - take), SEEK_CUR);
                    f->pktTruncated = 1;
                }
            }
        }
        if (term) {
            if (discard) {
                discard = 0;
                started = 0;
                f->pktLen = 0;
                continue;
            }
            if (granuleOut && f->seg == f->nseg) *granuleOut = f->pageGranule;
            return 1;
        }
    }
}

/* ------------------------------------------------------------------ tags */

static int key_is(const uint8_t *s, size_t n, const char *key) {
    size_t kl = strlen(key);
    if (n < kl + 1 || s[kl] != '=') return 0;
    for (size_t i = 0; i < kl; i++) {
        uint8_t c = s[i];
        if (c >= 'a' && c <= 'z') c -= 32;
        if (c != (uint8_t)key[i]) return 0;
    }
    return 1;
}

static char *dup_value(const uint8_t *s, size_t n, size_t keyLen) {
    size_t vl = n - keyLen - 1;
    char *v = (char *)malloc(vl + 1);
    if (!v) return NULL;
    memcpy(v, s + keyLen + 1, vl);
    v[vl] = 0;
    return v;
}

void tp_vorbis_comment(TPOpusTags *t, const uint8_t *s, size_t n) {
    if (key_is(s, n, "TITLE")) { if (!t->title) t->title = dup_value(s, n, 5); }
    else if (key_is(s, n, "ARTIST")) { if (!t->artist) t->artist = dup_value(s, n, 6); }
    else if (key_is(s, n, "ALBUMARTIST")) { if (!t->albumArtist) t->albumArtist = dup_value(s, n, 11); }
    else if (key_is(s, n, "ALBUM")) { if (!t->album) t->album = dup_value(s, n, 5); }
    else if (key_is(s, n, "TRACKNUMBER")) { char *v = dup_value(s, n, 11); if (v) { t->track = atoi(v); free(v); } }
    else if (key_is(s, n, "DISCNUMBER")) { char *v = dup_value(s, n, 10); if (v) { t->disc = atoi(v); free(v); } }
    else if (key_is(s, n, "DATE")) { char *v = dup_value(s, n, 4); if (v) { t->year = atoi(v); free(v); } }
    else if (key_is(s, n, "YEAR")) { char *v = dup_value(s, n, 4); if (v && !t->year) t->year = atoi(v); free(v); }
    else if (key_is(s, n, "LYRICS")) { if (!t->lyrics) t->lyrics = dup_value(s, n, 6); }
    else if (key_is(s, n, "UNSYNCEDLYRICS")) { if (!t->lyrics) t->lyrics = dup_value(s, n, 14); }
    else if (key_is(s, n, "UNSYNCED LYRICS")) { if (!t->lyrics) t->lyrics = dup_value(s, n, 15); }
    else if (key_is(s, n, "METADATA_BLOCK_PICTURE")) { t->hasPicture = 1; }
}

/* ------------------------------------------------------------------ open */

void tp_opus_tags_free(TPOpusTags *t) {
    free(t->title); free(t->artist); free(t->albumArtist); free(t->album); free(t->lyrics);
    memset(t, 0, sizeof(*t));
}

void tp_opus_close(TPOpusFile *f) {
    if (!f) return;
    if (f->mp4) tp_mp4opus_close(f->mp4);
    if (f->f) fclose(f->f);
    free(f->pkt);
    tp_opus_tags_free(&f->tags);
    free(f);
}

static void scan_total(TPOpusFile *f) {
    long n = f->fileSize < 131072 ? f->fileSize : 131072;
    uint8_t *buf = (uint8_t *)malloc((size_t)n);
    if (!buf) return;
    int64_t last = -1;
    if (fseek(f->f, f->fileSize - n, SEEK_SET) == 0 && fread(buf, 1, (size_t)n, f->f) == (size_t)n) {
        for (long i = 0; i + 27 <= n; i++) {
            if (buf[i] == 'O' && buf[i + 1] == 'g' && buf[i + 2] == 'g' && buf[i + 3] == 'S' && buf[i + 4] == 0 &&
                le32(buf + i + 14) == f->serial) {
                int64_t g = le64(buf + i + 6);
                if (g >= 0) last = g;
            }
        }
    }
    free(buf);
    f->total = last > f->preSkip ? last - f->preSkip : 0;
}

/* ---- byte stream over a single packet ------------------------------------ */

/* Makes sure bytes are available. 1 = yes, 0 = packet ended, -1 = error. */
static int stream_fill(TPOpusFile *f) {
    while (f->segLeft == 0) {
        if (f->segTerm) return 0;
        if (!f->havePage || f->seg >= f->nseg) {
            f->havePage = 0;
            if (!read_page(f)) return -1;
        }
        uint8_t l = f->lacing[f->seg++];
        f->segLeft = l;
        f->segTerm = (l < 255);
        if (l == 0 && f->segTerm) return 0;
    }
    return 1;
}

static size_t stream_read(TPOpusFile *f, uint8_t *dst, size_t n) {
    size_t got = 0;
    while (got < n) {
        if (stream_fill(f) <= 0) break;
        size_t k = n - got < f->segLeft ? n - got : f->segLeft;
        if (fread(dst + got, 1, k, f->f) != k) break;
        f->segLeft -= k;
        got += k;
    }
    return got;
}

/* Skips n bytes (or to the end of the packet if n is huge) with as few seeks as possible. */
static size_t stream_skip(TPOpusFile *f, size_t n) {
    size_t done = 0;
    while (n > 0) {
        if (stream_fill(f) <= 0) break;
        size_t k = n < f->segLeft ? n : f->segLeft;
        size_t tot = k;
        f->segLeft -= k;
        n -= k;
        if (f->segLeft == 0 && !f->segTerm) {
            while (n > 0 && f->seg < f->nseg) {
                uint8_t l = f->lacing[f->seg];
                if (l > n) break;
                f->seg++;
                tot += l;
                n -= l;
                if (l < 255) { f->segTerm = 1; break; }
            }
        }
        fseek(f->f, (long)tot, SEEK_CUR);
        done += tot;
    }
    return done;
}

typedef struct { uint8_t *data; size_t len; uint32_t type; } PicCtx;

static void collect_picture(PicCtx *c, const uint8_t *s, size_t n);

#define TP_MAX_PICTURE (48u * 1024 * 1024)

/* Parses OpusTags straight from the file. Pictures are skipped (flagged only) unless `pic` is set. */
static int parse_tags_stream(TPOpusFile *f, PicCtx *pic) {
    uint8_t w[8];
    f->segLeft = 0;
    f->segTerm = 0;
    if (stream_read(f, w, 8) != 8 || memcmp(w, "OpusTags", 8) != 0) return 0;
    if (stream_read(f, w, 4) != 4) return 0;
    uint32_t vendor = le32(w);
    if (stream_skip(f, vendor) != vendor) return 0;
    if (stream_read(f, w, 4) != 4) return 0;
    uint32_t count = le32(w);
    uint8_t *buf = (uint8_t *)malloc(65536 + 1);
    if (!buf) return 0;
    for (uint32_t i = 0; i < count; i++) {
        if (stream_read(f, w, 4) != 4) break;
        uint32_t len = le32(w);
        if (len <= 65536) {
            if (stream_read(f, buf, len) != len) break;
            tp_vorbis_comment(&f->tags, buf, len);
            if (pic && len > 23 && key_is(buf, len, "METADATA_BLOCK_PICTURE")) collect_picture(pic, buf, len);
        } else {
            size_t head = 32;
            if (stream_read(f, buf, head) != head) break;
            if (key_is(buf, head, "METADATA_BLOCK_PICTURE")) {
                f->tags.hasPicture = 1;
                if (pic && len < TP_MAX_PICTURE) {
                    uint8_t *big = (uint8_t *)malloc(len);
                    if (big) {
                        memcpy(big, buf, head);
                        size_t got = stream_read(f, big + head, len - head);
                        if (got == len - head) collect_picture(pic, big, len);
                        free(big);
                        continue;
                    }
                }
            }
            if (stream_skip(f, len - head) != len - head) break;
        }
    }
    free(buf);
    stream_skip(f, (size_t)-1);              /* rest of the packet */
    return 1;
}

static TPOpusFile *open_internal(const char *path, PicCtx *pic) {
    TPOpusFile *f = (TPOpusFile *)calloc(1, sizeof(*f));
    if (!f) return NULL;
    f->f = fopen(path, "rb");
    if (!f->f) { free(f); return NULL; }
    setvbuf(f->f, NULL, _IOFBF, 8192);
    fseek(f->f, 0, SEEK_END);
    f->fileSize = ftell(f->f);
    fseek(f->f, 0, SEEK_SET);

    int rc = read_packet(f, 1024, NULL);
    if (rc != 1 || f->pktLen < 19 || memcmp(f->pkt, "OpusHead", 8) != 0 || (f->pkt[8] >> 4) != 0) goto fail;
    f->channels = f->pkt[9];
    f->preSkip = le16(f->pkt + 10);
    f->gainQ8 = (int16_t)le16(f->pkt + 16);
    int family = f->pkt[18];
    if (f->channels < 1 || f->channels > 2) goto fail;
    if (family != 0 && family != 1) goto fail;

    if (!parse_tags_stream(f, pic)) goto fail;
    if (f->seg != f->nseg) goto fail;             /* audio must start on a fresh page */
    f->dataStart = ftell(f->f);
    f->havePage = 0;
    scan_total(f);
    fseek(f->f, f->dataStart, SEEK_SET);
    return f;
fail:
    tp_opus_close(f);
    return NULL;
}

/* Opens an Ogg Opus stream (unchanged Ogg path) or an Opus-in-MP4/M4A file. */
static TPOpusFile *open_mp4(const char *path) {
    TPMp4Opus *m = tp_mp4opus_open(path);
    if (!m) return NULL;
    TPOpusFile *f = (TPOpusFile *)calloc(1, sizeof(*f));
    if (!f) {
        tp_mp4opus_close(m);
        return NULL;
    }
    f->mp4 = m;
    f->channels = tp_mp4opus_channels(m);
    f->preSkip = tp_mp4opus_pre_skip(m);
    f->gainQ8 = tp_mp4opus_gain_q8(m);
    f->total = tp_mp4opus_total_samples(m);
    return f;
}

TPOpusFile *tp_opus_open(const char *path) {
    if (!path) return NULL;
    FILE *g = fopen(path, "rb");
    if (!g) return NULL;
    uint8_t magic[4];
    size_t n = fread(magic, 1, 4, g);
    fclose(g);
    if (n == 4 && memcmp(magic, "OggS", 4) == 0) return open_internal(path, NULL);
    return open_mp4(path);
}

int tp_opus_channels(const TPOpusFile *f) {
    return f->mp4 ? tp_mp4opus_channels(f->mp4) : f->channels;
}
int tp_opus_pre_skip(const TPOpusFile *f) {
    return f->mp4 ? tp_mp4opus_pre_skip(f->mp4) : f->preSkip;
}
int tp_opus_gain_q8(const TPOpusFile *f) {
    return f->mp4 ? tp_mp4opus_gain_q8(f->mp4) : f->gainQ8;
}
int64_t tp_opus_total_samples(const TPOpusFile *f) {
    return f->mp4 ? tp_mp4opus_total_samples(f->mp4) : f->total;
}
const TPOpusTags *tp_opus_tags(const TPOpusFile *f) { return &f->tags; }

int tp_opus_next_packet(TPOpusFile *f, const uint8_t **data, int *len) {
    if (f->mp4) return tp_mp4opus_next_packet(f->mp4, data, len);
    for (;;) {
        int rc = read_packet(f, 1 << 20, NULL);
        if (rc != 1) return rc;
        if (f->pktLen == 0) continue;
        *data = f->pkt;
        *len = (int)f->pktLen;
        return 1;
    }
}

void tp_opus_rewind(TPOpusFile *f) {
    if (f->mp4) {
        tp_mp4opus_rewind(f->mp4);
        return;
    }
    fseek(f->f, f->dataStart, SEEK_SET);
    f->havePage = 0;
}

/* ------------------------------------------------------------------ seeking */

typedef struct { long start, end; int64_t granule; } PageInfo;

/* Finds the first valid page of our stream at or after `off`. */
static int peek_page_at(TPOpusFile *f, long off, PageInfo *p) {
    long at = off;
    for (;;) {
        if (!resync(f, at)) return 0;
        long start = ftell(f->f);
        uint8_t h[27];
        if (fread(h, 1, 27, f->f) != 27) return 0;
        if (h[4] == 0 && le32(h + 14) == f->serial) {
            uint8_t lac[255];
            int n = h[26];
            if (fread(lac, 1, (size_t)n, f->f) != (size_t)n) return 0;
            long body = 0;
            for (int i = 0; i < n; i++) body += lac[i];
            p->start = start;
            p->end = start + 27 + n + body;
            p->granule = le64(h + 6);
            return 1;
        }
        at = start + 1;
    }
}

int64_t tp_opus_seek(TPOpusFile *f, int64_t granule) {
    if (f->mp4) return tp_mp4opus_seek(f->mp4, granule);
    if (granule <= 0) { tp_opus_rewind(f); return 0; }
    long lo = f->dataStart, hi = f->fileSize;
    long candOff = f->dataStart;
    int64_t candG = 0;

    while (hi - lo > 131072) {
        long mid = lo + (hi - lo) / 2;
        PageInfo p;
        if (!peek_page_at(f, mid, &p) || p.start >= hi) { hi = mid; continue; }
        if (p.granule < 0) lo = p.end;
        else if (p.granule <= granule) { lo = p.end; candOff = p.end; candG = p.granule; }
        else hi = p.start;
    }
    /* linear scan from lo, headers only */
    fseek(f->f, lo, SEEK_SET);
    f->havePage = 0;
    while (read_page(f)) {
        int64_t g = f->pageGranule;
        long bodyEnd = ftell(f->f) + f->bodyLen;
        if (g >= 0) {
            if (g > granule) break;
            candOff = bodyEnd;
            candG = g;
        }
        fseek(f->f, bodyEnd, SEEK_SET);
        f->havePage = 0;
    }
    fseek(f->f, candOff, SEEK_SET);
    f->havePage = 0;
    /* If the next page continues a packet that began before our start point, that packet
     * will be dropped; account for roughly one 20 ms frame so timing stays close. */
    if (read_page(f) && f->pageContinued) candG += 960;
    return candG;
}

/* ------------------------------------------------------------------ pictures */

static int b64val(int c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static uint8_t *b64decode(const uint8_t *s, size_t n, size_t *outLen) {
    uint8_t *out = (uint8_t *)malloc(n / 4 * 3 + 3);
    if (!out) return NULL;
    size_t o = 0;
    uint32_t acc = 0;
    int bits = 0;
    for (size_t i = 0; i < n; i++) {
        int v = b64val(s[i]);
        if (v < 0) continue;
        acc = (acc << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[o++] = (uint8_t)((acc >> bits) & 0xFF);
        }
    }
    *outLen = o;
    return out;
}

static void collect_picture(PicCtx *c, const uint8_t *s, size_t n) {
    if (!key_is(s, n, "METADATA_BLOCK_PICTURE")) return;
    size_t dl = 0;
    uint8_t *blk = b64decode(s + 23, n - 23, &dl);
    if (!blk) return;
    /* FLAC picture block: type, mime, description, w, h, depth, colors, data */
    if (dl >= 32) {
        uint32_t type = be32(blk);
        size_t p = 4;
        uint32_t mlen = be32(blk + p);
        p += 4;
        if (mlen <= dl - p) {
            p += mlen;
            if (p + 4 <= dl) {
                uint32_t dlen2 = be32(blk + p);
                p += 4;
                if (dlen2 <= dl - p && dl - p - dlen2 >= 20) {
                    p += dlen2 + 16;
                    uint32_t datalen = be32(blk + p);
                    p += 4;
                    if (datalen <= dl - p && datalen > 0 && (!c->data || (type == 3 && c->type != 3))) {
                        uint8_t *nd = (uint8_t *)malloc(datalen);
                        if (nd) {
                            memcpy(nd, blk + p, datalen);
                            free(c->data);
                            c->data = nd;
                            c->len = datalen;
                            c->type = type;
                        }
                    }
                }
            }
        }
    }
    free(blk);
}

uint8_t *tp_opus_read_picture(const char *path, size_t *outLen) {
    PicCtx c = {NULL, 0, 0};
    TPOpusFile *f = open_internal(path, &c);
    if (!f) { free(c.data); return NULL; }
    tp_opus_close(f);
    *outLen = c.len;
    return c.data;
}
