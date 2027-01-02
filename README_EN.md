# Comic Assistant (comicassistant.koplugin)

A KOReader plugin for reading comics and manga. Runs entirely at runtime, modifies no system files, and can be uninstalled completely by deleting the plugin directory.

## Features

- **Image-comic formats (AZW/AZW3/EPUB/MOBI)**: pure-image comics in these formats are opened with KOReader's PDF/CBZ engine (MuPDF) instead of the text layout engine. On first open the images are extracted into a cached CBZ (`koreader/cache/comicassistant/bridge`, about the size of the book; time scales with file size), so every paginated-document option works (contrast, white threshold, dewatering, reflow, ...) and spread stitching, webtoon split and image enhancement apply directly, with none of the margins/pagination of the reflowable engine. Text pages that publisher comics carry (table of contents, copyright, recap, ...) are kept in AZW/AZW3: those passages are laid out by KOReader's own crengine into image pages at their original position, using the font and font size of your text-book settings. Later opens are instant. Text books fall back to their original engine automatically. On by default; to force or exclude a single book, use the file browser's *Open with* and pick *Comic Assistant: image-comic bridge* or the original engine.
- **Webtoon long-strip auto split**: automatically detects tall webtoon pages and splits them into screen-sized segments at white gaps using dynamic programming over row ink (same algorithm as zip2cbz). The original file is never modified; remembers the decision per book, supports re-detection, end-of-book notification, next-segment prefetch and NEON-accelerated ink scanning.
- **Real-time denoise (compression artifacts / noise)**: 3x3 edge-preserving sigma filter that only averages neighbours within the gray-level gate, removing grain, speckle and blocking noise in flat areas while lines and screentones are excluded across edges and linear ramps stay untouched; strength 0-200% (default 40%), C + NEON accelerated, on by default. 0-100% controls the blend (gate fixed at ±24); 100-200% keeps a full blend and widens the gate up to ±48 to clear faint compression halos (25-48 gray levels off the paper) around text — it is not a linear overshoot, so noise is never inverted. Pipeline order: denoise → auto grayscale → sharpen, so contrast stretching and sharpening cannot amplify residual noise.
- **Denoise twice** (off by default, toggleable): runs the sigma filter twice in a row; the second pass clears the residual halo left within 2px of lines. About twice the cost (+120 ms/page); very fine lines and small text soften slightly.
- **Real-time auto grayscale (black-level correction)**: computes the black point per page using the KCC autolevel algorithm (max of the dark-tone mode and the 8th percentile) to turn washed-out ink into pure black. Enabled by default at 60% strength (100% applies full black-level correction; larger values may increase ghosting).
- **Real-time sharpening (line enhancement)**: 3x3 cross unsharp mask with 10 levels from 50% to 500%, enabled by default at 200%, accelerated by a C/NEON native library with automatic fallback to pure Lua. 150-250% usually works well on e-ink.
- **Enhanced page cache**: denoised / grayscale / sharpened pages are cached as tiles in KOReader's DocCache, so revisiting a page requires no recomputation; changing a strength or toggling an option invalidates the cache automatically.
- **Fast page turn & dithering support**: segment turns respect the fastpage waveform and software/hardware dithering settings.
- **Right-edge swipe to rotate**: pull down on the right edge to rotate counter-clockwise, pull up to rotate clockwise. A minimum swipe distance prevents accidental rotation, and rotation pre-applies the target zoom with coalesced refreshes for speed.
- **Landscape pinch zoom**: remembers the landscape zoom level and restores the system setting when returning to portrait.
- **Landscape single-finger drag**: vertical drag pans the view with no redraw during the drag and a single refresh on release.
- **Pinch to stitch spreads**: pinch rotates to landscape and stitches the current page with the previous page, scanning pixels to trim page margins and seamlessly combining them into one spread. Supports reading order (right-to-left for Japanese manga / left-to-right) and advances one spread per page turn. Edge rotation is disabled in spread mode to avoid misreads; spread turns skip per-page auto-bbox scanning and render each page only once for faster page turns.
- **Bottom 1/5 pull-down full refresh**: clears e-ink ghosting (works with both fast swipe and slow pan).
- **Master switch**: "Tools -> Comic Assistant" checkbox in the main menu.

## Screenshots

Real-device comparison on Kobo Daylight (186), same page p72: left = original rendering with the plugin off, right = real-time auto grayscale + sharpening on.

![Before/after comparison](docs/compare_before_after.png)

Pinch-to-stitch spread screenshot (rotated clockwise to landscape reading orientation):

![Stitched spread](docs/screen_current.png)

## Installation

Extract the zip into `koreader/plugins/` (the zip already contains the `comicassistant.koplugin` directory) and restart KOReader.

Three precompiled native ABI libraries are included: `lib/armv7_hardfp` (Kobo), `lib/armv7_softfp` (Kindle), and `lib/x86_64` (emulator). The library is selected automatically at runtime by ABI; if none matches, the plugin falls back to the pure Lua implementation. All three include `ca_denoise` (strength 0-200%, 1 or 2 passes); on Kobo a single pass takes about 120 ms/page and two passes about 240 ms/page.

## Compatibility

Tested with KOReader v2026.07.2 on a Kobo Daylight (186, i.MX6 Cortex-A9, 8bpp). Image enhancement (including denoise), gestures and splitting only apply to 8-bit grayscale framebuffers and paginated documents (CBZ/PDF, etc.); reflowable documents and color screens are skipped automatically. The image-comic bridge turns AZW/AZW3/EPUB/MOBI pure-image comics into CBZ first, so they get all of these features too; it only uses KOReader's bundled libarchive (zip I/O) and MuPDF, plus crengine and LodePNG for the text pages of mixed books.

## Building the native library from source

```bash
bash build_native.sh
```

Self-test:

```bash
luajit test_comicassistant.lua   # stubbed, pure logic
```

The image-comic bridge self-test needs a real KOReader runtime (emulator or device luajit with libarchive/MuPDF):

```bash
cd <koreader dir> && ./luajit <plugin dir>/test_comicbridge.lua <fixtures dir> <plugin dir> <page count of comic.epub>
```

The fixtures directory must contain `comic.epub` (pure-image comic), `novel.epub` (text book), `comic.azw3`, `comic.mobi`, `novel.azw3` and `novel.mobi` (generatable from `pages/001.jpg...` with kindling-cli).

## License

AGPL-3.0. `comicbridge/kf8extractor.lua` is vendored from [Darthagnon/azwreader-koreader](https://github.com/Darthagnon/azwreader-koreader) (GPL-3.0-or-later); local changes are marked with `comicassistant patch` comments.
