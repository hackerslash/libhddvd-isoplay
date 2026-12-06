# libhddvd-isoplay

[![build](https://github.com/hackerslash/libhddvd-isoplay/actions/workflows/lib.yml/badge.svg)](https://github.com/hackerslash/libhddvd-isoplay/actions/workflows/lib.yml)
[![release](https://img.shields.io/github/v/release/hackerslash/libhddvd-isoplay)](https://github.com/hackerslash/libhddvd-isoplay/releases/latest)
[![license](https://img.shields.io/badge/license-LGPL--2.1-blue)](LICENSE)

Plays HD DVDs, menus included, in any media player: what libbluray is to Blu-ray. A C library with no player
dependency; [isoplay](https://github.com/hackerslash/isoplay) uses it with mpv.

## What it plays

- **HDi (Advanced Content)** menus, scripts, animations, sounds and games, picture-in-picture and commentary,
  with what discs save kept between sessions
- **Standard Content** menus, stills, angles and subtitles
- **AACS-encrypted discs**, with keys from `KEYDB.cfg` or the local libaacs cache
- from an `.iso`, a disc folder, or any image read through a callback

The host plays the byte ranges it is given (MPEG-2 program streams, which FFmpeg decodes) and draws the graphics
plane the library renders over the video.

## Use

```c
hddvd_t *h = hddvd_open(&(hddvd_options_t){.path = "disc.iso"});
for (;;) {
    hddvd_step(h);
    for (hddvd_out_t out; hddvd_take(h, &out);) { /* play a range, pause, pick a track... */ }
    hddvd_render(h, plane, stride);     /* menus and subtitles, BGRA */
    hddvd_set_pts(h, player_pts_90khz);
}
```

The API is [`include/hddvd.h`](include/hddvd.h); [`examples/play.c`](examples/play.c) is a complete program.
Prebuilt libraries for macOS, Windows and Linux are on the [releases](https://github.com/hackerslash/libhddvd-isoplay/releases)
page. To build, with [Zig](https://ziglang.org) 0.17: `zig build` (`zig build test` for the tests; Linux also needs `libasound2-dev`).

## Encrypted discs

Keys are read from `KEYDB.cfg` where libaacs looks (`~/.config/aacs/`, `~/Library/Preferences/aacs/`,
`%APPDATA%\aacs\`) or from `hddvd_options_t.keydb`. Entries may provide a volume unique key (`V`),
a media key and volume ID (`M` and `I`), or numbered title keys (`T`).

The library can also reuse libaacs's local `aacs/vuk`, `aacs/mk`, and `aacs/vid` caches. It checks
volume keys against the disc's title key files before use. Set `AACS_NO_CACHE` to skip those caches.
If no usable key is found, `hddvd_open` reports the reason, including the disc ID when available.

## Not supported

Network features (U-Control online content), Advanced Subtitles, reverse trick play, interleaved angle blocks
and a few rarer HDi features; see [docs/spec-differences.md](docs/spec-differences.md) for where the library
departs from the [specification](https://github.com/amp64/hddvd-docs).

## Credits

Builds on [vlc-hddvd](https://github.com/chubiduwa/vlc-hddvd); third-party licenses are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). libhddvd-isoplay is LGPL 2.1 or later.
