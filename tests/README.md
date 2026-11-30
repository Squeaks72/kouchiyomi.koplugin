# Tests

These need neither KOReader nor a server -- they run the previous-chapter
search, the "where am I in this series?" lookup, the finished-chapter retention
rule, the spread-rotation and two-page rules, the 18+ decision and the statistics match
against stubs:

```sh
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/prev_chapter.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/series_position.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/series_catchup.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/avif.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/bookorbit_widget.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/cleanup.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/rotation.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/dualpage.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/adult.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/stats.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/history.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/listing.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/scope.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/hidden.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/scope_browser.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/tapzones.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/sleepscreen.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/menu_pin.lua
cd /path/to/kouchiyomi.koplugin && lua5.1 tests/shuffle.lua
```

`tests/zip_verify.lua` (the CBZ check behind the chapter-rescue dialog) needs LuaJIT for the `bit` library:
`KOUCHIYOMI_DIR=. /path/to/koreader/luajit tests/zip_verify.lua`.

The rest run with KOReader's own LuaJIT from an extracted KOReader install (the
Linux AppImage works: `./koreader.AppImage --appimage-extract`), against a live
Uchiyomi server. They create and remove bookmarks and a silent no-op progress
write on the first chapter of the first "blame" search hit; nothing else is
changed.

```sh
cd <koreader dir>   # the folder holding luajit, reader.lua, frontend/, common/
KOUCHIYOMI_DIR=/path/to/kouchiyomi.koplugin \
UCHI_URL=https://your.uchiyomi UCHI_TOKEN=uy_... UCHI_USER=you UCHI_OPDS=<opds token> \
./luajit /path/to/kouchiyomi.koplugin/tests/api_live.lua

KOUCHIYOMI_DIR=/path/to/kouchiyomi.koplugin UCHI_URL=... UCHI_TOKEN=uy_... \
./luajit /path/to/kouchiyomi.koplugin/tests/bookmarks_live.lua
```

`emulator_patch.lua` is a KOReader user patch (drop it in
`<data dir>/patches/2-kouchiyomi-test.lua`, with the plugin installed and
configured) that drives the real KOReader UI headlessly:
browse → download → open → bookmark both ways → progress both ways → stream.
Run KOReader with `SDL_VIDEODRIVER=dummy` and read the `KTEST` lines in the log.
