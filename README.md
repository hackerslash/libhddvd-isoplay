# libhddvd-isoplay

[![build](https://github.com/hackerslash/libhddvd-isoplay/actions/workflows/lib.yml/badge.svg)](https://github.com/hackerslash/libhddvd-isoplay/actions/workflows/lib.yml)
[![release](https://img.shields.io/github/v/release/hackerslash/libhddvd-isoplay)](https://github.com/hackerslash/libhddvd-isoplay/releases/latest)
[![license](https://img.shields.io/badge/license-LGPL--2.1-blue)](LICENSE)

HD DVD playback with the disc's menus, for any media player: what libbluray is to Blu-ray. A C library with no
player dependency; [isoplay](https://github.com/hackerslash/isoplay) uses it with mpv.

## What it plays

- **HDi (Advanced Content):** menus, scripts, animations, menu sounds and games; picture-in-picture,
  commentary and U-Control; what a disc saves (bookmarks, settings) is kept between sessions
- **Standard Content:** menus, stills, angles and subtitles
- **The remote:** menu keys, chapters, fast forward, slow motion and rewind, colour and number buttons
- **AACS-encrypted discs**, with your own keys
- From an `.iso`, a disc folder, or any image read through a callback (a network stream, an archive)

The library runs the disc and tells the host what to play: byte ranges of EVOB files (MPEG-2 program streams that
FFmpeg decodes), which audio and subtitle streams to pick, and where to lay out the main and sub video. It draws
menus and subtitles into a BGRA plane the host shows over the video, and plays menu sounds itself.

## Use

Prebuilt libraries for macOS (arm64, x86_64), Windows (x86_64) and Linux (x86_64) are on the
[releases](https://github.com/hackerslash/libhddvd-isoplay/releases/latest) page.

```c
hddvd_t *h = hddvd_open(&(hddvd_options_t){.path = "disc.iso"});
for (;;) {
    hddvd_step(h);
    for (hddvd_out_t out; hddvd_take(h, &out);) { /* play a range, set speed, pick a track, move video... */ }
    hddvd_render(h, plane, stride);     /* menus and subtitles, BGRA */
    hddvd_set_pts(h, player_pts_90khz);
}
```

The whole API is [`include/hddvd.h`](include/hddvd.h), and [`examples/play.c`](examples/play.c) is a complete
program. A session is driven from one thread; `hddvd_interrupt` (stop a disc's scripts so it can close) and the
`hddvd_file_*` readers may be called from any thread.

To build from source, with [Zig](https://ziglang.org) 0.17: `zig build`, and `zig build test` for the tests.
Linux also needs `libasound2-dev`.

## Encrypted discs

Keys come from `KEYDB.cfg` where libaacs looks (`~/.config/aacs/`, `~/Library/Preferences/aacs/`,
`%APPDATA%\aacs\`) or from `hddvd_options_t.keydb`. An entry may give a volume unique key (`V`), a media key and
volume ID (`M` and `I`), or numbered title keys (`T`).

libaacs's own caches (`aacs/vuk`, `aacs/mk`, `aacs/vid`) are used too, after checking each key against the disc's
title key files; set `AACS_NO_CACHE` to skip them. When no key fits, `hddvd_open` says why, with the disc ID when
it can read one.

## Not supported

U-Control online content (its servers are gone), Advanced Subtitles, interleaved angle blocks and a few rarer HDi
features. Where the library departs from the [specification](https://github.com/amp64/hddvd-docs) to match how
discs behave on real players is listed in [docs/spec-differences.md](docs/spec-differences.md).

## Credits

Builds on [vlc-hddvd](https://github.com/chubiduwa/vlc-hddvd); third-party licenses are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). libhddvd-isoplay is LGPL 2.1 or later.
