# Development notes: Cadenza (internal code name: Tempo)

Local-music player for **jailbroken iPod touch 2G - 7G and iPhones** (iOS 4.2.1 - 15). The slowest target (2G, ARMv6,
iOS 4.2.1) drives every design decision; ARMv7 devices get an armv7 slice and 64-bit devices (iPod touch 6G/7G, iPhone 5s+,
SE 1st gen) an arm64 slice of the same code.
Objective-C, built with Theos on Linux. Plays MP3 (ExtAudioFile), Ogg Opus (libopus) and FLAC (dr_flac), all through one AudioQueue engine.
See `README.md` for the user-facing description.
The app is called Cadenza; the bundle id (`com.ios4music.tempo`), the `Tempo` executable, `Tempo.app`, the `TP` class prefix
and the `tempod` service keep the original code name so that existing installs upgrade in place.

## Build / package

```sh
export THEOS=~/theos
make                     # all slices (ARCHS = armv6 armv7 arm64) -> .theos/obj/Tempo.app/Tempo (fat) + .theos/obj/tempod
make ARCHS=armv7         # one slice only (command line overrides the Makefile)
make clean
tools/package.sh         # universal .deb (armv6+armv7+arm64), no fakeroot needed (use this in sandboxes/CI)
tools/package.sh armv6   # iPod touch 2G only, with the tempod service
tools/package.sh armv7   # iPod touch 3G/4G/5G only, no tempod
tools/package.sh arm64   # iPod touch 6G/7G + 64-bit iPhones only, no tempod
tools/package.sh rootless # same arm64 build as a rootless (/var/jb, iphoneos-arm64) package for Dopamine
python3 tools/verify_binary.py <binary> [armv6,armv7,arm64]   # slices + code-signature page hashes (package.sh runs it)
```
`make package` also works where libfakeroot does, but only for whatever `ARCHS` is set; `tools/package.sh` wipes `.theos`
first (a stale lipo'd file from another variant must never be reused) and is the reference way to produce packages.

Deploy: `scp -O` + `dpkg -i` to the device (see README). The iPod touch 2G/3G's SSH only speaks legacy algorithms, so on
Fedora use `-oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa` and the `DEFAULT:SHA1` crypto policy
(`sudo update-crypto-policies --set DEFAULT:SHA1`, revert with `--set DEFAULT`).

Per-device packages exist because the 2G needs the `tempod` service and nothing else does; the universal package carries
both and its postinst decides with `uname -m` (`iPod1,x`/`iPod2,x`/`iPhone1,x` keep the service, everything else deletes
it). When changing postinst, test it against a fake root with stubbed `uname`/`launchctl`: expected results are
iPod2,1 / iPhone1,2 / empty `uname` -> service loaded; iPod3,1 / 4,1 / 5,1 / iPhone4,1 -> plist and `tempod` removed.

## The toolchain is custom (read this before touching the build)

Theos here has the iOS 4.3 SDK but **no iOS toolchain**. The Makefile points `SDKBINPATH` at `toolchain/bin/`:

- `toolchain/bin/clang` — compile steps -> host `/usr/bin/clang -target <armv6|armv7>-apple-ios<min> -marm
  -fno-stack-protector -D_FORTIFY_SOURCE=0` (armv7 adds `-mno-movt`); link steps -> `tools/ios4ld.py -arch X`.
  Drops `-lroot*`, `-Xlinker` pairs.
- `tools/ios4ld.py` — our own ARMv6/ARMv7 Mach-O linker + ad-hoc (SHA-1) code signer. Handles only what a plain ObjC app
  needs: MH_OBJECT inputs, SDK dylibs (the matching slice of the fat SDK files), BR24 stubs, non-lazy binding,
  rebase/bind opcodes, `LC_UNIXTHREAD`, weak-def coalescing (first definition wins). No archives (`.a`), no C++
  coalescing, no dead strip, no Thumb, no `ARM_RELOC_HALF` (hence `-mno-movt`), no `MH_PIE`. Links `crt1.3.1.o`,
  libSystem, libobjc, libgcc_s.1 implicitly. `sign_in_place`/`make_fat` work on thin and fat files.
- `toolchain/bin/lipo` — builds a real fat file (16 KB aligned slices, armv6 first). `toolchain/bin/ldid` — `-S` stand-in
  calling `ios4ld.sign_in_place`; it puts `entitlements.plist` into the **armv7 slices only** (platform-application,
  no-container: keeps the iOS 5-9 sandbox off) and leaves the armv6 slice a plain ad-hoc signature, exactly as the
  iOS 4 build was before multi-arch. `strip` is a no-op.

Gotchas already hit:
- The SDK's symlinks are flattened into tiny text files (`libSystem.dylib` contains `libSystem.B.dylib`); the linker
  resolves them (`read_file`). LLD 9 (Android SDK) cannot link ARM ObjC objects — don't try it again.
- Foundation re-exports CoreFoundation/libobjc; the linker binds to the dylib that defines a symbol first.
- Everything is ARM mode. armv6 slice: VFPv2, no ARMv7-only instructions (verify by scanning the disassembly).
  armv7 slice: movw/movt appear only as plain immediates (no relocation); there is no hardware divide on A8/A9, so
  `sdiv`/`udiv` must never show up (division goes through `___udivsi3` in libgcc). System dylibs are Thumb-2 on armv7:
  calls go through ARM stubs `ldr pc,[ip]`, which interwork fine because dyld sets bit 0 in bound addresses.
- `libfakeroot: connect: Permission denied` in the sandbox is environmental; use `tools/package.sh`.
- If a real Theos iOS toolchain is installed later, delete the `SDKBINPATH` line in the Makefile (the arm64 slice already
  uses real tools, see below).

### The arm64 slice (iPod touch 6G/7G, iPhone 5s and later; iOS 7 - 15) uses real tools

The 4.3 SDK has no arm64 at all and `ios4ld.py` is 32-bit only, so for `-arch arm64` the `toolchain/bin` shims switch to:

- **Compile**: host clang, `-target arm64-apple-ios7.0`, against a *modern* SDK (`IOS_MODERN_SDK`, default the first of
  `$THEOS/sdks/iPhoneOS15.6.sdk`, 14.5, 13.7, ...). Get one with
  `git clone --depth 1 --filter=blob:none --sparse https://github.com/theos/sdks && git -C sdks sparse-checkout set iPhoneOS15.6.sdk`
  and move the folder into `$THEOS/sdks/`. The source compiles unchanged against iOS 15 headers (this gives the right
  64-bit ABI: `BOOL` is `bool`, NSInteger enums). The shim drops Theos' `-F<4.3 sdk>/PrivateFrameworks` for arm64.
- **Link**: LLVM's `ld64.lld` (`sudo dnf install lld`), `-platform_version ios 7.0 4.3` (the binary claims SDK 4.3 like the
  32-bit slices, so UIKit keeps its pre-iOS-7 behaviour: opaque status bar, `applicationFrame` layout; override with
  `IOS4_ARM64_SDKVER`). PIE, `LC_MAIN`, two-level namespace against the SDK's `.tbd` stubs, so a symbol missing on iOS 15
  is a *link* error here. (Linking is not proof the symbol exists on iOS 7 - 14.)
- **Sign**: Procursus `ldid` 2.1.5 (SHA-1 + SHA-256 code directories, DER entitlements, which iOS 12+ expects). It must be
  installed as **`ldid-procursus`** on PATH (or `$LDID_REAL`), *not* as `ldid`, because Theos prefers a PATH `ldid` over the
  shim and would then re-sign the armv6/armv7 slices with it too. Build: `git clone --recursive
  https://github.com/ProcursusTeam/ldid && make` (needs `libplist-devel`, `openssl-devel`). `toolchain/bin/ldid` signs
  armv6/armv7 slices itself and hands only the arm64 slice to it. `lipo` builds the fat file as before.


## Layout

```
src/                 app sources (prefix TP)
  TPAppDelegate, TPRootController   app shell: tabs, mini player, Now Playing sheet, remote-control events
  TPControllers                     Songs / Albums / Artists / detail / Settings + A–Z index strip
                                    Albums = header (title+search) | section 0 shelves row | section 1 controls row
                                    (sort bar, grid/list) | library sections; search swaps to one results section
  TPHistory                         play counts + recent albums (NSUserDefaults) for the Albums shelves
  TPNowPlaying                      full-screen player + Up Next queue
  TPLockScreen                      MPNowPlayingInfoCenter (title/artist/album/cover/position), iOS 5+, MediaPlayer via dlopen. Square cover only: baking rounded corners (alpha) in was tried, iOS 9.3.5 flattens the transparency to white
  TPThemeData.h                     the built-in themes: one `static const` block per theme (colours by TPColorID). To add a
                                    theme, add a block there; Settings -> Theme lists whatever is in the table.
  TPViews, TPTheme                  flat self-drawing list rows, grid, scrubber, tab bar, vector icons (cached), TPProgressBar
                                    (scan progress: top strip in TPRootController, Settings row, empty state; TPLibrary.scanCount/scanTotal)
  TPLibrary, TPModels               background scan, binary-plist cache, track/album/artist indexes
  TPArtwork                         off-main-thread thumbnails (ImageIO), disk JPEG cache, NSCache
                                    + album-grid "cards" (rounded cover + title + artist pre-rendered at display size)
                                    + "small" art for list rows and shelf tiles (baked rounded/circle, alpha)
  TPPlayer                          what the UI talks to: mirrors the queue as TPTrack objects, talks to the core
                                    (+serviceInstalled = LaunchDaemons plist present = a 2G; Settings adapts)
  TPPlayerCore                      the real player (queue, shuffle/repeat, session, interruptions) on file paths
  TPEngines                         TPPCMEngine (decode thread -> ring -> AudioQueue) + sources: Opus, ExtAudioFile (MP3)
  TPIPC                             UNIX-socket request/response (binary plists) between app and service
  tp_opusfile.c                     Ogg Opus reader / seek / tags (plain C); also owns the Vorbis-comment parser FLAC reuses
  tp_mp4opus.c/.h                   Opus-in-MP4 (M4A) reader: sample tables, packet iterator, seek; plain C, host-testable
  tp_flac.c/.h                      FLAC reader: wrapper around dr_flac (tags, cover, s16 read, seek), plain C, host-testable
daemon/main.m        tempod, the background player service (core + IPC server, no UIKit)
  TPID3, TPTags                     ID3 reader; format dispatch for tags + artwork
third_party/opus/    libopus 1.6, decoder-only subset, fixed-point (config.h is hand written). BSD, keep COPYING.
third_party/dr_flac/ dr_flac.h single header (mackron/dr_libs, public domain / MIT-0; was 0.13.5 "TBD" head when vendored).
                     Built only from src/tp_flac.c with DR_FLAC_NO_OGG/_NO_WCHAR/_NO_SIMD (no NEON paths: ARM mode, armv6 too).
Resources/           Info.plist, icons + launch images (tools/make_icons.py, PIL): one per iPhone screen size, listed in
                     Info.plist UILaunchImages (without one for its size iOS runs the app zoomed / letterboxed)
entitlements.plist   armv7-only entitlements (see ldid above); kept out of Resources/ so it is not bundled
layout/DEBIAN/       postinst (music folder, per-device service enable/remove, uicache), prerm
```

Music folder on device: `/var/mobile/Media/Music` (+ app `Documents`). App is installed to `/Applications/Tempo.app`
and runs as `mobile`, unsandboxed.

## Themes

Three themes today (Apple Music Dark = the original look, Apple Music Light, Frutiger Aero); the design allows many more
at no cost.
- Colours live in `TPThemeData.h` (plain const C data, no allocation until used). A theme's `UIColor`s are built the
  first time it is selected and kept; the active palette is one pointer, so `[TPTheme background]` etc. stay an array
  lookup. Nothing re-colours itself at runtime: views read colours when built, as before.
- Never hardcode a colour in views: use a `TPColorID` token (add one to the enum + every theme block if a new role is
  needed). Allowed exceptions: white on the accent colour (buttons), black dimming overlays on covers, the choice-sheet scrim.
- Switching (`+selectThemeAtIndex:`) saves `TPThemeID` in NSUserDefaults and posts `TPThemeDidChangeNotification`;
  `TPRootController -themeChanged` throws the whole UI away and rebuilds it (snapshot cross-fade, reopens Settings -> Theme),
  and `TPArtworkStore -themeChanged` drops the album cards (they bake background/text colours in). `+generation` lets the
  card worker discard a render that was started under the previous theme.
- Per-theme non-colour settings: status bar style, scroll indicator, keyboard appearance, how the cover tint becomes a
  backdrop (`glowScale/glowAdd` Now Playing + album page, `blurScale/blurAdd` artist page), the Play/Shuffle pill radius, and
  `gloss` flags (`TPGlossButtons/Bars/Tracks/Orbs/Covers/Headers`). Glass is pre-rendered once into small cached bitmaps
  (`glossImageSize:`, `glassBarSize:`, `tubeWidth:`, `orbIcon:`, `bandHeight:`, `selectionSize:`, `coverGlossSize:` in TPTheme.m)
  and only blitted when drawing; flat themes never touch it. Cover shine is baked into covers on the worker threads
  (`bakedArt:`, album cards), so the caches are dropped on a theme switch.
- The launch images (Resources/) are dark only; they cannot follow the theme.
- Unverified on a device, like everything here: the iOS 7+ status bar style switch (`preferredStatusBarStyle` + `setStatusBarStyle:`).

## Touch and animation notes

- Every list / page uses `TPTouchTableView` / `TPTouchScrollView` (TPViews.m): they switch off `delaysContentTouches`, so
  buttons and tiles inside scrolling pages react at once, and return YES from `touchesShouldCancelInContentView:` so a drag
  that starts on a UIControl (shelf tiles, buttons) still scrolls. Use them for any new scrolling view.
- Do not schedule timers with plain `performSelector:afterDelay:` for anything that must run while a list is coasting: the
  run loop is in tracking mode then. Pass `inModes:` with `NSRunLoopCommonModes`.
- The Now Playing slide rasterizes the sheet and the page under it for the duration of the animation
  (`setSlideRasterized:`), after a ~70 ms pre-roll with the sheet parked 1 pt on screen so the bitmaps exist before it moves.
  The scrubber timer starts only when the slide has finished.

## Background playback (tempod, iPod touch 2G only)

iPod touch 3G and later multitask and keep audio going natively (`UIBackgroundModes` audio + the in-process core), so
there the package does not keep the service. The iPod touch 2G cannot multitask: pressing Home quits the app. So on the 2G playback lives in **tempod**, a launchd job
(`layout/Library/LaunchDaemons/com.ios4music.tempod.plist`, runs as `mobile`, `RunAtLoad` + `KeepAlive`,
binary `/usr/libexec/tempod`, log `/var/tmp/tempod.log`) that owns a `TPPlayerCore`. The app's `TPPlayer` sends
commands over `/var/tmp/com.ios4music.tempod.sock` (see `TPPlayerCore -handleCommand:` for the protocol) and polls
`state` once a second; revisions (`trackRev/queueRev/stateRev`) drive the usual UI notifications. On launch the app
adopts whatever the service is already playing. If the service is missing or stops answering, `TPPlayer` falls back to
an in-process `TPPlayerCore` (same dispatcher, no socket), so the app always works. Settings -> "Play in Background"
switches it off (applies on next launch).

Rules: the app must never touch the audio session in service mode (a second active playback session would interrupt
the daemon). Only code reachable from `daemon/main.m` (`SHARED_FILES` in the Makefile) may be used there: Foundation +
AudioToolbox only, no UIKit. Not possible with this design: headset/lock-screen controls while the app is closed.
Debug on device: `launchctl list | grep tempod`, `cat /var/tmp/tempod.log`, `killall tempod` (launchd restarts it).

## Code conventions / constraints

- **Manual retain/release, no ARC, no blocks, no ObjC literals.** Explicit `@synthesize`. Deployment target is
  **iOS 4.0** — only use APIs available on 4.0–4.2.1 (iPod touch 2G cannot go past 4.2.1). Check availability
  before using anything from the 4.3 SDK headers.
- Performance matters (ARM1176 @ 532 MHz, 128 MB): draw rows in one `drawRect:`; no blur/shadow/masks on moving
  views (rasterize static layers); decode artwork off-thread at thumbnail size; timers only while visible;
  keep decode/IO off the main thread; bounded caches that purge on memory warnings.
- Album grid, list rows and shelf tiles must stay plain bitmap blits: no clip paths, no image scaling, no string
  drawing for covers in `drawRect:` (list-row and shelf art come pre-baked from `smallForAlbum:size:circle:`).
  Never resize `table.tableHeaderView` while the user types in the search field: it drops the keyboard. Anything that
  appears/disappears with search is a table section instead. `TPArtworkStore cardForAlbum:side:` renders those cards on the worker thread; the request
  queue is capped (oldest dropped) so a fast flick never leaves the worker busy with covers that scrolled away.
- Threads: library scan and artwork run on worker threads and publish to the main thread with
  `performSelectorOnMainThread`. `TPTrack.albumRef` is an unretained pointer cleared in `applyIndexes:`.
- Never tear down an `AVAudioPlayer` inside its own delegate callback (see `engineFinished` hop).
- Adding a format: `TPIsSupportedExtension` (TPLibrary.m), a `TPAudioEngine` implementation, a `TPPCMSource` in `TPEngines.m` + `TPNewEngineForPath`, reader branches in `TPTags.m`.
  FLAC was added exactly this way (`TPFlacSource`, `TPPathIsFlac`).

## Verification

The build machine has no device or simulator. The app has been run on an iPod touch 2G (iOS 4.2.1) and an iPod touch 5G
(iOS 9.3.5); the 3G and 4G are untested. Gapless Opus was confirmed on a device; FLAC has only been checked on the host.
What can be checked statically:

```sh
B=.theos/_/Applications/Tempo.app/Tempo
python3 tools/verify_binary.py $B armv6,armv7   # slices + signature hashes (entitlements only in armv7)
file $B                                   # universal binary, 2 architectures
llvm-objdump --macho --universal-headers $B
# per slice (extract with ios4ld.fat_slices) :
llvm-objdump --macho --objc-meta-data S   # class/method metadata must parse (checks relocations)
llvm-objdump --macho --bind --rebase S    # imports resolve to the right dylibs
llvm-objdump --macho -d S | grep -E '\b(movw|movt|dmb|sdiv|udiv)\b'   # armv6: must print nothing; armv7: no sdiv/udiv
```
Remaining risks on the untested 3G / 4G: iOS 5-9 acceptance of a fake-signed, non-PIE, `LC_UNIXTHREAD` executable and
of the hand-made entitlement blob; the iOS 7+ sandbox for an app in `/Applications`; ObjC/AudioToolbox behaviour changes
between iOS 4 and 9. If a device refuses to launch the app, start by running the binary over SSH and reading syslog.

The Opus reader/seek/tag/picture code is plain C and was tested on the host against real `.opus` files with system
libopus and under ASAN (`src/tp_opusfile.c` + a small harness); the vendored fixed-point libopus was compiled for x86
and compared with `opusdec` (rms diff ~ -60 dB). MP3 duration logic was cross-checked with `ffprobe`.
Compile new sources with `-Wall -Wextra` manually (the Makefile uses `-w` because of libopus).

## Gapless playback (Opus and FLAC)

When an in-order run of Opus tracks (or of FLAC tracks) plays (shuffle off, not repeat-one, next queue entry follows the
current one, both `.opus` or both `.flac`), `TPPlayerCore -updateGapless` has the engine pre-open the next file (`-prepareNextPath:`). `TPPCMEngine`'s
decode thread then carries on into it when the current track is decoded (`ringCount <= kSwapFrames`), in the same ring and
AudioQueue: no engine reload. Buffers never straddle the boundary (`bndInRing`/`bndAbs`); when the last old frame has
*played* (`consumed - queued >= bndAbs`) the engine rebases its clock (`trackBase`) and fires the advance action, and the
core moves `orderPos` on (`advanceGapless`, which re-checks the path in case the order changed). Anything else (MP3, a format change,
shuffle, other channel count, seek during the last fraction of a second, a very short track) simply falls back to the
ordinary reload at the end of the track. Opus pre-skip/end trim already make the cut sample-exact; FLAC has no encoder delay, so it is exact by nature. A TPPCMSource opts in with `supportsGapless`.
The ring/boundary arithmetic was checked with a line-by-line model under random thread interleavings (not the real
code, which needs AudioToolbox); the real hand-over works on an iPod touch 5G for Opus.

## Known gaps / ideas

No playlists; gapless only for Opus and FLAC (not MP3); Opus is stereo/mono only (no multichannel);
`.ogg` Vorbis not supported; FLAC is mono/stereo only, deeper than 16 bit is truncated (no dither); ReplayGain tags ignored; no landscape. AAC/M4A are the likely next format.
FLAC: decoding was checked on the host (wrapper built with ASAN/UBSAN against `flac`/`ffmpeg` files: bit-exact 16/24-bit,
mono, seeks with and without a seek table); the ARM builds are checked statically only, like everything else.
