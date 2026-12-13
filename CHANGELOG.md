# Changelog

## 0.41.0 — 2026-12-12
- **Each series can choose how its chapters open.** Hold a series (or use Series actions in the reader) and pick
  "Chapters: ...": follow the settings, always download, always stream, or ask every time. The choice beats both
  the "When tapping a chapter" setting and "Stream 18+ library chapters", so an 18+ series can be kept on the device
  (read-ahead included, and the "remove downloaded 18+ chapters" clean-up leaves it alone), and an ordinary one can
  be streamed only. A downloaded 18+ chapter still gets the covered sleep screen and the statistics clean-up, but
  it is a file on the device like any other, so it shows in KOReader's history and file browser.

## 0.40.0 — 2026-12-12
Finding something to read, from the same audit.
- **"New chapters" is now what is actually new.** It is Uchiyomi's own Updates list in one request: the favourites
  with chapters added since you last looked, newest first, with "+N new" and how long ago. Tap opens the first
  unread chapter. The old view (every favourite with anything unread, a request per favourite) is still there as
  "Unread in favourites".
- **A series opens with a "Continue" card on top.** It is the chapter you are part-way through, or the next unread
  one, so a long series no longer means paging through a list to find your place. There is no card for a series you
  have not started (the list starts there anyway) or have finished.
- **Discover:** a new home tile with the rest of Uchiyomi's Home (Pick back up, Hidden gems, Most popular, Recently
  added, Recently updated). It comes from the home answer already fetched, so it costs no extra request.
- On the BookOrbit board, tapping a **New episodes** card opens the new chapter instead of the series page.

## 0.39.0 — 2026-12-12
Reading and speed, from the same audit.
- **Page turns no longer wait for the network.** Every fifth turn sent progress before the new page was drawn (up
  to the request timeout on weak Wi-Fi). It now goes two seconds after the page is on screen, and never retries the
  offline queue from a page turn.
- **The next chapter opens sooner.** The chapter read-ahead already named is used instead of asking again, and
  closing the finished chapter no longer re-sends the completion it just sent.
- **Fixed a crash when a chapter finished downloading after you had moved on.** "Waiting for Ch. N to finish
  downloading" could open the chapter on a reader that had closed. It now opens on whatever is on screen, there is
  one wait per chapter, and tapping the message stops waiting (it used to open the chapter minutes later anyway).
- **Waking the Kobo no longer fires dozens of requests.** A chapter Uchiyomi confirmed as read when you finished it is
  removed without asking again when its grace period ends, and at most five are asked about per pass.
- Streamed chapters: a full e-ink refresh every few pages, following KOReader's own "Full refresh rate" (ghosting
  used to build up for the whole chapter); swiping sideways turns the page, following the reading direction; tapping
  the top strip shows the controls (and Shuffle's "Different series") even with a custom tap-zone width.
- **Plugin updates are safe to interrupt.** An update is pinned to one commit (it used to read each file from the
  moving branch), downloads without using up GitHub's hourly limit, checks every file's size, forces each one to the
  card, and installs at the next KOReader start before any of the plugin is loaded, so a session never runs half old,
  half new. An interrupted install finishes at the following start.

## 0.38.0 — 2026-12-12
From a full audit of the plugin. This release is about not losing or corrupting anything.
- **A streamed chapter never opens on top of another chapter any more.** The reader goes back to the home screen
  first. The chapter left underneath used to stay alive: closing the stream showed it (often on its last page, so the
  next tap moved that series on), and its sleep and Wi-Fi handling kept pushing its progress and opening its
  catch-up. Closing a streamed chapter now lands on the home screen.
- **Bookmarks are no longer deleted by mistake.** The merge read Uchiyomi's bookmark list as complete, but the server
  caps it at 500 and hides 18+ marks unless asked; marks missing from it were removed from the device. Bookmarks are
  now asked for per series, and a list that may be cut short never removes anything. A chapter downloaded again
  starts from the server's marks instead of sending deletes for the old file's.
- **Progress only reports reading you did.** Closing a chapter or putting the Kobo to sleep sent its page even when
  nothing had been turned since it opened, which could overwrite a newer page from the phone, or mark read a chapter
  left on its last page. A chapter once finished in KOReader is no longer sent as "read, last page" on every push,
  and marking it unread on the phone now sticks on the Kobo too.
- **"Open at page N" belongs to one file.** A page asked for (a bookmark, the previous chapter's last page) could
  wait and land on whatever opened next, even a novel. Tapping a bookmark in the chapter already open just turns to it.
- **Settings that were saved but never read back now load** (the sleep-screen stash after a crash in an 18+ chapter,
  Keep reading removals, the library cache, the updater's records). All plugin instances share one settings table, so
  a delayed save from the file manager can no longer overwrite what the reader just recorded.
- **Background lookups no longer clear "+N new".** Looking a series up for a download or an 18+ check marked its new
  chapters as seen on the server; only opening the series does now.
- Offline progress: one request per chapter instead of two, and a chapter the server no longer has is dropped
  instead of retried on every fifth page turn forever.
- A download that cannot be moved into place is reported as failed, not recorded as on the device.
- Streaming: no answer from the server at the end of a chapter is no longer "the last chapter" (the next chapter
  read-ahead already knows is offered); closing on the last page leaves instead of opening the next chapter; tapping
  outside the chapter-end card no longer leaves forward turns dead; no cover is saved to disk from a streamed chapter.

## 0.37.1 — 2026-12-11
- **Fixed: opening a streamed chapter could land you in a different series** (tapping Rosen Garten Saga "opened"
  Dorohedoro). A swipe down, or any multi-finger swipe, closed the streamed chapter and showed the chapter open in
  the reader underneath, often on its last page, so the next tap went on to that series' next chapter. In a streamed
  chapter a swipe down now shows the viewer's controls (Close is there), and a multi-finger swipe does nothing.
- While a streamed chapter is on screen, waking the device or reconnecting no longer offers (or opens) "Uchiyomi
  left off further on" for the chapter underneath. Asking by hand still works.

## 0.37.0 — 2026-11-30
- **Shuffle read asks which library**: all of them or one, with your last choice first. The choice holds for the whole
  read, both for "Different series" and when a series ends. With all libraries, "Different series" stays in the library
  of the series you are leaving, as before. Hidden libraries are not offered; 18+ ones only while 18+ is listed.
- Fixed: at the end of a series the next pick could be that same series.
- Needs the matching Uchiyomi server update.

## 0.36.0 — 2026-11-30
- **Shuffle read.** A random series, opened where you left off (a finished one from its first chapter), read on to its
  end, then another. Start it from the Uchiyomi home list, the menu-bar icon, or the gesture action "Uchiyomi: shuffle
  read". Unread series come first.
- **Different series**: at any point, jump to another series of the same library, read or unread. It is in the menu-bar
  icon while shuffling, in the middle-tap of a streamed page, and as the gesture action "Uchiyomi: shuffle to a
  different series" (bind it to a corner for one tap).
- Opening a chapter from the browser, or Stop shuffling, ends it. Hidden libraries are never picked.
- Needs a Uchiyomi server with Shuffle read.

## 0.35.1 — 2026-11-28
- **Fixed: a downloaded chapter could turn into an empty file and refuse to open** ("No reader engine for this file
  or invalid file"; Chainsaw Man 127). The Kobo's storage is FAT, and a chapter written shortly before the device
  froze or was reset could come back as a 0-byte file with its sidecar gone. Downloads are now forced to the card
  as they finish (file and folder), every write is checked (a full card is now a failed download, not a short file),
  and a finished download is checked to be a whole zip before it is kept.
- **Self-healing:** an empty or damaged chapter already on the device counts as not downloaded. Opening it, the
  next-chapter flow, the previous chapter and reading ahead all download it again instead of handing KOReader a file
  it cannot open.
- The "chapter won't open" report now carries the file's modification time, any other empty chapters on the device,
  and the right part of crash.log (the newest lines, plus the lines about that chapter, KOReader starts and sleeps).

## 0.35.0 — 2026-11-28
- **"Chapter won't open" rescue.** KOReader says "No reader engine for this file or invalid file" both when the file
  is broken and when anything crashes while the reader is opening, and the real reason only goes to crash.log. Now,
  when one of your Uchiyomi chapters fails to open, the reason is caught (the error and where it happened, or the
  reading engine's own complaint), and when you are back in the file browser a dialog says what went wrong, checks
  whether the file is a whole zip, and offers:
  - **Send report to Uchiyomi**: the error, the file check, the chapter's settings, the plugin's diagnostics and the
    end of crash.log, saved as notes on the series (each starts with "[kouchiyomi report"), so it can be read on the
    server without plugging the Kobo in;
  - **Download again**, or **Download without joining spreads** (the server's file as it is, the two halves of a
    split spread as two pages), opening the chapter when it lands;
  - **Stream it**, **Details** (the full report on screen), **Forget it**.
  The same dialog is under Tools > Uchiyomi > Chapter won't open..., for the last failure, or the chapter that is
  open when there is none.

## 0.34.1 — 2026-11-22
- Fixed: reaching the end of a chapter failed with "attempt to index global 'Whole'" (from 0.33.0), so the next-chapter
  prompt never came up.

## 0.34.0 — 2026-11-22
- **"Uchiyomi is further ahead" now looks and works like BookOrbit's progress prompt.** When you open a chapter and
  Uchiyomi has you further on, a sheet comes up over the page: the series cover, a chip saying so, a card with both
  places (this device and Uchiyomi, with the device it was read on and how long ago, e.g. "Ch. 17, page 3 of 22,
  Pixel 8, 2 h ago"), **Jump to Ch. 17** and **Stay here**, and the setting that asked one tap away. Closing it any
  other way counts as Stay, as in BookOrbit.
- Made for manga, where the other place is usually **a different chapter**, not a later page: both places are named by
  chapter and page, the button names the chapter it opens, and a note says how far on it is and how it will open ("5
  chapters ahead. It is not on this device yet and will be downloaded." / "will be streamed" / "is on this device").
  The same sheet answers a later page within the open chapter ("Jump to page 14").
- After a silent jump to Uchiyomi's page, a toast says where you are now ("Now at page 14, from Uchiyomi").
- The Uchiyomi icon's sheet while reading has **Jump to where Uchiyomi left off**; asked by hand in the chapter
  Uchiyomi is already on, it checks that chapter's page instead of just saying so.
- Without BookOrbit installed the plain KOReader dialogs are used, as before.

## 0.33.0 — 2026-11-11
- **Whole chapters only.** Tools > Uchiyomi > Whole chapters only: chapters numbered 12.5, 7.1 and the like are passed
  over. Next and previous chapter, reading ahead, "Jump to where Uchiyomi left off", the next unread chapter and a
  series' chapter list all skip them. Nothing changes on the server or in your other Uchiyomi apps (and the server's
  own unread and new-chapter counts still include them). A fractional chapter that is already open or downloaded keeps
  working. Off by default.

## 0.32.0 — 2026-11-06
- **Hide libraries on this device.** Tools > Uchiyomi > Hidden libraries: tick a library and it is left out of search, All
  series, Recently updated, the Libraries list, Keep reading and the rest of the home screen, favourites, your lists,
  bookmarks and the BookOrbit widgets. Nothing changes on the server or in your other Uchiyomi apps. Chapters already
  downloaded stay under Downloaded chapters, and a chapter you have open keeps working and syncing.

## 0.31.0 — 2026-11-06
- **Three more BookOrbit home screen widgets.** *New episodes*: your favorites with new chapters and how many ("+3 new").
  *On this device*: series with unread chapters already downloaded ("2 ready"), which opens the next one and works with
  no network at all. *Continue manga*: a small tile (sizes M, S, W) with the manga you are on, its chapter and page, and a
  progress bar.
- **The Keep reading widget says where you are**: "Ch. 235 · p. 8" under the series.
- Tapping a chapter on these widgets opens it at that page, unless this device has already read further.
- Opening the add-a-widget sheet no longer downloads covers for rows that are not on the board.

## 0.30.0 — 2026-11-06
- **More Uchiyomi rows as BookOrbit home screen widgets**, next to Keep reading: Pick back up, Your favorites, Recently
  updated, Recently added, Most popular and Hidden gems. Tapping a Pick back up cover opens that chapter; tapping any
  other opens its series in the Uchiyomi browser. Only rows placed on a board fetch covers.
- A widget's new data is no longer lost when a toast or dialog is over the board at that moment: the board redraws once it
  is back on top. Until now its tile stayed as it was until something else redrew it.

## 0.29.0 — 2026-11-06
- **A Keep reading widget for BookOrbit's home screen.** With BookOrbit installed, hold the board to edit it and add
  "Keep reading" from the Library tab (sizes L and XL): your Uchiyomi Keep reading row as covers with the series beneath,
  plus buttons for the Uchiyomi browser and settings. Tapping a cover opens that chapter, from the device if it is there,
  otherwise as "When tapping a chapter" says. The row is saved on the device, so it draws at once and offline, and it
  updates after the board is up. 18+ never appears on it. It is added from kouchiyomi, so BookOrbit updating does not
  remove it.

## 0.28.2 — 2026-11-06
- **Chapters with AVIF pages open.** KOReader cannot decode AVIF, so such a chapter failed with "No reader engine for
  this file or invalid file", and a stream showed blank pages. Those pages now come from the server re-encoded as
  WebP or JPEG, downloaded or streamed. A chapter an earlier version already downloaded like that is removed once, at
  the next start, and downloads readable the next time it is tapped.

## 0.28.1 — 2026-11-05
- **Being several chapters behind Uchiyomi now offers the chapter you actually reached**, not the last page of the one
  that is open. Three causes: Wi-Fi coming up under an open chapter (waking the device, or a chapter opened offline)
  only ever asked about that chapter; the series position came from the newest history entry, which this device's own
  writes could take over, so one jump to the end of a chapter hid the real position; and finishing the newest chapter
  there is counted as having no position at all. The position is now the furthest chapter with progress in the series'
  chapter list, which also works for a series read long ago or in an 18+ library.
- "Stay here" now holds for that position across the series until KOReader restarts, instead of asking again from the
  next chapter, or offering the end of this chapter the next time it opens.

## 0.28.0 — 2026-10-28
- **A chapter's title no longer leads with its series.** Uchiyomi can now name its files "Blue Box - Chapter 211" (its
  SERIES_IN_NAMES setting), and the title it answers with is that file name. Under a "Blue Box" heading that is noise,
  and it made every chapter list a subtitle ("Blue Box - Chapter 211" under "Ch. 211"). The series is now taken off the
  front wherever a chapter's title is shown or used: the chapter lists and the end-of-chapter card, the name a downloaded
  file gets (back to `Chapter 211.cbz` in the series folder), the title written into a downloaded chapter's sidecar,
  and the Downloaded list. A chapter already on the device under the full name still counts as downloaded and is
  still matched to its book. Titles that do not lead with their series ("Chapter 211", "Ch. 5 - The Storm",
  "Chapter 12 - Part 2") are left exactly as they were.

## 0.27.1 — 2026-10-26
- Uchiyomi being further along in the series is now asked about once: tapping "Stay here" no longer brings up a
  second "further along, jump to page N?" prompt for the open chapter.

## 0.27.0 — 2026-10-23
- **A chapter of a series in an 18+ library is always streamed**, never downloaded (Settings > Reading > "Stream 18+
  library chapters", on by default; off restores the ordinary "When tapping a chapter" for them). Only the LIBRARY
  decides, not the age rating or a per-series override. It applies wherever a chapter is opened for you: tapping one
  in the browser, the end-of-chapter next chapter, going back a chapter, and series catch-up; read-ahead fetches nothing
  for such a series. A series not seen yet counts as not 18+ until it has been (its library is then remembered, so
  it works offline).

## 0.26.0 — 2026-10-23
- A four-way open mode for 18+ chapters (same / download / stream / ask). Replaced one version later by the simpler
  library rule in 0.27.0; its setting is ignored.

## 0.25.0 — 2026-10-23
- **An Uchiyomi icon in KOReader's top menu bar** (reader and file browser; Settings > Layout > "Uchiyomi icon in the
  top menu bar" turns it off). Like BookOrbit's, it is a tab that acts as a button. In a chapter it opens a sheet:
  Series page, Library (named), Browse Uchiyomi (home, new chapters, favourites, bookmarks, libraries, search,
  downloads), Previous chapter, Mark read and go to next chapter, Right-to-left page turning, Rotate screen, Sync
  progress now, Add to / Remove from favourites, Add to list, More series actions. Elsewhere it lists the browser's
  sections. The series is looked up with short timeouts and only when online; opening the sheet never waits on Wi-Fi.
  It shares the order files BookOrbit keeps (`reader_menu_order.lua`, `filemanager_menu_order.lua`) without fighting it:
  an existing file is edited in place, BookOrbit's generated-file marker is dropped so it stops rewriting it, and our
  tab goes just before BookOrbit's.
- **A fuller hold menu on every series thumbnail**, shared with the series page's "Series actions...": Continue
  reading, Download next unread chapters, Add to / Remove from favourites, **Add to list** (or a new list), Mark all read
  / **unread** (one request for the whole series instead of one per chapter, then the downloaded copies follow),
  Series info, Open library, **Delete N downloaded chapters from this device**, Check for new chapters, Monitor / Stop
  monitoring, and **Remove from library**. The view follows: a removed series leaves the list on screen, and unfavouriting
  from Favourites drops it from Favourites.
- **Remove from library** hides the series on the server (files, progress and favourites stay; Admin > Library puts it
  back). It, Check and Monitor are admin-only routes, which this device's read + write token is refused on purpose. They
  try the token first, and on a refusal ask for the admin password (and a 2FA code if enabled), use the 15-minute session
  it returns for as long as it lasts, and keep it in memory only: nothing admin-scoped is stored on the device.
- Hold a chapter anywhere outside its series (new chapters, bookmarks, history, Keep reading > More...) and Open series /
  Series actions are there too.

## 0.24.0 — 2026-10-21
- **Tap zones get a page of their own, with pictures.** With BookOrbit installed, Settings > Reading > Tap zones opens a
  BookOrbit-styled page: one card for right-to-left and one for left-to-right, each with a drawing of the screen
  showing where a tap goes forward ("Next") and back ("Back") and a Natural / Left / Right control for the side, then a
  segmented control for the width of the next-page zone (Default, 25-75%). Every choice redraws the pictures at once
  and applies to the chapter you have open. Without BookOrbit the same choices stay plain radio rows.

## 0.23.0 — 2026-10-21
- **Tap zones (Settings > Reading > Tap zones).** Choose which side of the screen turns the page forward, separately
  for right-to-left (manga) and left-to-right chapters -- natural (left for manga, like KOReader), left, or right -- and
  how much of the screen turns forward (25-75%, or KOReader's own sizes). It applies to downloaded chapters (through
  KOReader's own tap zones, so nothing else about them changes; left alone, they keep whatever zone layout you set in
  KOReader) and to streaming.
- **Fixed: streaming ignored right-to-left taps.** The streaming viewer always treated its left third as "previous",
  so on a manga the left side did not go forward. It now follows the chapter's reading direction, like a
  downloaded one: left is next for right-to-left, right is next for left-to-right.

## 0.22.1 — 2026-10-21
- **No setting is cut off with "…" any more.** Checked by walking every settings page at three screen widths (1264, 1072
  and 758 px) and logging each piece of text the widget had to shorten: a long value (the repository, the tokens) now
  sits on a second line under its label instead of beside it, and the long names were reworded, with the detail moved
  to the info button: "OPDS token: not set", "Read ahead: 1 chapter(s)", "Delete chapters once marked read",
  "Reconcile downloads when Wi-Fi connects", "Sync count in the reader footer", "GitHub token: none".

## 0.22.0 — 2026-10-21
- **Settings in BookOrbit's style.** With BookOrbit installed, the settings (from the browser's sliders button and
  from BookOrbit's manga widget; Tools > Uchiyomi keeps KOReader's own menu) are now a BookOrbit page: a header with Back and the version, rows grouped into outlined cards under small headings, switches for on/off
  options, radio dots for pick-one lists (open mode, page turning, the list the browser is limited to ...), a value on
  the right of rows like "Server" or "Storage cap", chevrons for submenus, and an info button where a setting has
  explanatory text. Long lists page with arrows or a swipe. It draws the same tree as before, so every setting and
  behaviour is unchanged; without BookOrbit, or with Layout > "BookOrbit-style settings" off, the plain touch menu from
  0.21.2 is used.

## 0.21.2 — 2026-10-21
- **Settings opened from the browser or from BookOrbit's home screen now work like Tools > Uchiyomi.** Both handed the
  settings tree to KOReader's plain list widget, which knows nothing of how that tree is built: it never opens a
  submenu that is built when tapped (so Server / Reading / Sync / Downloads / ... did nothing and then closed the
  sheet -- 0.21.1 patched that for the browser only), closes after every toggle, and shows no ticks. The sliders button
  in the browser now opens a real KOReader touch menu (`uchi/settings_sheet.lua`), and `menu:showSheet()` is there for
  anything else that wants the settings. A caller that still feeds the rows to a plain list -- BookOrbit's manga widget
  does -- gets its tapped submenu row opened in that same sheet instead of nothing.

## 0.21.1 — 2026-10-21
- **Fixed: every settings submenu was unreachable from the new BookOrbit-styled browser/home screen.** The settings
  sheet opened from there is a plain stock menu, which (unlike the TouchMenu the regular Tools > Uchiyomi entry uses)
  never resolves a lazily-built submenu on tap -- so tapping Server/Reading/Sync/Downloads/Home screen lists/Layout/
  Plugin update did nothing and then closed the whole sheet. Settings via Tools > Uchiyomi was never affected.

## 0.21.0 — 2026-10-21
- **A BookOrbit-styled browser and home screen, when BookOrbit is installed.** The Uchiyomi browser and chapter lists
  are drawn with BookOrbit's own primitives instead of stock KOReader widgets: a home screen with a search bar, Keep
  reading and your chosen lists as horizontally-paged cover shelves, and Browse as a grid of icon tiles, plus grid
  cards everywhere a thumbnail-and-title-beside-it list row used to be. Entirely optional and detected at runtime
  (`uchi/ui_theme.lua`) -- without BookOrbit installed, nothing changes: the original stock-widget browser
  (`uchi/list_menu.lua` / `uchi/grid_menu.lua`) still renders exactly as before. New either way: "Choose home screen
  lists" reachable directly from Browse (as well as Settings), a settings shortcut in every header of the new
  browser, and holding a Keep reading card for quick actions -- remove it from the row without marking it read, or
  mark read (which advances the card to the series' next unread chapter instead of just dropping it). Settings itself
  is still the stock menu either way; only the browser and home screen are restyled so far.

## 0.20.0 — 2026-10-21
- **18+ chapters follow the ordinary open mode again.** The "Stream 18+ chapters, never download them" restriction is
  gone, with the once-after-upgrade sweep that deleted 18+ downloads: an 18+ chapter streams or downloads (and reads
  ahead) exactly as any other, per Settings > open mode. Nothing is deleted any more unless you ask, with
  "Remove downloaded 18+ chapters now". Kept, because they never depended on streaming: 18+ stays out of lists unless
  you turn on "Show 18+ in search and lists", and the sleep screen is still covered while an 18+ chapter is open
  (Settings > "Keep 18+ off the sleep screen").

## 0.19.0 — 2026-10-20
- **Browse only the series of one list.** Settings > "Only browse series in a list": pick Favourites or any of your
  Uchiyomi lists, and All series, Recently updated, a library's series and search show only the series in it instead of
  everything the server holds. The list is read once (cached ten minutes) and those views are cut from it here --
  filtered by library or search text, ordered by title or last update, paged as usual -- so the server is not asked for
  the whole catalogue at all. Titles say which list they are limited to, and a line at the top of the browser turns the
  limit off (and on again) for the session. Favourites, bookmarks, new chapters and the home screen are unchanged;
  "No limit" in the same menu restores everything. A smart list is capped by the server at 200 series.

## 0.18.1 — 2026-10-19
- **No more "Uchiyomi is behind. Go back there?"** Opening a chapter where Uchiyomi's saved page is earlier than yours
  now leaves you where you are. "When Uchiyomi is behind" is ignore by default (a saved "ask" counts as ignore) and
  can still be set to jump silently.

## 0.18.0 — 2026-10-19
- **Opt-in "Show 18+ in search and lists"**, the plugin's version of Uchiyomi's own Show 18+ switch (Settings, next to
  "Let me open 18+ libraries"). Off by default, and then nothing changes. On, search, the home rails, updates,
  favourites, history, collections and bookmarks include 18+ series, and an 18+ library lists without the other
  switch. Reading is untouched: 18+ chapters are still streamed rather than downloaded (when that setting is on) and
  stay off the sleep screen and out of KOReader's history.

## 0.17.1 — 2026-10-19
Checked against Uchiyomi v0.87.0 (the running server): every route, search, the 18+ switch and the progress call.
- **Joining spreads works again.** The server stopped serving a stitched image (its own reader now lays the two pages
  side by side) and only flags a pair when the page list is asked with `?spreads=1`, so since that change no pair was
  ever found. The plugin now asks, waits a few seconds if the server says it is still measuring the chapter
  (`x-spreads: pending`; otherwise the chapter simply opens without joins this once), and stitches the pair itself --
  into a JPEG, with the page on the correct side for the direction the server names. Downloads and streaming both.
- A progress update that waited offline is replayed with the time it happened, so the server no longer takes a stale
  page for "now" and lets it count toward today's streak and reading stats.
- Checked and unchanged: search still hides 18+ unless asked (a library flagged 18+ is the one place the plugin asks),
  `/api/libraries` still says which libraries are 18+, listings, history, favourites and bookmarks still leave 18+ out
  on their own. One limit remains: a series is 18+ to the server through its library, its own age rating, an adult
  genre or a source rated Adult only, and the last two are not visible to a client -- such a series never appears in
  any list the plugin asks for, so it cannot be opened from one, but the plugin could not tell if it met one by id.

## 0.17.0 — 2026-10-19
- **A manga is one entry on the SimpleUI home screen, not one per chapter.** SimpleUI builds Currently reading,
  Recent books and Cover deck straight from KOReader's history, which lists every chapter you open as a book --
  so a few chapters of one series took every slot. Now only the chapter you read last stays in the history for
  each series (the one "Continue" should open). Chapter files, reading positions and bookmarks are untouched;
  older chapters just stop being listed. Runs when a chapter closes and once at start-up, so it also tidies what
  was already there. KOReader's own History view gets the same one-per-series treatment. Turn it off under
  Settings > "One home-screen entry per series".

## 0.16.0 — 2026-10-17
- **Two pages side by side in landscape.** Turn the device on its side and the page you are on is shown with the
  next page beside it, like an open book -- so double pages read as double pages even when the source never
  scanned them as one. Works for downloaded chapters and for streaming. Right-to-left reading puts the page
  you are on on the right.
  - A page turn moves past both pages; turning back from a pair lands where you came from (two pages earlier).
    The pairing is anchored on the page you are on, not on odd/even, so if the cover pairs badly turn back one
    page and it lines up the other way.
  - A page that is already wide (a spread) always has the screen to itself, and so does the page before it.
  - A screen the plugin turned for a spread ("Turn the screen for double-page spreads") stays single, because the
    next ordinary page turns it back; pairing is for a screen you turned yourself.
  - Pages cropped to their content stay cropped. Progress counts the second page of the last pair as seen, so
    finishing a chapter on a pair still marks it read.
  - Turn it off under Settings > "Two pages side by side in landscape".
- Streaming: the viewer is now rebuilt when the screen turns. ImageViewer fixes its layout when it is made, so a
  streamed chapter left on screen through a rotation used to keep the old orientation's layout.

## 0.15.0 — 2026-10-14
- **Double pages a source cut in two are joined.** Some sources deliver a spread as two portrait images. The
  server now spots these by the picture running across the seam and offers them as one wide page; the
  plugin shows them as one screen (so the rotation setting turns the Kobo for them). Works when streaming
  and when downloading a chapter. Turn it off under Settings > "Join spreads a source cut in two".
  Caveat: in a downloaded chapter the joined pair is one file, so the reader's page number after it is one
  less than the web reader's (progress can land one page early). Streaming keeps the server's numbering.

## 0.14.0 — 2026-10-13
- **A skipped chapter number is said before you cross it.** When the next chapter the server names is more
  than one ahead (44-99 missing between 43 and 100), the chapter-end dialog now reads "Chapters 44-99 are
  missing here. This continues at chapter 100." and auto-advance stops at that dialog instead of opening
  the chapter unasked. Both the downloaded-file and the streaming paths do it.

## 0.13.0 -- 2026-10-08
- **Choose which lists the browser's home screen shows.** Settings > Home screen lists ticks any of your
  Uchiyomi lists (and Favourites). Each ticked list appears under "Keep reading" as the next unread chapter
  of its series, in the list's own order, up to a configurable number of series (8 by default). Nothing is
  shown by default; tick Favourites to get back what 0.12.2 removed. The result is cached for 10 minutes.

## 0.12.2 -- 2026-10-08
Performance: the 30-second freeze the first time the plugin is used after a while. Everything below ran on
the UI thread the moment Wi-Fi connected or the browser opened.

- **Wi-Fi connect no longer reconciles every downloaded chapter.** It walked the download folder and made
  a blocking request per chapter, on every connect. Now off by default (existing installs are switched
  off once; Settings > Sync can turn it back on, and then it runs at most every 6 hours). Opening a chapter
  already syncs that chapter.
- **The rest of the connect-time catch-up is staggered and fails fast.** It starts 10 s after connecting,
  one step per timer 3 s apart (so the screen repaints between them), with 4 s / 8 s request timeouts, and
  the first network failure skips the remaining steps of that batch.
- **The update check is out of the connect path.** It runs when the Uchiyomi menu is opened, at most weekly,
  with an 8 s timeout, and no longer runs twice.
- **The browser home is lighter.** The "New in favourites" block (about ten sequential requests plus covers)
  is gone -- "New chapters (favourites)" under Browse shows the same thing on demand. "Keep reading" is
  cached for 10 minutes instead of 2.

## 0.12.1 — 2026-10-02
- **"Uchiyomi is further along" now jumps to where you actually left off.** The series catch-up asked
  Uchiyomi's "Keep reading" rail where you are, but that rail names the *lowest-numbered chapter you have not
  finished*, so if you had read ahead (or skipped around) the prompt fell through to the in-chapter
  "page 18 of 18" dialog and only offered the end of the current chapter. The reading history -- ordered by
  when each chapter was last read -- is now the source of truth: you are offered the most recent chapter at
  the page you left it on (or the chapter after it, if it was finished). The rail is kept as a fallback.

## 0.12.0 — 2026-09-30
Performance: the three things that made the plugin stall, found by reading the hot paths rather than by
reproducing a crash. Nothing here changes what it does.

- **Opening a chapter no longer waits on the server.** The online part of chapter-open was six to ten
  synchronous HTTP calls on the UI thread -- flush offline progress, flush bookmarks, fetch progress,
  fetch the home rail, fetch bookmarks, one `get_book` per chapter awaiting cleanup -- and each could
  block for as long as its timeout. On a weak link that is a frozen device between tapping a chapter and
  being able to read it. The page is drawn first and the server is caught up with 1.5 s later. The only
  visible difference is that a catch-up prompt arrives just after the page instead of just before it.
- **Settings are written once, not fifty times.** `saveSettings()` serialised the entire settings table
  and wrote it to the device on every call -- and it is called from about fifty places, several of them
  per page turn (the offline progress buffer, the next-chapter cache, an 18+ verdict). The writes are now
  coalesced into one a couple of seconds later, and forced on document close, on suspend and on
  KOReader's own FlushSettings, so nothing is lost. Closing a document forces it before the next one's
  instance exists, so a delayed write cannot land on top of newer settings.
- **The caches no longer grow forever.** Eight of them lived in that same table, keyed by things that
  outlive what they describe: a path that has been deleted, a chapter id whose file went to the storage
  cap. Since the whole table is serialised on every write, their size was paid for again and again.
  Stale entries are dropped at most once a day, twenty seconds after a chapter opens.
- **Routine API calls give up after 10 s (25 s total) instead of 15 s (60 s).** They run on the UI thread
  and a working server answers in milliseconds, so a long timeout only buys a longer freeze; a minute of
  frozen e-ink is indistinguishable from a crash. File and page downloads keep their own long timeouts.
- Also: the sleep-screen guard is now settled from what is already known when a chapter opens, instead of
  asking the server -- it has to be in place before the power button can be pressed, so it could not be
  left to the deferred pass. An unknown series is settled by that pass a moment later.

Checked and found sound, so left alone: the streaming page cache (bounded to one page, frees its
blitbuffers), and the background-download subprocesses (reaped by the poller, killed after 15 minutes,
with preventStandby/allowStandby balanced).

## 0.11.0 — 2026-09-30
- **An 18+ chapter can no longer reach the sleep screen.** This cannot be done when the device suspends:
  KOReader paints the sleep screen from `Device:onPowerEvent` (`Screensaver:setup()` then `show()`) and
  only broadcasts the `Suspend` event a plugin could hear *afterwards*. So it is arranged in advance --
  while an 18+ chapter is on screen the two settings `setup()` reads are held at values that cover the
  panel, and released when the chapter closes.
  - It matters most with the sleep screen set to "disable", which on e-ink leaves the page you were
    reading on the panel for as long as the device sleeps.
  - Both settings are forced, not just one: `screensaver_msg_background` defaults to `"none"`, which draws
    the message *over* the page.
  - The originals are stashed in the plugin's own settings rather than in memory, so a session killed
    mid-chapter has the reader's own sleep screen put back on the next start instead of leaving it
    replaced for good.
  - Settings ▸ Server ▸ "Keep 18+ off the sleep screen" turns it off.
  - (The cover itself was already safe: a streamed chapter never opens a document, so KOReader's
    `lastfile` -- which is what a "cover" sleep screen uses -- never becomes the 18+ one.)
- `tests/sleepscreen.lua` covers the hold and, more to the point, the restore. It caught a real bug while
  being written: `current == nil and false or current` can never yield `false` in Lua, so a setting the
  reader had never set was stashed as nothing and would have been left replaced forever.

## 0.10.1 — 2026-09-30
- The 18+ sweep now also clears **KOReader's reading statistics**. `statistics.sqlite3` keeps a row per
  document ever opened -- title, author, series and every reading session -- and it outlives the file, so
  chapters read before 0.10.0 were still listed under Statistics ▸ Top books.
  - Recognised two ways, because the file is usually already gone: by **file identity** (`util.partialMD5`,
    taken while the file still exists, which is what the statistics plugin filed it under) and by **series
    name** against the series of the server's 18+ libraries -- the only one that reaches chapters an
    earlier version's cleanup deleted long ago.
  - Matching is done in Lua, not SQL, so a series title containing `%` or `_` stays a title instead of
    becoming a wildcard that would empty the table. A series of "N/A" (the statistics plugin's "no series")
    matches nothing.
  - The database is **copied to `statistics.sqlite3.kouchiyomi-bkp` first**, once, before anything is
    deleted -- this lowers real reading totals and streaks and cannot be undone.
  - A chapter with no series recorded whose file is already gone cannot be recognised by either route and
    is left alone.
  - Settings ▸ Server ▸ "Also clear 18+ books from KOReader's statistics" turns it off.
- Checked against SimpleUI (`doctorhetfield-cmd/simpleui.koplugin`), since its home screen is the one this
  is all for: its Currently reading / Recent / Cover deck read `ReadHistory` and count only entries whose
  file still exists, its library modules walk the filesystem, and its cover cache is in memory only -- so
  streaming and the sweep already covered it. Its statistics modules read this database for durations and
  page counts only, never titles, which is why the rows above were a statistics-screen leak rather than a
  home-screen one.
- `tests/stats.lua` covers the match, including the wildcard and "N/A" cases that would delete the wrong rows.

## 0.10.0 — 2026-09-30
- **18+ series leave no trace on the device.** Two halves, because no single change covers it:
  - **They are streamed, never downloaded.** A downloaded chapter is a file, and a file is what turns up
    in the file manager, the cover browser, KOReader's history and "open last book on startup". Nothing
    is written, so there is nothing to turn up. The gate sits on `Sync:downloadBook` and
    `startBackgroundDownload` rather than on the call sites, so it holds for tapping a chapter, the
    end-of-chapter advance, a catch-up jump, turning back a chapter, "download this + next N" and the
    read-ahead alike. Streaming costs those chapters what a document gives one — bookmarks, panel zoom,
    the seeded view mode and page turning, spread rotation — and progress still syncs.
  - **They are no longer listed.** The plugin stops asking the server to include 18+ on every listing, so
    the home rails, updates, favourites, history, bookmarks and plain search come back without them.
    Uchiyomi's own `browsable()` does the hiding, while `visible()` (by-id lookups, pages, the chapter
    list, next/previous, progress) never filters — so a series opened deliberately still reads normally.
    The one listing that still asks is opening a library marked 18+ from the Libraries list.
  - Chapters downloaded by an earlier version are removed once, the first time the server can be reached:
    files, sidecars, KOReader history entries and the series folder they sat in. Progress and bookmarks
    live on Uchiyomi, so only the local copy goes. Settings ▸ Server ▸ "Remove downloaded 18+ chapters
    now" runs it again.
  - "Show 18+ libraries" is now "Let me open 18+ libraries" — it was all-or-nothing across the whole
    browser, and it is now only about that one deliberate listing.
  - What is not covered: an admin can also name *genres* as adult on the server, and that list is not
    exposed by any endpoint, so a series whose only claim to being 18+ is such a genre is not caught.
    Libraries and per-series age ratings both are.
  - Settings ▸ Server ▸ "Stream 18+ chapters, never download them" turns the whole thing off.
- Fixed: **reading ahead ignored stream mode.** Choosing to stream still had the next chapters
  downloaded in the background, which both defeated the setting and would have leaked 18+ chapters
  straight past the gate above. The next chapter is still remembered (it costs nothing and is what makes
  the end-of-chapter prompt work offline); only the fetching stops.
- `tests/adult.lua` covers the 18+ decision, including the half-known cases that matter: a library list
  that could not be fetched, a series seen for the first time, and a device with no network.

## 0.9.1 — 2026-09-26
- Which way a spread turns the screen is now a setting: Settings ▸ Reading ▸ "Which way it turns" ▸
  as KOReader does (default, unchanged) / always clockwise / always counter-clockwise. Which of the two
  landscapes puts the page-turn buttons under your thumb depends on which edge you hold the device by,
  so it is a preference rather than something the plugin can work out.
  - "As KOReader does" keeps which way up the device is being held -- upright portrait turns clockwise,
    upside-down portrait counter-clockwise -- the rule its own "Toggle orientation" uses. An unset or
    unrecognised value reads as this, so nothing changes until you pick.
  - The hand toggle ("Uchiyomi: portrait / landscape") follows the setting too.
  - Turning back to portrait always returns to the upright it came from and is never derived from the
    landscape: with a direction forced, deriving it would land on upside-down portrait.

## 0.9.0 — 2026-09-25
- **Double-page spreads turn the screen themselves.** A spread is scanned as one wide image and lands as
  two postage stamps on an upright screen; now a page wider than it is tall (w/h ≥ 1.2) turns the screen
  to landscape as it arrives, and the next single page turns it back. No reaching for the device.
  - Turning it by hand always wins. KOReader's own "Toggle orientation", the gear menu or a G-sensor all
    pass through `SetRotationMode`, which the plugin watches: your orientation stands for as long as the
    pages stay the shape they were when you turned it, so a run of spreads is left exactly as you put it
    and the first single page after it hands control back.
  - The turn happens inside the page-turn's own event, so it costs the one full refresh a rotation needs
    rather than drawing the page twice.
  - Closing a chapter on a spread puts the screen back first -- KOReader writes the rotation it closes in
    into that chapter's settings, so otherwise the next chapter would open sideways.
  - Page mode only: a webtoon read as one long strip has no page to be wide, and turning the screen
    mid-scroll is only disruptive.
  - Settings ▸ Reading ▸ "Turn the screen for double-page spreads" turns it off.
- Two new gesture actions (Gestures / Profiles, or Dispatcher anywhere it is used):
  **"Uchiyomi: portrait / landscape"** and **"Uchiyomi: rotate for wide pages on/off"**. The first is a
  plain orientation toggle that also stands the automatic rotation down, so it does not undo you on the
  next page. (KOReader's built-in "Toggle orientation" works too, and is watched the same way.)
- Diagnostics gains the current rotation, the open page's width/height ratio and whether the automatic
  rotation is standing down.
- `tests/rotation.lua` covers the orientation arithmetic, the spread threshold and the stand-down rule;
  like the other offline tests it needs neither KOReader nor a device.

## 0.8.0 — 2026-09-25
- A second reason to keep a finished chapter, alongside the grace period: **the last 3 chapters you
  read in a series** stay on the device however long ago you read them (Settings ▸ Reading ▸ "Always
  keep the last N chapter(s) read in a series": off / 1 / 2 / 3 / 5 / 10). Either rule holding is
  enough to keep a chapter, so the grace period bounds how *long* one survives and this bounds how
  *many* -- a series you are working through never thins out behind you, and one you left months ago
  still has its last few chapters when you come back.
  - Finishing another chapter releases the oldest one, so a series settles at exactly N kept chapters.
  - Ranked among the chapters awaiting cleanup -- the ones you have read and still have. Chapters
    waiting *ahead* of you from the read-ahead are not in that set and cannot eat the budget, and one
    series cannot spend another's (it counts per download folder).
  - Set it to off for 0.7.0's behaviour, where the grace period is the only thing holding a chapter.
- `tests/cleanup.lua` now covers both rules and how they combine, including the settle-at-N invariant.

## 0.7.0 — 2026-09-25
- A finished chapter is no longer deleted the moment Uchiyomi confirms it read. It is now kept for
  **7 days** first (Settings ▸ Reading ▸ "Grace period before it goes": none / 1 / 3 / 7 / 14 / 30 days).
  The chapter you just read is the one you are most likely to want straight back -- turning back from
  the first page opens it, and catching up with Uchiyomi can land in it -- and re-downloading it over
  Wi-Fi to read one page backwards was a poor trade for the space.
  - Opening the chapter again restarts its grace period.
  - Nothing is asked of the server while a chapter is inside its period, so a week of pending files
    costs no requests; the read check still happens at the end, so a chapter you un-read on Uchiyomi is
    kept as before.
  - Chapters already queued for deletion by an older version start a fresh period instead of being
    swept on the upgrade.
  - The storage cap (Settings ▸ Downloads) still evicts oldest-first regardless, so a long grace period
    cannot quietly fill the device when a cap is set.
  - "Delete a finished chapter once Uchiyomi has it marked read" is unchanged and still turns the whole
    thing off; "none" reproduces the old delete-straight-away behaviour exactly.
  - `tests/cleanup.lua` covers the retention rule; like the other two offline tests it needs neither
    KOReader nor a server.

## 0.6.0 — 2026-09-24
- Catching up now works across chapters, not just inside one. Reading five chapters on the phone used
  to leave the Kobo opening the old chapter with nothing to say -- its own page really was the page you
  left it on. Opening any chapter of that series now asks the series-level question instead: "Uchiyomi
  is further along in this series: Ch. 12, page 8 of 20. Go there?" -- and going there opens that
  chapter at that page.
  - The chapter is downloaded first when it is only on the server, or streamed when streaming is your
    open mode; a chapter already downloading in the background is waited for rather than fetched twice.
  - Where you are in a series comes from Uchiyomi's own "Keep reading" rail (`/api/home` onDeck), which
    already means "the chapter you are part-way through, or the next unread one" -- one request, and the
    same answer the web app shows you. A series that has fallen off the rail falls back to `/api/history`.
  - Forward only: an older position on the server never closes the chapter you deliberately opened, and
    "Stay here" is remembered for that chapter until KOReader restarts.
  - Settings ▸ Sync ▸ "When Uchiyomi is on a later chapter": ask (default), jump silently, or ignore.
    Tools ▸ Uchiyomi ▸ "Jump to where Uchiyomi left off" asks on demand.
  - `tests/series_position.lua` covers the position lookup and the forward-only rule; like
    `prev_chapter.lua` it needs neither KOReader nor a server.
- Fixed: opening at a specific page did not survive the open. A bookmark tapped in the browser recorded
  its page on the plugin instance that was about to be replaced by the one for the new document, so the
  page was lost and the chapter opened wherever it had been left -- and the per-chapter progress pull
  ran anyway and argued with it. Both now go through the same place as the previous-chapter jump.

## 0.5.0 — 2026-09-24
- Turning back on the first page of a chapter now opens the previous chapter at its last page, the
  mirror of turning forward past the last one. Swipe, tap zone and page keys all do it; streaming does
  it too. Nothing is marked read and nothing is deleted going backwards -- it is only reading back
  across a chapter break.
  - The chapter is downloaded first when it is only on the server (or streamed, when streaming is your
    open mode), and a chapter already read once is remembered, so the usual back-turn costs no request.
  - Uchiyomi routes `/api/books/:id/next` but nothing for `previous`, although the server implements it
    (`bookPrevious`), so the plugin works it out from the series' own chapter list -- which comes back in
    exactly the order the server defines adjacency in. `tests/prev_chapter.lua` covers that search and
    needs neither KOReader nor a server.
  - Settings ▸ Reading ▸ "Turn back from page 1 to the previous chapter" turns it off.

## 0.4.7 — 2026-09-22
- View mode now decides per series instead of per library: a chapter's pages are measured when it
  opens, and Toonily/Manhwa18-style long strips get continuous scroll while manga pages keep one page
  per turn. The answer is remembered for the series, so its later chapters arrive already set.
  - The threshold (height ≥ 2.5× width) comes from measuring the library: manga sources run 1.40-1.50
    with one page at 1.99, the webtoon sources sit at a median of ~20 and reach 45.
  - Three pages are sampled and the middle one decides, so a normal-looking cover inside a long-strip
    chapter (or one tall spread in a manga) cannot swing it.
- "One page per turn", "Continuous scroll" and "Leave KOReader alone" are all still there to override it.

## 0.4.6 — 2026-09-22
- Chapters now open one page per turn by default. KOReader opens a comic in continuous scroll, which
  reads a webtoon's long strips but turns manga pages into a scroll. Settings ▸ Reading ▸ New chapters ▸
  View mode switches back to continuous (or out of the plugin's hands) per library habit.
- Chapters already on the device follow on their next open, the same as the page turning direction.

## 0.4.5 — 2026-09-22
- Settings ▸ Reading ▸ Progress bar and interface: mirror the reader's own furniture to match
  right-to-left page turning (`invert_ui_layout`), never mirror it, or leave KOReader alone. Like the
  page turning itself, this reaches chapters already on the device the next time they open.

## 0.4.4 — 2026-09-22
- Manga reads right to left, and now so does the plugin: chapters open with right-to-left page turning
  by default (the tap zone on the right turns forward). Settings ▸ Reading ▸ Page turning can set it to
  left to right, to follow the series' own reading direction, or to leave KOReader alone.
  - Why the old "follow the series" setting never did this: Uchiyomi's server reports `WEBTOON` as the
    reading direction for every series it owns, so there was never an RTL to follow.
- New chapters can be seeded with a view mode (one page per turn vs continuous scroll), page crop and
  hardware dithering, under Settings ▸ Reading ▸ New chapters. Written into the chapter's sidecar as it
  downloads, so it is right on the first paint.
- Chapters already on the device get the reading direction (and view mode) on their next open; crop and
  dithering apply to new downloads only, and a setting changed by hand on a chapter is never overwritten.

## 0.4.3 — 2026-09-22
- Fix: with kokomga installed alongside, the end of a chapter always showed KOReader's own dialog. kokomga loads first (alphabetical) and hooks the same handler with the same marker field, so ours stood down. Ours now wraps whatever handler is present and runs first; a fallback also catches the event as a reader module and closes KOReader's dialog if it slipped through. Diagnostics names the other plugin.

## 0.4.2 — 2026-09-22
- Auto-advance (Reading setting, on by default): turning past the last page opens the next chapter with no dialog when it is on the device, downloads it first when it is only on the server (or streams it when streaming is your open mode), or waits for a running read-ahead. The chapter-end dialog still appears when offline without the chapter, on the last chapter, or when the server fails.

## 0.4.1 — 2026-09-22
- Read-ahead is fully silent: no notice when a background download finishes, when the storage cap evicts an old chapter during one, or when a finished chapter is cleaned up. All of it still goes to the log and Diagnostics.

## 0.4.0 — 2026-09-22
- Read ahead: after a chapter opens, the next N chapters (setting, default 1) are downloaded in a forked background process, so the reader never waits and the end-of-chapter prompt usually says "ready". Counts against the storage cap.
- Cleanup: when you move on from a finished chapter, its file is deleted once Uchiyomi confirms it is read (setting, default on). Progress and bookmarks live on the server.
- One chapter-end dialog for downloaded and streamed chapters: next chapter's cover, what was finished, what is next and its state (ready / downloading / not on device / last), with matching actions.
- Reader footer shows "⇅N" while changes wait to sync and "↓N" while background downloads run (setting).
- Browser home is now Uchiyomi's home: Keep reading first, then new chapters in favourites, then the browse entries. A pending-sync line appears on top when needed.
- Chapter labels everywhere read like Uchiyomi: "One Piece · Ch. 944", "Vol. 3" for volume archives; a chapter's own title, when it has one, becomes the second line.

## 0.3.2 — 2026-09-22
- Offline end of chapter no longer opens "the next downloaded file in the series", which skipped chapters when some were missing (944 → 947). Only the chapter Uchiyomi named as next is ever opened. The plugin now caches that answer every time a linked chapter is opened online.
- When that chapter is not on the device (or is unknown), the dialog says so and offers "Turn on Wi-Fi and fetch it": KOReader's reconnect prompt, then the finished chapter is synced, the next one downloaded and opened.

## 0.3.1 — 2026-09-22
- Chapters that reached the device outside the plugin (syncthing, USB, another client) were never linked to Uchiyomi, so finishing one fell through to KOReader's own end-of-document dialog with no explanation. Files inside the download folder are now auto-linked on open by series folder and chapter title/number.
- End of chapter on an unlinked chapter in the download folder now says so and offers "Link it now..." instead of silently showing KOReader's dialog. A handler error is shown on screen, not just logged.
- Tools ▸ Uchiyomi ▸ Diagnostics: version, server, open file, link state, hook state and the outcome of the last end-of-chapter, for bug reports.

## 0.3.0 — 2026-09-22
- End of chapter (downloaded): turning past the last page now always marks the chapter finished in KOReader and read on Uchiyomi (the push is buffered and retried if it fails), then offers the next chapter. A server error no longer falls through to KOReader's own end-of-document dialog. The handler is guarded so a failure can never block the page turn.
- End of chapter (streaming): turning past the last page marks the chapter read immediately and offers the next chapter, instead of waiting until the viewer is closed. Offers "Open" when the next chapter is already downloaded.
- Browser: "New chapters (favourites)" now lists the next unread chapter of every favourite with unread chapters (newly added chapters first), and opens it on tap.
- Browser: "Keep reading" replaces "Continue reading" and mirrors Uchiyomi's own rail (`/api/home`): per series read lately, the chapter you are part-way through or the next unread one.

## 0.2.0 — 2026-09-22
- Self-updater: Tools ▸ Uchiyomi ▸ Plugin update checks GitHub (daily when online, or on demand), installs the latest files and restarts KOReader. Optional token for private forks.

## 0.1.1 — 2026-09-22
- Fix: 2FA login sent the one-time code in the wrong field (`totp` instead of `code`), so accounts with 2FA could not sign in. Spaces in the code are now ignored and login errors are spelled out.

## 0.1.0 — 2026-09-21
- First release. Browse, download (OPDS whole-file or page assembly), stream,
  two-way progress sync, two-way page-bookmark sync, next-chapter flow,
  offline library, favourites, mark read/unread, per-series reading direction.
