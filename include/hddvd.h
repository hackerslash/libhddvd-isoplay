/*
 * libhddvd-isoplay: HD DVD playback, menus included, for any media player.
 *
 * The library runs the disc (its playlist, Title Timeline and HDi applications) and tells the host's player
 * what to play: byte ranges of EVOB files (MPEG-2 program streams the player's own demuxer and decoders play),
 * which audio and subtitle stream to select, and how to lay out picture-in-picture and commentary. It draws
 * the menus and subtitles into a graphics plane the host puts over the video, and plays menu sounds itself.
 *
 * A session's calls come from one thread at a time; disc files (hddvd_file_*) may be read from any thread.
 *
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */
#ifndef HDDVD_H
#define HDDVD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HDDVD_VERSION_MAJOR 0
#define HDDVD_VERSION_MINOR 4
#define HDDVD_VERSION_PATCH 2

#define HDDVD_LOG_INFO 0
#define HDDVD_LOG_ERR  1
#define HDDVD_LOG_WARN 2
#define HDDVD_LOG_DBG  3

typedef struct hddvd hddvd_t;
typedef struct hddvd_file hddvd_file_t;

/* Reads up to len bytes at offset; returns the count (short only at the end), or -1. */
typedef int64_t (*hddvd_read_fn)(void *ctx, uint64_t offset, void *buf, size_t len);
typedef void (*hddvd_log_fn)(void *ctx, int level, const char *msg);

typedef struct {
    const char *path;         /* a disc image or folder; or NULL and read (a disc image of size bytes) */
    hddvd_read_fn read;
    void *read_ctx;
    uint64_t size;
    hddvd_log_fn log;
    void *log_ctx;
    const char *menu_language; /* ISO 639-1, NULL: the disc's default */
    const char *keydb;         /* KEYDB.cfg for AACS discs, NULL: libaacs's usual locations */
    int trust_content;         /* nonzero: Advanced Content may use the network and a streaming buffer */
    int no_menus;              /* nonzero: no menus; the main title plays at once */
} hddvd_options_t;

enum hddvd_out_kind {
    HDDVD_OUT_PLAY = 1,     /* play bytes [start, end) of HVDVD_TS/<evob>; pts (90 kHz) shows title frame time */
    HDDVD_OUT_BLANK = 2,    /* no video: show black from title frame time */
    HDDVD_OUT_PAUSE = 3,    /* value: 1 pause, 0 resume */
    HDDVD_OUT_STOP = 4,     /* playback ended */
    HDDVD_OUT_AUDIO = 5,    /* select main audio stream value (1-based: sub_stream_id & 7 == value - 1) */
    HDDVD_OUT_SUBTITLE = 6, /* sub-picture stream value, 0 none (the library draws subtitles itself) */
    HDDVD_OUT_MIX = 7,      /* layouts and levels below; value bit 0: the clip has a sub video, bit 1 a sub audio */
    HDDVD_OUT_SPEED = 8,    /* play at value / 1000 times normal speed (1000: normal; negative: backwards) */
    HDDVD_OUT_STEP = 9,     /* from a pause, show the next (value 1) or previous (-1) frame */
    HDDVD_OUT_ANGLE = 10,   /* Standard Content: angle value (1-based) of the angle block now plays */
    HDDVD_OUT_KEY = 11,     /* the disc made no use of arrow key value (Annex V): the player's to act on */
    HDDVD_OUT_SEEK_REFUSED = 12, /* the disc refused a hddvd_user_seek: playback stays where it is */
};

/* A changeLayout: the video scaled by scale_n/scale_d with its origin at (x, y), showing crop (x, y, w, h) of
 * the scaled video. scale_d 0: the default place (the main video fitted to the aperture, the sub video at its
 * own size, centred). */
typedef struct {
    int x, y;
    int scale_n, scale_d;
    int crop[4];
} hddvd_layout_t;

typedef struct {
    int kind;
    char evob[64];
    uint64_t start, end, pts, time;
    int value;            /* see hddvd_out_kind; play/blank: title index, -1 for the First Play title */
    hddvd_layout_t main;  /* mix: */
    hddvd_layout_t sub;
    int sub_alpha;        /* 0-255, 0: sub video hidden */
    float main_gain;
    float sub_gain;
    int main_ms, sub_ms;  /* mix: how long the main and sub video take to move to their layouts (0: at once) */
} hddvd_out_t;

typedef struct {
    int title;            /* index into the playlist's titles, -1 for the First Play title */
    int titles;
    uint64_t time;        /* title time and duration, in frames */
    uint64_t duration;
    int fps;
    int chapter, chapters;
    int width, height;    /* the aperture (graphics plane) */
    int stopped;
} hddvd_info_t;

/* 1: Advanced Content, 2: Standard Content only, 0: not an HD DVD. */
int hddvd_probe(const hddvd_options_t *o);
hddvd_t *hddvd_open(const hddvd_options_t *o);
void hddvd_close(hddvd_t *h);
/* Any thread, while h is open: the disc's scripts get ms more milliseconds, then each is aborted (those
 * hddvd_close runs too). For closing a disc whose script may never return. */
void hddvd_interrupt(hddvd_t *h, int ms);

/* Runs the engine; 1 if the graphics plane changed. Call again after hddvd_next_due microseconds. */
int hddvd_step(hddvd_t *h);
int64_t hddvd_next_due(hddvd_t *h);
/* Copies the graphics plane (width x height, premultiplied BGRA) into bgra. Returns 0 if nothing is
 * visible, else bit 0 (anything visible), bit 1 (the applications drew something: a menu) and bit 2 (the
 * disc takes the mouse: its script enabled the cursor, or a Standard Content menu's buttons). */
int hddvd_render(hddvd_t *h, void *bgra, size_t stride);
/* The next instruction for the host's player; 0 when there is none. */
int hddvd_take(hddvd_t *h, hddvd_out_t *out);
void hddvd_info(hddvd_t *h, hddvd_info_t *out);

/* An audio or subtitle stream of what plays, for a track menu. */
typedef struct {
    int kind;             /* HDDVD_OUT_AUDIO, HDDVD_OUT_SUBTITLE or HDDVD_OUT_ANGLE */
    int stream;           /* as those outputs number it */
    char lang[4];         /* ISO 639-1, "" if unknown */
    char description[64]; /* the disc's own name for it, "" if none */
} hddvd_track_t;
/* Up to max of them, for the current clip (Advanced Content) or title set (Standard Content, in a title).
 * Returns how many; they change with each HDDVD_OUT_PLAY. */
int hddvd_tracks(hddvd_t *h, hddvd_track_t *out, int max);

/* What the host's player is doing. */
void hddvd_set_pts(hddvd_t *h, uint64_t pts);  /* 90 kHz timestamp shown, of the EVOB last played */
void hddvd_play_ended(hddvd_t *h);
int hddvd_can_seek(hddvd_t *h);  /* 0 while the disc forbids seeking and chapter skips (a warning), else 1 */
void hddvd_set_paused(hddvd_t *h, int on);
void hddvd_set_volume(hddvd_t *h, float volume, int muted);  /* for menu sounds; 1.0 = 100 % */

/* The user. */
void hddvd_select(hddvd_t *h, int kind, int stream);  /* HDDVD_OUT_AUDIO/SUBTITLE/ANGLE, a stream from hddvd_tracks; 0: subtitles off */
void hddvd_key(hddvd_t *h, int vk);             /* Annex V virtual key code */
void hddvd_mouse(hddvd_t *h, int kind, int x, int y);  /* aperture pixels; kind 0 move, 1 down, 2 up */
void hddvd_seek(hddvd_t *h, uint64_t frames);   /* at once, without asking the disc */
void hddvd_user_seek(hddvd_t *h, uint64_t frames);  /* the user's: Advanced Content may refuse it as it would FF/FR */
int64_t hddvd_chapter_begin(hddvd_t *h, int n);  /* frames, or -1 */
void hddvd_play_title(hddvd_t *h, int n, uint64_t frames);

/* Disc files (HVDVD_TS/<evob>, ...), decrypted as they are read. */
hddvd_file_t *hddvd_file_open(hddvd_t *h, const char *rel);
uint64_t hddvd_file_size(hddvd_file_t *f);
int64_t hddvd_file_read(hddvd_file_t *f, uint64_t offset, void *buf, size_t len);
void hddvd_file_close(hddvd_file_t *f);

/* Annex V virtual key codes. */
#define HDDVD_VK_LEFT      0x25
#define HDDVD_VK_UP        0x26
#define HDDVD_VK_RIGHT     0x27
#define HDDVD_VK_DOWN      0x28
#define HDDVD_VK_ENTER     0x0D
#define HDDVD_VK_ESCAPE    0x1B
#define HDDVD_VK_MENU      0xCE  /* pop-up menu */
#define HDDVD_VK_TOP_MENU  0xCF
#define HDDVD_VK_SKIP_NEXT 0xC7
#define HDDVD_VK_SKIP_PREV 0xC8
#define HDDVD_VK_PLAY      0xFA
#define HDDVD_VK_PAUSE     0xB3
#define HDDVD_VK_ANGLE     0xCC  /* Standard Content: the next angle of an angle block */
#define HDDVD_VK_FF        0xC1  /* fast forward: 2x, 4x, 8x, 16x, then normal */
#define HDDVD_VK_SF        0xC3  /* slow forward: 1/2, 1/4, then normal */
#define HDDVD_VK_STEP_NEXT 0xC5  /* pause, then a frame forward */
#define HDDVD_VK_STEP_PREV 0xC6
#define HDDVD_VK_A         0x70  /* A-D: 0x70-0x73; digits: '0'-'9' */

#ifdef __cplusplus
}
#endif

#endif
