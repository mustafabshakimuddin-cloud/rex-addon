# Reel: Anime Mode and Hayase parity plan

A plan for (1) an **Anime Mode** that turns the whole app into an anime app, (2) anime shown
**alongside** films and series when the mode is off, and (3) the features needed to match
[Hayase](https://alternativeto.net/software/miru/about/) (formerly Miru), the open-source anime torrent-streaming client.

Nothing here is built yet. Items marked *(verify)* need a quick spike before work starts.
Effort: **S** under half a day, **M** one to two days, **L** three days or more. Each phase
includes the Android port (`android/core` + `android/app`), since the app ships on both.

---

## 1. Where things stand

Useful pieces already in the code:

- **A content filter already exists.** Kids profiles filter every list through
  `Library.shown(_:hidingWatched:)` (`app/Reel/Stores/Library.swift:516`, Android
  `core/Library.kt:66`). Anime Mode can generalise this into one `ContentFilter`.
- **Torrentio already covers the anime trackers.** `TorrentioConfig.allProviders` includes `nyaasi`,
  `horriblesubs`, `tokyotosho` and `anidex`. Stremio addons (`StreamAddon`) can add more sources.
- **Addon catalogues are already rows** in Explore, so the Kitsu/AniList Stremio addons would work
  partly even today. But only titles with IMDb ids get through (`Cinemeta.swift:229`).
- **The player already has Skip Intro** (learned from scrubbing), an Up Next card,
  per-series audio and subtitle language memory, and it labels ASS/SSA tracks.
- **Trakt sync, profiles, a calendar, downloads, widgets and the Top Shelf** all exist and can be
  reused for anime.

The blocker is **identity**. `MediaItem.id` is an IMDb id everywhere (see `Media.swift:14`,
`Cinemeta.swift:229`, `Trakt.swift:242,300`). Anime databases (AniList, MAL, Kitsu) work differently:

- each season or cour is a **separate entry** with its own id (AniList "Attack on Titan Season 3
  Part 2"), where Cinemeta has one series with seasons;
- episodes are often numbered **absolutely** (episode 60), or restart in each entry;
- many anime films, OVAs and specials have **no IMDb id at all**.

So the core of this work is an ID and episode **mapping layer**. Every other feature depends on it.

---

## 2. Design decisions

### 2.1 Canonical anime identity

- **AniList id is the canonical anime id** (`anilist:21`). It's what Hayase and most anime
  trackers are built on. Its GraphQL API covers discovery, search, seasons, airing schedules,
  relations, characters and list sync, and it needs no key for reading.
- **Mappings** from AniList to MAL, Kitsu, AniDB, TVDB and IMDb come from
  [ani.zip](https://api.ani.zip/mappings?anilist_id=21) or the Fribb `anime-lists` dataset,
  cached on disk. The mappings include the TVDB season and episode offset.
- **For streams**, build the video id in this order:
  1. `kitsu:<kitsuId>:<episode>`. Torrentio accepts Kitsu ids natively (confirmed in Phase 0,
     §9), and Kitsu numbers episodes per entry, as AniList does.
  2. Otherwise, fall back to `tt…:<season>:<episode>` using the mapping's season and offset.
  3. Anime films with no mapping use `kitsu:<id>`.
- `MediaItem` gains `anime: AnimeInfo?` (AniList, MAL and Kitsu ids, format TV/Movie/OVA/ONA/Special,
  season and year, airing status, romaji, English and native titles, next airing episode). It is
  decoded leniently, like the other fields, so older save files keep loading.
- **Progress is stored under one key per episode.** When an entry maps to IMDb, keep storing the
  IMDb video id. Episodes watched in either mode then show as watched in both, and Trakt keeps
  working. Entries with no IMDb mapping use `anilist:<id>:<ep>`.

### 2.2 Detecting anime when the mode is off

There's no reliable "anime" flag in Cinemeta: "Animation" also matches Pixar. Instead, a title
counts as anime when its IMDb id is in the mapping dataset. This is one set lookup against a
cached file, refreshed weekly. The title page then gets the anime extras (relations, AniSkip,
AniList sync) even when it was opened from Cinemeta.

### 2.3 Where the setting lives

- `ContentMode { all, anime }`, saved **per profile** like `isKids`. One person in a household can
  be anime-only while another isn't.
- Switch it from Settings → Appearance, from a toggle in the Home menu, and from a new Setup step:
  "What do you watch? Films & series / Anime / Both".
- Kids and Anime combine: in Anime Mode, a kids profile shows only family-rated anime, on top of
  the content rules in §2.4.

### 2.4 Content rules: hentai never, NSFW behind a toggle

Two tiers, decided in **one place** (`ContentPolicy`, Apple `Services/ContentPolicy.swift`, Android
`core/ContentPolicy.kt`). Every list, search, link and source goes through it.

Only a title **labelled hentai** by a catalogue is in the always-blocked tier. Being "adult",
"NSFW" or "R18" is not enough, because those labels also cover risqué series that aren't hentai.
Everything else that is suggestive is in the NSFW tier, behind the toggle.

| Tier | What counts (any one is enough) | Setting |
|---|---|---|
| **Hentai: always blocked** | AniList genre **`Hentai`**. MAL genre **`Hentai`**, or MAL rating **`Rx - Hentai`**. Listed in the hentai blocklist (below), which is built only from those two labels. | **None.** No setting, no hidden default, no backup field and no debug flag can show it. In code, the rule takes no settings parameter at all. |
| **NSFW: blocked by default** | AniList `isAdult: true` without the Hentai genre. AniList genre `Ecchi`. Tag `Nudity` at rank ≥ 50. Any tag in AniList's *Sexual Content* category at rank ≥ 60. MAL genre `Erotica` or rating `R+ - Mild Nudity`. Kitsu `nsfw: true`. From Cinemeta or an addon, genres containing both `Animation` and `Adult`. Listed in the NSFW blocklist (below). | **Settings → Content → "Block NSFW anime (ecchi, nudity, sexual content)"**, **on by default**. |

**Why these labels** (checked 2026-11-29):

- **AniList `isAdult` is broader than hentai.** Every `Hentai`-genre title is `isAdult`, but not
  the other way round. The most popular adult titles *outside* the Hentai genre are risqué series
  and films: *Redo of Healer*, *Interspecies Reviewers*, *Yosuga no Sora*, *Isekai Meikyuu de
  Harem wo*, *World's End Harem*, and *Belladonna of Sadness*, a 1973 art film. So `isAdult`
  alone goes in the NSFW tier.
- **Kitsu's `nsfw` flag** can't be checked without signing in: Kitsu hides those entries from
  anonymous requests. Its "R18 / Explicit" rating isn't the same as hentai either. Reel uses Kitsu
  only for ids, so its flag is at most an NSFW signal.
- **MAL** keeps the two apart. `Hentai` is its own genre, and `Rx` is labelled "Rx - Hentai" by MAL
  itself. `Erotica` is a separate genre for erotic works that aren't hentai, so it goes in the NSFW
  tier. MAL could not be queried live from here: the Jikan mirror refused connections.
- **IMDb and Cinemeta** have no hentai label. `Animation` plus `Adult` is a signal, not a label,
  so it is NSFW. Hentai that arrives from Cinemeta is caught through its id instead, by the
  blocklist.
- Without an `isAdult` filter, AniList search **does** return adult titles (checked: *Redo of
  Healer*). With the NSFW toggle off, queries exclude only `Hentai`.

**The NSFW toggle**

- It is saved **per profile**. Turning it off asks "Show ecchi and suggestive anime? Only if
  you're 18 or older." Turning it back on asks nothing.
- On a **kids profile** it is always on, and the switch isn't shown.
- Turning it off **never** reveals hentai. The Settings footer says so: "Hentai is never shown in
  Reel."

**Where the rules apply (every route a title can arrive by)**

- AniList queries ask the server to filter, as a first line: `genre_not_in: ["Hentai"]` always.
  With NSFW blocked, also `isAdult: false`, `genre_not_in: ["Hentai", "Ecchi"]`, and `tag_not_in`
  the sexual-content tags. The same rules run again on every result in the app,
  because a server filter alone isn't trusted.
- These all pass through `ContentPolicy`: Cinemeta rows and search, addon catalogues (the Kitsu
  addon has adult catalogues), Trakt lists and recommendations, relations, recommendations,
  people pages, the Calendar, New Episodes, Continue Watching and History.
- **Your own lists**: AniList or MAL entries that are blocked are skipped on import and hidden.
  They are never deleted from the tracker, and sync leaves them alone.
- **Links**: `reel://title/…`, pasted IMDb, AniList or MAL links, Handoff and Shortcuts. A blocked
  id opens "This title isn't available in Reel", not the page.
- **Outside the app**: widgets, the Top Shelf, Spotlight, notifications, the Live Activity and
  calendar export only ever receive titles that passed.
- **Sources**: the anime trackers' adult sister sites (`sukebei.nyaa.si`) are never a provider or
  RSS feed. Releases whose provider or name marks them as adult are dropped, a guard against a
  wrong id mapping. Play and Sources refuse a blocked title even when called directly.

**Unknown means shown.** A title is hidden only once it is **known** to be hentai, or known to
be NSFW while the toggle blocks NSFW. A title whose labels haven't been looked up, or can't be
looked up (offline, AniList down, no mapping), is shown like any other.

- **Lookups happen in the background.** Anime arriving from Cinemeta, Trakt or an addon has its
  AniList genres, tags and `isAdult` flag fetched, 50 ids to a query, and cached. Titles from
  AniList itself carry their labels in the same response, so they are never unknown.
- **When a lookup comes back blocked**, the title leaves the row, grid or search results in place,
  without reloading the screen, and stays hidden from then on (the verdict is cached). A blocked
  verdict for the title on screen replaces the page with "This title isn't available in Reel".
- **Play and Sources look first.** Before searching for sources, they wait for the title's
  verdict, for at most a few seconds. A blocked verdict stops playback. A lookup that fails or
  times out counts as unknown, and the title plays.
- **The blocklists make most verdicts instant.** The **hentai blocklist** is a set of AniList, MAL,
  Kitsu and IMDb ids for every title that AniList or MAL labels hentai, joined through the mapping
  dataset. The **NSFW blocklist** is built the same way from the NSFW signals. Both ship inside the
  app and refresh weekly, and a failed refresh keeps the shipped copy. A hit is a known verdict
  even offline. A miss proves nothing: the title is unknown until a lookup says otherwise.
- **Kids profiles are the exception.** They keep today's separate rule, which shows only titles
  tagged Family or Animation. An unknown anime still shows there only if it carries one of those
  tags.

**Tests** (both platforms):

- a table of verdicts covering each rule and each source of a title, including the risqué
  non-hentai titles above landing in NSFW, **not** hentai;
- a check that the hentai rule ignores every setting combination, backup imports included;
- deep links to blocked ids;
- AniList list imports that contain blocked entries;
- the kids profile forcing NSFW blocking on;
- unknown titles shown, then removed in place when a lookup returns hentai, or NSFW with the
  toggle blocking; a failed or timed-out lookup leaves them shown and playable.

---

## 3. Anime Mode on: screen by screen

Everything switches to AniList-backed content. The tab structure stays the same, so the code
stays shared.

| Screen | Anime Mode |
|---|---|
| **Home** | Featured carousel from this season's trending anime. Rows: Continue Watching (anime only), *Airing Today* with countdowns, New Episodes, Watching / Planning (your AniList list), This Season, Trending Now, Popular All Time, Top Rated, Upcoming Next Season, Recommended for You (from AniList), and genre and tag rows (Isekai, Romance, Mecha…). Anime Mode keeps its own section order, separate from the normal one (`HomeSection` gains anime cases with a domain flag). |
| **Explore** | The picker becomes **TV · Movies · OVA/ONA/Specials**. A *Seasonal* browser (Winter/Spring/Summer/Fall plus year). Filters: genres, tags, airing status, format, studio, year range, sort by trending, popularity, score or newest. *Rows* and *Grid* layouts as today. |
| **Search** | AniList search, which matches romaji, English, native and synonym titles. Scopes: **All · TV · Movies · Characters · Staff/VAs · Studios**. Pasted AniList and MAL links open the title, as IMDb links do today. |
| **Calendar** | An airing **timetable** for the week (AniList `airingSchedule`), with countdowns to each episode in your timezone. A toggle switches between "My List only" and "Everything airing". |
| **Library** | Anime only, shelved by tracker status: **Watching, Planning, Completed, Paused, Dropped, Rewatching**. Shows score and progress ("7 / 12"). |
| **Title page** | Romaji, English and native titles (you choose which comes first), format, episode count, status, season, studio, score and popularity. **Relations** (prequel, sequel, side story, spin-off), so the next season is one tap away. Characters and voice actors, recommendations, the trailer. The episode list has thumbnails and titles from ani.zip or Kitsu, filler/recap badges, and a "next episode in 2d 4h" countdown. |
| **Sources** | Anime-tuned ranking (§5.3): preferred fansub groups, sub/dub/dual audio, batch versus single episode, BD versus WEB. Filter chips for each. |
| **Player** | Skip OP/ED/recap from AniSkip, auto-skip, ASS typesetting, auto-next within a batch (§5.4). |

## 4. Anime Mode off: anime alongside everything

- **Explore** gets a third segment: **Movies · Series · Anime**. The Anime segment is the Anime Mode
  Explore, built from the same view.
- **Search** gets an **Anime** scope. The *All* scope merges AniList results into the Cinemeta
  results and drops duplicates using the IMDb mapping. A title is never shown twice, and the
  Cinemeta copy wins.
- **Home** gets optional rows (off by default, enabled from Settings → Home Screen): *Trending
  Anime*, *Airing This Season*, *New Anime Episodes*.
- **Title pages** for detected anime (§2.2) get an **Anime panel**: the AniList entries for each
  season, relations, AniList score, and AniSkip in the player. In Cinemeta, "Attack on Titan" is
  one series with four seasons. The panel maps each season to its AniList entry, so tracker sync
  and the season-to-entry translation still work.
- **Calendar** and **New Episodes** already cover series in My List. Anime from AniList (no IMDb
  id) join through the airing schedule.

---

## 5. Hayase parity

The Hayase repository (`ThaUnknown/miru`) answers **HTTP 451** (taken down for legal reasons), so
its README couldn't be read. The list below combines current listings with features of earlier
Miru releases. Rows marked † come from older Miru releases and are not confirmed for current Hayase.

| Feature | Hayase | Reel today | Plan |
|---|---|---|---|
| AniList / MAL / Kitsu sync | ✓ | Trakt only | §5.1, Phase 4 |
| Anime discovery, seasonal browsing | ✓ | Cinemeta genres only | Phases 1–3 |
| Airing schedule | ✓ | Calendar for IMDb series | Phase 3 |
| Automatic episode → torrent matching | ✓ | ✓ for IMDb ids | Mapping layer, Phase 1 |
| Custom sources / extensions | ✓ | Torrentio + Stremio addons | Already ahead; add anime addon presets |
| Custom RSS feeds | ✓ | – | Phase 6 |
| Subtitles in every format, incl. ASS typesetting | ✓ | Labels ASS; rendering unverified | §5.4, Phase 5 |
| Skip OP/ED (AniSkip) † | ✓ | Learned Skip Intro | Phase 5 |
| Watch together | ✓ | – | Phase 6 |
| Discord Rich Presence † | ✓ | – | Phase 6 (Mac only) |
| Offline viewing | ✓ | ✓ (downloads) | Reuse; batch-aware |
| Streams a torrent while it downloads, no debrid | ✓ (built-in engine) | Debrid only | §5.5: a decision for you |
| Sub/dub preference | ✓ | Audio language only | Phase 5 |
| TV apps, HDR/DV, widgets, profiles, Trakt | Desktop + Android | ✓ iOS, iPadOS, tvOS, macOS, Android, Android TV | Reel's edge: keep it |

### 5.1 Tracker sync (AniList first, then MAL, then Kitsu)

- **AniList**: OAuth sign-in through `ASWebAuthenticationSession` (Apple) or a Custom Tab
  (Android). On Apple TV, use a PIN code with a QR, the same pattern as Trakt's sign-in. Read
  the viewer's lists. Write through `SaveMediaListEntry` (progress, status, score), mirroring the
  Trakt store: mark the episode once it has played to 85%, queue changes made offline, and retry
  them (the pending-changes queue from `TraktStore` / IMPROVEMENTS F29).
- **MAL**: OAuth2 with PKCE, then `PATCH /anime/{id}/my_list_status`. **Kitsu**: password grant, then
  library entries. Both go behind a `AnimeTracker` protocol so the stores share their logic.
- **Connect = import**: the first sync pulls the AniList list into My List and its statuses.
  Conflict rule: the tracker wins for status, and the higher progress wins.
- **Trakt overlap**: an anime with an IMDb mapping can scrobble to both. A setting chooses:
  *Trakt and AniList* (default) / *AniList only for anime*.

### 5.2 Mapping layer details

- `AnimeMapping` downloads the mapping file once (a few MB, gzip), stores it in Application
  Support, and refreshes it weekly. It falls back to per-title ani.zip lookups for entries the
  file doesn't have.
- Episode translation goes both ways: AniList entry and episode ↔ TVDB/IMDb season and episode,
  using `episodeOffset`. It covers split cours, absolute numbering, and season-0 specials.
- It's pure logic, so it gets tables of test cases (AoT, One Piece absolute numbering,
  Monogatari, JJK) in `ReelTests` and `android/core/src/test`.

### 5.3 Anime release parsing and ranking

Additions to `StremioStreams` / `Pattern`. Android mirrors these in `core/Streams.kt`.

- The fansub group is in **leading brackets** (`[SubsPlease] Title - 07 (1080p) [ABCD1234].mkv`).
  Today `releaseGroup` only reads a trailing `-GROUP`.
- **Batches**: `01-12`, `S01 Batch`, `Complete`. Pick the right file from `fileIdx` /
  `behaviorHints.filename` and remember the pack (`bingeGroup`) for the next episodes.
- **Audio**: `Dual Audio`, `Dub`, `Multi-Audio`, `JPN`. **Subs**: `Multi-Subs`, `ENG`. **Source**:
  BD, BDRip, WEB-DL, WEBRip, plus a strip pattern for CRC32 hashes.
- New pick rules in `SourcePreferences`: preferred and avoided groups (with a sensible default
  list), *Sub / Dub / Dual audio* preference, *Prefer batches / Prefer single episodes*, and
  *Prefer BD*.
- In Anime Mode, Torrentio's provider list defaults to the anime trackers, with the general ones
  kept as fallback.

### 5.4 Player

- **AniSkip** (`api.aniskip.com/v2/skip-times/{malId}/{episode}`): opening, ending, recap and mixed
  segments feed the existing Skip Intro button, with "Skip Ending" and *Auto-skip* toggles. Chapter
  names in the MKV (`Opening`, `OP`, `ED`) are a fallback. The learned skip stays as a last resort.
- **ASS/SSA typesetting** *(verify)*: check whether AetherEngine renders ASS through libass with
  MKV-attached fonts, or flattens it to plain text in `SubtitleOverlay`. If it flattens, add libass
  rendering (an overlay layer fed by the engine's subtitle packets and attachments). Android's
  Media3 SSA support ignores positioning and fonts. The options there are a libass overlay
  (`ass-media`-style) or an mpv-based player for anime only. This is the largest single
  technical risk in the plan.
- **Sub/dub auto-pick**: a dub preference picks the English audio track. A sub preference picks
  Japanese audio plus the subtitle track in your language, with the "Full" track preferred over
  "Signs & Songs".
- **Auto-next in a batch**: the next episode resolves from the same pack without a new search.

### 5.5 The big decision: streaming torrents in the app

Hayase streams torrents inside the app (and seeds them). Reel deliberately uses debrid only:
nothing is downloaded on the device. The options:

1. **Stay debrid-only (recommended)**, with Reel itself waiting for releases that aren't cached
   (§5.7). New, rare fansub releases often aren't cached.
2. **Optional built-in engine on Android and Mac** (libtorrent): closer to Hayase, but it is
   **L+** work, costs battery and data, and changes the app's legal exposure. **This is the only
   way to start playing before the whole file has downloaded** (§5.7).

### 5.7 Releases that aren't cached yet, in Anime Mode

**What you asked for:** in Anime Mode, list releases that aren't instant too. Instead of
Torrentio's "this is downloading to your debrid" clip, the player waits for Real-Debrid and
starts playing on its own.

**The hard limit:** Real-Debrid can't hand out any part of a torrent before it has finished
downloading. `/torrents/info` returns no `links` until the status is `downloaded`, and only those
links can be unrestricted into a playable address. So Reel can't start the episode at 10% or 30%.
It has to wait for 100% **of the files it chose**. AllDebrid, Premiumize and TorBox work the same
way *(verify TorBox in Phase 0b)*. Starting partway through needs a torrent engine in the app
(§5.5 option 2).

What Reel *can* do is make that wait short, show it properly, and often skip it.

**1. Show uncached releases (Anime Mode)**

- For anime, Torrentio is asked **without** `debridoptions=nodownloadlinks`. Releases marked
  `[RD download]` are listed below the instant ones, with seeders, size and an estimate ("about
  1 min at current seeders"). Films and series keep the *Cached Only* setting as it is today.
- Ranking: instant first, always. Then uncached ones by seeders, preferred group and size. A
  smaller single-episode file beats a 30 GB batch. Releases with 0 seeders are hidden, because
  they will never finish.
- **Play** takes an instant release when one exists. Otherwise it takes the best uncached one
  and says so ("Not cached yet: Real-Debrid will fetch it first").

**2. Reel drives Real-Debrid itself, not Torrentio's resolve link**

Torrentio's `/resolve/` link for an uncached release adds the torrent, then redirects to the
"downloading" clip. Reel uses the infohash and file index that Torrentio already returns, and talks
to the Real-Debrid API directly. `DebridCloud` already lists torrents and unrestricts links. These
steps are added:

1. **Reuse first.** If the account already holds this infohash (`/torrents`), use it rather than
   adding it again.
2. `POST /torrents/addMagnet` with the infohash and trackers.
3. `POST /torrents/selectFiles/{id}` with **only the episode's file**, found by file index, or by
   name in a batch. Real-Debrid then downloads that one episode (usually 0.3–1.5 GB), not the
   whole 12-episode pack. This is the biggest saving.
4. Poll `GET /torrents/info/{id}` every 2–3 s for status, progress, speed and seeders.
5. At `downloaded`, unrestrict the link and **play at once**, from the resume point if there is
   one.

**3. The waiting screen (in the player, replacing the clip)**

- The episode's still, title and number, with a progress ring: "Real-Debrid is fetching this
  episode · 43% · 12 MB/s · about 1 min".
- Buttons:
  - **Try another source**: opens Sources at the next release.
  - **Play when ready**: leave the screen. A notification ("S01E07 is ready") and a Continue
    Watching card with a ready badge appear once it's done.
  - **Cancel**: removes the torrent Reel added.
- On Apple TV, Select picks **Try another source** and Back is **Cancel**.
- **Stalled or failed**: no progress for 3 minutes, or a status of `magnet_error`, `virus`, `error`
  or `dead`. Reel deletes the torrent it added and tries the next uncached release automatically,
  up to three times ("That release stalled, trying [Erai-raws] 1080p").
- **Tidiness**: Reel only ever deletes torrents it added itself. It remembers their ids, so
  nothing the user added by hand is touched. Real-Debrid's limit on active downloads is read from
  its error response and shown plainly.
- On iPhone, a notification after you leave the app depends on iOS giving Reel background time,
  so it may arrive late. The ready state is always correct when the app opens again.

**4. Skip the wait: prepare the next episode (Anime Mode, on by default)**

- Halfway through an episode, Reel quietly adds the next episode's best release to Real-Debrid
  with the same steps as above. By the time the credits roll, it is usually cached, and Up Next
  plays instantly. A batch already in use needs nothing extra.
- **New episodes of shows you're watching** (optional, off by default): when the airing schedule
  says an episode is out, Reel prepares it the next time it refreshes. Each prepare uses one active
  download, so at most two run at once.

**5. Other services**

The same steps for AllDebrid (`magnet/upload`, `magnet/status`), Premiumize (`transfer/create`)
and TorBox (`torrents/createtorrent`, `mylist`), after Real-Debrid. Debrid-Link, EasyDebrid,
Offcloud and Put.io keep the cached-only behaviour until their APIs are checked.

**Tests:**

- file selection inside batches (by index and by name);
- each status mapping to the right screen;
- stall detection;
- reusing a torrent that's already in the account;
- never deleting torrents Reel didn't add;
- the prepare-next trigger and its two-download cap.

The API calls go through `MockServer`, so the `-ReelMock` screenshots cover the waiting screen.

Effort: **L** for Real-Debrid on both platforms (API steps, waiting screen, failover, prepare-next,
notifications). **M** for each further service.

### 5.6 HayaseDB

[HayaseDB](https://github.com/HayaseDB) is an open-source anime database with a live, read-only
REST API at `https://api.hayasedb.com/api` (OpenAPI 3.1, v0.13.0, docs at `/docs`). Neither its
repositories nor the API docs mention the Hayase streaming app, so the two may share only a name.
It is early-stage: the API repo has 9 stars, and a live check with a key (§9.8) found **85 anime,
no episode or season data, and 8 users**.

**What the API offers** (read from its OpenAPI spec):

- Endpoints: `/anime` (search `q`, `slug`, filters for `format`, `status`, `genre`, year range,
  sort, cursor paging), `/anime/{id}`, `/anime/{id}/seasons`, `/seasons/{id}/episodes`,
  `/anime/{id}/episodes`, `/episodes/{id}`, `/genres`.
- Data: titles in 18 locales (romaji `ja-Latn`, native `ja-Jpan`, English, Spanish, German,
  Chinese…); format and status; start and end dates; description; cover plus blurhash; banner and
  other media; **relations** (prequel, sequel, side story…); seasons; and episodes with number,
  type (**REGULAR / SPECIAL / RECAP / PROMO**), status, air date, duration, still image, and
  translated titles and overviews.
- Access: **every request needs an `x-api-key`**, created from a HayaseDB account. The limit is
  **60 requests a minute per key**. Responses carry an ETag, so 304s keep refreshes cheap.

**What it lacks**: no AniList, MAL, Kitsu, AniDB or IMDb ids. No characters, staff, studios,
scores, airing schedule, or user lists or sync.

**What that means for Reel**: with no external ids, HayaseDB can't be the canonical id, and it
can't link a title to Torrentio streams by itself. A title matches only on its titles plus
start year and format, which is fuzzy. So HayaseDB becomes an **optional enrichment provider**,
and AniList plus the mapping layer stay the core:

- `AnimeMetadataProvider` protocol: AniList is the default. HayaseDB is a second provider used for
  **localised titles and synopses** (the app ships in five languages), **episode titles,
  stills and overviews**, and **recap/special flags**. Those flags feed "skip recaps" in auto-next
  and the filler/recap badges.
- **Matching**: AniList entry → HayaseDB `/anime?q=<romaji>&startYearMin=Y&startYearMax=Y&format=F`,
  accepted only on an exact title match in some locale, plus the same year and format. Matches
  are cached by AniList id, and a miss is remembered for a week. Never guess.
- **Key**: you paste your own key in Settings → Accounts, as with the TMDB key. One key shipped
  inside the app would share 60 requests a minute across every user. Alternatively, ask the
  maintainers for an app key with a higher limit.
- **Status** gets a HayaseDB check (key valid, limit remaining from the `RateLimit-*` headers).
- **Worth asking upstream**: HayaseDB is built on contributions. If it added an AniList or MAL id
  field, matching would be exact, and HayaseDB could stand in for ani.zip episode metadata.

**Revised after the live check (§9.8).** HayaseDB today has 85 titles, mostly popular TV series,
with titles in two or three locales, a description, a cover, a banner and genres. It has no
episodes, no seasons, and relations are empty on the entries checked. AniList plus ani.zip already
supply all of that, and more, for every anime. So build only the **thin version**:

- The client and the strict matcher, behind `AnimeMetadataProvider`, filling **only fields AniList
  left empty**. For example, a description in the app's language when AniList has only English.
- Off by default, enabled by entering a key in Settings → Accounts.
- No Home rows, no Explore source, and no Status check until it has episode data.
- Recheck `/stats` before each phase. Once it carries episodes, or external ids, promote it to the
  full version described above.

Effort: **S** on each platform (client, matcher and its tests, key field). It comes after
Phase 1, because it needs AniList ids to match against.

---

## 6. Code changes, by file

**Apple (`app/Reel`)**
- New `Services/AniList.swift`: GraphQL client covering trending, season, search, media, airing
  schedule, viewer lists and the `SaveMediaListEntry` mutation. It respects the rate limit with a
  shared limiter: **30 a minute measured** (§9), read from the `X-RateLimit-*` headers rather
  than hard-coded. It caches responses.
- New `Services/AnimeMapping.swift`, `Services/AniSkip.swift`, `Services/AnimeTrackers.swift` (MAL, Kitsu).
- New `Services/HayaseDB.swift`: the REST client and the AniList → HayaseDB matcher, behind an
  `AnimeMetadataProvider` protocol it shares with AniList. The key goes in the Keychain.
- New `Stores/AnimeTrackerStore.swift`, modelled on `TraktStore` (token refresh, pending queue).
- `Models/Media.swift`: `AnimeInfo`, `MediaItem.anime`, lenient decoding.
- `Stores/AppSettings.swift`: `contentMode` (per profile), title language, audio preference, anime
  Home sections and their order, anime provider defaults, the per-profile *Block NSFW anime*
  toggle (on by default; there is deliberately no hentai setting, §2.4).
- `Stores/Library.swift`: replace `kidsOnly` with a `ContentFilter`. Status shelves.
- `Services/Streams.swift`: video-id builder for anime (§2.1), anime patterns, batch file pick.
- `Services/SourcePreferences.swift`: the new pick rules.
- `Views/`: Home, Explore, Search, Calendar, Library and Detail branch on content mode. New
  `AnimeDetailSections`, `SeasonalBrowser` and `AiringTimetable` views. A Setup step.
- `Player/`: AniSkip segments, auto-skip, sub/dub pick, ASS work if needed.
- `Health.swift` / Status: checks for AniList, the mapping file and each tracker sign-in.
- `MockServer.swift`: AniList and ani.zip fixtures, so `-ReelMock` screenshots cover Anime Mode.

**Android (`android/`)**: the same split. `core/` gets `AniList.kt`, `AnimeMapping.kt`,
`AniSkip.kt`, `AnimeTrackers.kt`, `HayaseDB.kt` and the parser and filter changes, with unit tests. `app/` gets
the screen branches, the TV layouts and the player changes.

---

## 7. Phases

| # | Phase | Contents | Effort |
|---|---|---|---|
| 0 | **Spikes** | Torrentio with `kitsu:` ids; AetherEngine ASS and font attachments; Media3 ASS options; ani.zip availability and limits; AniList OAuth redirect on iOS and tvOS | S–M |
| 1 | **Foundations** | `AnimeInfo`, the mapping layer and its tests, the AniList read client, anime release parsing and tests, `ContentFilter`, **`ContentPolicy` (hentai always blocked, NSFW toggle) and the blocklists, built first**, so nothing anime-related ships without it (§2.4) | L |
| 2 | **Anime alongside** (mode off) | Explore *Anime* segment, Search *Anime* scope with merging, optional Home rows, Anime panel on title pages, anime detection | L |
| 2b | **HayaseDB (thin)** | Client and strict matcher, filling only fields AniList lacks, key in Settings, off by default. Grows when its data does (§5.6, §9.8) | S |
| 3 | **Anime Mode** | Setting and Setup step, every screen switched, seasonal browser, airing timetable, status shelves, its own Home order | L |
| 3b | **Uncached releases** | Anime Mode lists releases that aren't instant; Reel adds them to Real-Debrid itself (single-file selection), shows its own waiting screen, fails over when a release stalls, prepares the next episode ahead (§5.7). Then AllDebrid, Premiumize, TorBox | L (+M per service) |
| 4 | **Tracker sync** | AniList (sign-in, import, progress, status, score, offline queue), then MAL, then Kitsu; Trakt overlap rule; Status checks | L |
| 5 | **Player parity** | AniSkip with auto-skip, sub/dub auto-pick, batch auto-next, ASS rendering (size depends on the Phase 0 result) | M–L |
| 6 | **Extras** | RSS feeds with new-release alerts; send-to-debrid queue for uncached releases; watch together (SharePlay first on Apple, then cross-platform rooms through a small relay); Discord presence on Mac; filler badges | M each |

Phases 1 to 3 deliver the Anime Mode you described. Phases 4 and 5 are what anime fans compare
against Hayase. Phase 6 is the long tail.

## 8. Risks and open questions

- **Legal exposure.** Hayase's GitHub repo is now answering 451 (taken down for legal reasons),
  and Crunchyroll's anti-piracy partner MarkScan has targeted it
  ([TorrentFreak](https://torrentfreak.com/crunchyroll-takedown-efforts-target-anime-torrent-client-hayase/)).
  Reel's repo and releases are on GitHub too. An anime-branded mode makes the app a more visible
  target.
- **ASS rendering** may need a libass integration on both platforms (Phase 0 decides).
- **Mapping gaps**: new or obscure entries may lack Kitsu or IMDb ids for a few days. When that
  happens, show "No sources yet" with the reason, rather than wrong-season results.
- **AniList rate limits**: normally 90 requests a minute (from memory: the docs site refused automated reads), but it answers **30**
  today (§9). Cache aggressively, batch Home rows into one GraphQL query (aliases), and let the
  mapping file and ani.zip carry what they can.

**Decisions for you**
1. Which tracker comes first: AniList (recommended) or MAL?
2. Should Anime Mode be per profile (recommended) or app-wide?
3. Should the app stay debrid-only, or add an in-app torrent engine like Hayase (§5.5)? Only an
   in-app engine can start an episode before its file has fully downloaded (§5.7).
4. Should both platforms move together each phase, or the Apple apps first with Android a phase behind?
5. HayaseDB: should each user paste their own API key, or should you ask the maintainers for an
   app key with a higher limit (§5.6)? With 85 titles today, a per-user key is enough for now.

---

## 9. Phase 0 results (2026-11-29)

Requests were run from a Linux container. Nothing here needed Xcode or a device.

### 9.1 Torrentio takes Kitsu ids ✅

The manifest says so: `resources: [{name: "stream", types: ["movie","series","anime"], idPrefixes: ["tt","kitsu"]}]`.
A live test with *Attack on Titan Season 3 Part 2*, episode 1 (AniList 104578 → Kitsu 41982):

| Request | Streams | Top results |
|---|---|---|
| `/stream/series/kitsu:41982:1.json` | 162 | `[Salieri] … S3 P2 - 13 … [Dual Audio].mkv`, `[Trix] … S03E13 (50) …` |
| `/stream/anime/kitsu:41982:1.json` | 162 | the same |
| `/stream/series/tt2560140:3:13.json` (the IMDb equivalent) | 163 | the same |
| `/stream/movie/kitsu:11614.json` (*Your Name*) | 300 | 4K HDR and DV remuxes, `[Beatrice-Raws]` BDRips |

- Kitsu ids find the same releases as the IMDb season and episode, and Torrentio picks the right
  file inside batches and complete-series packs.
- The `series` type works for Kitsu ids, so `MediaKind` needs no `anime` case.
- **Decision:** use `kitsu:` ids for anime streams, falling back to IMDb only when there is no
  Kitsu id.

### 9.2 ani.zip mappings ✅

`https://api.ani.zip/mappings?anilist_id=104578` answers with no key (`cache-control: max-age=900`):

- **mappings**: AniList, MAL, Kitsu, AniDB, TVDB, TMDB and IMDb (`tt2560140`), plus Anime-Planet,
  aniSearch and LiveChart.
- **episodes**, each with TVDB `seasonNumber` and `episodeNumber`, the absolute number, the air date
  and a still image. Titles come in English, Japanese, romaji, German, French and Arabic. AniList
  episode 1 here is **TVDB S03E13, absolute 50**.

So translation should use the **per-episode table**, not an offset. AniList episode 1 is not
S03E01 here. The same response also supplies the episode list, thumbnails and localised titles,
which makes HayaseDB (§5.6) less necessary for episode data.

### 9.3 AniList API ✅, at a reduced limit

A no-key GraphQL query (this season's trending anime, with `nextAiringEpisode` countdowns) works.
The headers read `x-ratelimit-limit: 30`. The client must be built for 30 a minute (§6, §8).

**Client:** each user registers their own (redirect `reel://anilist`) and enters its ID in
Settings; Reel ships none (§19). The **client secret is never used or stored**, because the
implicit grant doesn't need it. `/oauth/authorize?client_id=<id>&response_type=token` redirects
to AniList's login, as expected. The rest of the sign-in can only be tested by signing
in on a device.

**Sign-in**: docs.anilist.co refuses automated reads, so this part comes from memory and needs
checking on the first device test:

- The **implicit grant** needs no client secret, which suits an app. It returns a token valid for
  about a year, with no refresh token.
- The **authorization-code grant** needs the secret, which suits a server.
- Each client has **one redirect URL**. Register `reel://anilist`, used with
  `ASWebAuthenticationSession` and an Android Custom Tab.
- The **PIN redirect** (`https://anilist.co/api/v2/oauth/pin`) shows the token for the user to copy.
  On Apple TV, a better route is to sign in on the phone and send the token over, the way Back Up
  and Restore already pairs with the TV.
- Because there is no refresh token, Status shows when the token expires, and Home warns a week
  before, as it does for the debrid plan.

### 9.4 AniSkip ✅

`/v2/skip-times/{malId}/{episode}?types=op&types=ed…` answers with no key. AoT S3P2 episode 1 has
its opening at 111.3–204.8 s. *Frieren* episode 5 has the opening at 153–243 s and the ending at
1370–1460 s. Every result carries the `episodeLength` it was timed on. BD and WEB releases differ
by seconds, so the player should send its own `episodeLength`, let AniSkip filter by it, and drop
segments that fall outside the file's duration.

### 9.5 Styled subtitles on Apple: the engine is ready, Reel needs a renderer 🟡

AetherEngine (the 7.70 line in `project.yml`) does **not** draw ASS itself. Today Reel gets
ASS and SSA cues as **stripped plain text** in `SubtitleOverlay`, which loses positioning, fonts
and signs. But the engine exposes everything a libass renderer needs:

- `LoadOptions.preserveASSMarkup`: raw event lines, with override tags intact, for embedded and
  sidecar `.ass` files.
- `TrackInfo.assHeader` / `engine.sidecarASSHeader`: the script's `[Script Info]` and `[V4+ Styles]`.
- `ASSScriptBuilder`: rebuilds a complete script from those, hardened for real Matroska files.
  Its docs name `swift-ass-renderer`'s `loadTrack(content:)` as the target.
- `engine.fontAttachments`: the MKV's embedded fonts. They are read after the first frame on a
  second reader, and can be turned off with `skipsContainerAttachments`.
- `presentationAxisMap` / `setNativeVideoFrameTimeObserver`: frame-accurate timing for an overlay.
  This was added at a libass host's request.

**Plan:** add [`swift-ass-renderer`](https://swiftpackageregistry.com/mihai8804858/swift-ass-renderer)
(MIT; libass prebuilt as XCFrameworks through `swift-libass`; iOS, tvOS and macOS). Then:

1. Set `preserveASSMarkup` when the selected track is ASS or SSA.
2. Build the script with `ASSScriptBuilder` and load the `fontAttachments`.
3. Draw the renderer's output in a layer above the video, timed by the engine's frame-time
   observer.
4. Keep today's plain-text overlay for SRT and VTT, and as the fallback when the renderer fails.

Effort is **M–L**. The sizing is right, but the integration has to be tested on a device. Points to
check there:

- the frame-timing path with AirPlay and Picture in Picture;
- the Mac tone-mapping renderer path;
- the memory cost of tens of megabytes of fonts on Apple TV.

### 9.6 Styled subtitles on Android: one beta library 🟠

Reel uses Media3 **1.9.4** with the Jellyfin FFmpeg decoder. Media3's own SSA support ignores most
styling (positioning, fonts, karaoke), and its issue for fuller ASS support is still open. The
candidate is [`io.github.peerless2012:ass-media`](https://central.sonatype.com/artifact/io.github.peerless2012/ass-media)
(libass-android, MIT). It is still in beta (0.4.0-beta01) and built against Media3 1.8.0, so it
needs checking against 1.9.4.

**Plan:**

1. Prototype it behind a setting (*Styled subtitles (beta)*).
2. If it fails, use a fallback: a libass overlay of our own (the libass NDK build plus
   `SubtitleView` replaced by a bitmap surface).
3. Last resort: libmpv for anime playback only.

Effort is **M** if `ass-media` works on 1.9.4, **L** otherwise. This stays the biggest Android
risk.

### 9.7 Not tested yet

- **MAL and Kitsu sign-in**: Phase 4.
- **AniList sign-in end to end**: needs a device and an AniList login (the client is registered, §9.3).

### 9.8 HayaseDB, live 🟠

Tested with a key (the key is not stored in the repository):

- `/stats`: `{"anime":85,"contributions":3,"users":8}`. `/version`: 0.13.0.
- The catalogue is 78 TV, 6 film and 1 ONA, mostly popular titles from 2013 to 2024 (Frieren, Dandadan, Made in
  Abyss, Cowboy Bebop…). All 85 have covers.
- **Episodes: 0 of the 45 entries checked have any.** Seasons: none. Relations: empty on
  *Frieren*. Each entry carries titles in two or three locales (`en`, `ja-Jpan`, `ja-Latn`), a
  description, a cover, a banner and genres.
- Rate limit: `ratelimit-limit: 60` per minute per key, as documented. ETags are sent, with
  `cache-control: max-age=10`.

**Conclusion:** too little data to carry any feature today. Build the thin, optional provider
(§5.6, Phase 2b) and recheck as it grows.

### What changes in the plan

- §2.1 stands, now confirmed. Episode translation uses ani.zip's per-episode table.
- The AniList client is built for 30 requests a minute.
- Phase 5's ASS work is concrete: on Apple, `swift-ass-renderer` on top of AetherEngine's ASS
  APIs; on Android, `ass-media` first.

---

## 10. Phase 1 status (2026-11-29)

Built on both platforms, with tests that run in this container:

- **Android:** 73 tests in `android/core`, all passing (`./gradlew :core:test`).
- **Apple:** 27 pure-logic tests, compiled from the app's own files with the Swift 6.2 Linux
  toolchain, all passing. Tests that need the app bundle or the library store run in CI only.

| Piece | Apple | Android | Tests |
|---|---|---|---|
| Content rules (§2.4) | `Services/ContentPolicy.swift` | `core/ContentPolicy.kt` | verdict table, real risqué titles, unknown shown, kids, old files |
| Profile setting *Block NSFW anime* | `Profile.blockNSFW` | `Profile.blockNSFW` | defaults on, old profiles on |
| Library lists filtered | `Library.contentFilter` | `Library.contentFilter` | lists follow the profile |
| Anime model | `Models/Anime.swift` | `core/Anime.kt` | lenient decoding |
| Mapping dataset, ani.zip episodes, stream ids | `Services/AnimeMapping.swift` | `core/AnimeMapping.kt` | real AoT, One Piece rows |
| Anime release names | `Services/AnimeReleases.swift` | `core/AnimeReleases.kt` | 21 real names, same on both |
| AniList client and rate limiter | `Services/AniList.swift` | `core/AniList.kt` | parsing, filters, 429, reset |
| Blocklists | `Resources/content-blocklist.json` | `core/…/resources/content-blocklist.json` | shipped, no overlap, mainstream absent |
| Blocklist builder | `app/tools/make_content_blocklist.py` | (same file) | run 2026-11-29 |

Source search on both platforms now drops releases from adult-only trackers or named as hentai.

**Content-rule results to know about**

- The shipped lists hold **1,672 hentai titles** (3,314 ids) and **1,040 NSFW titles** (3,423
  ids, 412 of them IMDb ids).
- Because AniList tags them Ecchi, these popular titles are **NSFW** and hidden until a profile
  turns the setting off: *Food Wars*, *Kill la Kill*, *High School DxD* and *My Dress-Up Darling*.
- These are in **neither** list: *Frieren*, *One Piece*, *Attack on Titan*, *Jujutsu Kaisen*,
  *Spy x Family*, *Chainsaw Man* and *Demon Slayer*.
- AniList's airing schedule can't be filtered by AniList itself, and on 2026-11-29 it carried a
  hentai episode in the next 24 hours. The app's own check removes it, which is why every
  result is checked twice.

**Left for later phases**

- **Refreshing the blocklists and the mapping dataset weekly.**
  - A scheduled CI job runs `make_content_blocklist.py` and attaches the file to the rolling
    `latest` release.
  - The apps download it, plus the anime-lists file, and keep the shipped copy if a download
    fails.
- **The screens:** the *Block NSFW anime* switch in Settings → Content (with its 18+
  confirmation), Anime Mode, and the Anime tab and scope. That's Phases 2 and 3.
- **The rest of the blocking.** Library lists already filter through the content rules. These
  routes still need the same check:
  - deep links;
  - widgets and the Top Shelf;
  - background label lookups for Cinemeta anime.

  They are wired as their screens are built (§2.4).

---

## 11. Phase 2 status (2026-11-29): anime alongside films and series

Built on both platforms. The Android app module compiles here (Android SDK installed in the
container), and `android/core` has 86 passing tests. The Swift logic has 38 tests passing on
Linux. The SwiftUI screens are compiled by CI only.

**What a person sees, with Anime Mode not built yet (Phase 3):**

- **Explore → Anime**, a third segment next to Movies and Series.
  - *Rows* shows AniList shelves: Trending Now, This Season, Next Season, Popular, Top Rated,
    Films, then one per genre, each with See All.
  - *Grid* shows one list at a time, with list and genre chips.
  - Ecchi and Hentai are never offered as genres.
- **Search** has an **Anime** scope. *All* lists AniList's matches as an *Anime* section,
  leaving out anything Cinemeta already found under the same IMDb id.
- **Home** has **Trending Anime** and **Anime This Season** rows. Both start hidden, for new and
  existing installs alike; turn them on in Settings → Home Screen.
- **Anime title pages** (AniList titles):
  - studio, episodes from ani.zip (titles in the device's language where it has them, stills,
    air dates), and **Related** (prequel, sequel, side stories, filtered like any list);
  - More Like This from AniList, Share / Open on AniList.
  - Play and Sources ask Torrentio for `kitsu:ID:EP`.
  - Progress is saved under the IMDb episode when one exists, so the Cinemeta page agrees.
- **Settings → Content → Block NSFW anime**, per profile, on by default.
  - Turning it off asks for confirmation of age.
  - Kids profiles show "Always on".
  - The footer says hentai is never shown.
- **Blocked titles:**
  - Cinemeta anime gets AniList's labels in the background, and is removed from lists in place
    once it's known to be blocked.
  - A link to a blocked title opens "This title isn't available in Reel".
- **Trakt** receives anime as its IMDb title and episode when there is one, and nothing
  otherwise. Ratings are only sent for IMDb titles.
- **Translations** for the new text in German, Spanish, French and Simplified Chinese.

**Not in Phase 2:**

- **A "Just aired" anime row on Home.** Episode cards from the airing schedule belong with the
  Phase 3 timetable.
- **HayaseDB (Phase 2b, thin).** Optional, given its current data.
- **The weekly refresh of the shipped blocklists.** The mapping dataset already refreshes weekly.

---

## 12. Phase 3 status (2026-11-29): Anime Mode

**Anime Mode** is a per-profile switch in Settings → Content, also chosen in Setup ("What do you
watch? Films and series / Anime / Both"). With it on:

| Screen | What changes |
|---|---|
| Home | Its own sections, order and hidden set (Settings → Home Screen arranges them). The sections are: a carousel of AniList's trending titles, Continue Watching (anime), **Airing Today** (with times and countdowns), My List (anime), Trending Now, This Season, Next Season, Popular, Top Rated and Films. |
| Explore | Anime only. A **Seasons** browser steps through seasons and years. In Grid, **format** chips: TV, Films, OVA, ONA, Specials. |
| Search | AniList only, plus People. |
| Calendar | A week's **airing timetable** by local day, for *My Anime* (in My List or being watched) or *Everything*, with each episode's time and a countdown. |
| Library | **Watching / Planning / Completed** shelves above My List, worked out from local progress. Continue Watching and My List hold anime only. |

**Other changes:**

- **Kids profiles** see AniList anime only when AniList tags it *Kids*. Cinemeta titles keep the
  existing Family / Animation rule.
- **Setup's "Both"** turns on the two anime rows on the regular Home.

**Tests:**

- `android/core`: 94 tests, all passing.
- Swift logic on Linux: 42 tests, all passing.
- CI builds and tests the SwiftUI, and the Android app compiles here.

**Left for later phases:**

- **Tracker status.** Watching, Planning and Completed come from AniList itself once tracker sync
  is in (Phase 4). Until then they come from what was watched on this device.
- **Releases that aren't cached yet.** The waiting screen and Real-Debrid handling are Phase 3b.

---

## 13. Phase 3b status (2026-11-29): releases that aren't cached yet

These steps apply in **Anime Mode**, with **Real-Debrid**, on both platforms:

- **Uncached releases are listed.** For anime, Torrentio is asked without
  `debridoptions=nodownloadlinks`, so releases Real-Debrid hasn't cached appear in Play and the
  Sources list. Releases nobody is sharing (0 seeders) are dropped. Ranking puts instant releases
  first, then the rest by seeders.
- **Play with nothing instant**: Reel drives Real-Debrid's API itself, replacing Torrentio's
  "downloading" clip. `DebridFetch` (Apple `Services/DebridFetch.swift`, Android
  `core/DebridFetch.kt`) runs these steps:
  1. **Reuses** a copy already in the account, if it has the right file selected (or none yet).
  2. Otherwise **adds** the magnet, and records it as added by Reel.
  3. **Selects only the episode's file**: by the addon's file name, else Torrentio's index + 1,
     else the episode number in a batch's file names, else the largest video.
  4. **Polls** the torrent's status and progress every 2.5 seconds.
  5. **Unrestricts** the link once the status reads `downloaded`, and plays it.
- **The waiting screen** shows the episode still, a progress ring, speed and sharers, and the
  release name. Its buttons are **Play When Ready** (the fetch carries on and an alert says when
  it's done), **Try Another Source** and **Cancel**.
- **Failover.** After 3 minutes without progress, or on `magnet_error`, `error`, `virus` or
  `dead`, the release is removed (only if Reel added it) and the next is tried, up to 3, with a
  note on the screen.
- **Prepare ahead.** Halfway through an episode, the next one's best release is fetched quietly
  if nothing is cached, with no more than 2 at once.

**Tests:**

- Android: 104 tests, including fetch steps, reuse, re-adding when a different file was
  selected, stalls, error statuses, never deleting the user's torrents, file choice, the
  Anime Mode query and ranking.
- Swift: 48 Linux tests, with the same fetch cases.

**Not done yet:**

- **AllDebrid, Premiumize and TorBox** still keep cached-only behaviour.
- **Background notifications** for *Play When Ready*: the alert is in-app only, so an
  iOS/Android notification after leaving the app is still to do.
- **Timings on a real account.** The poll interval and the stall limit should be checked against
  real Real-Debrid fetches.

## 14. Phase 4 status (2026-11-29): AniList sync

**Done, on both platforms:**

- **Sign-in** goes through AniList's own page, using the user's own API client (redirect
  `reel://anilist`; §19) and the implicit grant. No client secret is used or stored.
  - iPhone, iPad and Mac use the system sign-in sheet.
  - Android opens the browser and receives the redirect through the existing `reel://` filter.
  - Apple TV and Android TV say sign-in isn't available there yet.
  - The token lasts a year and is stored per profile, in the Keychain or encrypted storage. It
    never goes into backups.
- **Sync** runs at launch, on return to the foreground, and from *Sync Now*:
  - Anything queued is sent first, then the whole anime list is read and cached on disk.
  - Titles marked Watching, Rewatching or Paused join My List quietly, so the Calendar and the
    timetable follow them. This is not echoed back to AniList or to Trakt.
- **What's sent back:**
  - **Episodes finished**, whether played to the end or marked watched, move progress forward
    and never back. The last episode of a finished show sets *Completed*. Rewatching stays
    Rewatching. Films are set to Completed.
  - **Cinemeta episodes reach AniList through the mapping.** For example, *Attack on Titan*
    S03E13 becomes episode 1 of *Season 3 Part 2*.
  - **Adding to My List** adds the title as Planning, unless it's already on the AniList list.
  - **Scores:** the title page's "…" menu has *Score on AniList* (1–10, sent as 10–100).
- **Offline queue.** Changes made while offline wait on disk, and two changes to one title are
  merged. A change AniList refuses outright is dropped and logged. A rejected token signs the app
  out and says so.
- **Settings → Sync and Services → AniList** shows:
  - The account, last sync, list size, the number of changes waiting, and errors.
  - A warning 14 days before the sign-in ends.
  - A **Send anime to Trakt too** switch (on by default). Off, scrobbles, watched marks and My
    List changes for anime go to AniList only.
- **Anime Mode's Library** uses AniList's own shelves once connected: Watching, Planning,
  Paused, Completed, Dropped. These follow the content rules.
- **Status** gets an AniList check once connected. It shows errors, the sign-in's end date and
  the last sync.

**Tests:** Android has 116 tests, 12 of them new. They cover token parsing, connecting and
importing, forward-only progress, completion, mapped Cinemeta episodes, Planning, the offline
queue surviving a restart, sign-out on a refused token, scores, shelves, per-profile accounts
and reading the list. The same cases are in `ReelTests/AniListStoreTests.swift` and run in iOS
CI. The Linux harness (48 tests) covers the client changes.

**Not done yet:** MyAnimeList, which needs a MAL API client ID registered for Reel. TV sign-in
for AniList would need AniList's PIN redirect registered on the client.

## 15. Phase 4b status (2026-11-29): Kitsu sync

**One store for every list service.** The AniList store is now a shared tracker store. Each
service has its own ids, sign-in and API behind one interface, and statuses use AniList's words
everywhere. Saved AniList sign-ins, lists and queues keep their keys, so nothing has to be
connected again.

**Kitsu, on all six platforms (Apple TV and Android TV included):**

- **Sign-in uses the account's email and password**, because Kitsu has no web sign-in for apps.
  - The password goes to Kitsu once and is never kept. Only the token comes back and is stored,
    per profile, in the Keychain or encrypted storage.
  - Tokens last a month and are refreshed a day before they end. A refused refresh signs the app
    out and says so.
- **Kitsu runs on `kitsu.io`.** `kitsu.app` puts sign-in and writes behind a Cloudflare browser
  check (it returned 403 with a challenge page when checked on 2026-11-29). `kitsu.io` answers
  the API directly. If a check does appear, the app says so instead of showing a raw error.
- **Signed-out tokens.** Kitsu answers a refused token with an empty "self" result rather than
  a 401, so an empty result counts as signed out.
- **The library is read 500 rows a page** with the titles included. Kitsu ids are matched to
  AniList titles through the mapping. AniList supplies the details and content labels, so the
  content rules apply the same way. A title with no AniList match is left out.
- **Statuses and scores translate both ways:**
  - current ↔ Watching, with *reconsuming* ↔ Rewatching
  - planned ↔ Planning
  - completed ↔ Completed
  - on_hold ↔ Paused
  - dropped ↔ Dropped
  - Scores convert between 0–100 and Kitsu's 2–20.
- **Saves.** A known library entry gets one PATCH. A new title is looked up, then created.
- **Both services together.** With AniList and Kitsu both connected, every episode goes to both,
  each in its own ids. Anime Mode's Library uses AniList's shelves first.
- **Everywhere else Kitsu appears beside AniList:** its own row and page in Settings → Sync and
  Services, *Score on Kitsu* on title pages, and a Status check.

**Tests:**

- Android has 126 tests, 10 of them new: reading a library, status and score translation, what a
  change sends, matching to AniList, sign-in, refresh, signed-out tokens, create-then-update
  saves, the browser check, both services hearing the same episodes in their own ids, and token
  refresh in the store.
- The same cases are in `ReelTests/KitsuTests.swift` and `TrackerStoreTests.swift`.
- The Linux harness runs 52 tests.

## 16. Phase 4c status (2026-11-29): MyAnimeList sync

**Client.** Each user registers a MAL client of type "other" (redirect `reel://mal`) and enters
its ID in Settings; Reel ships none (§19). Clients of that type have no secret. Checked on
2026-11-29 with such a client: the token endpoint accepts it without a secret, `reel://mal` is
accepted, and API reads work. A "web" client needs its secret and won't work.

**Done, as a third service in the shared tracker store:**

- **Sign-in** is OAuth with PKCE. MAL allows only the `plain` challenge, so the verifier is 96
  random characters.
  - iPhone, iPad and Mac use the system sign-in sheet. Android uses the browser and the
    `reel://` link.
  - The sign-in in progress is saved, so it still finishes if Android closes the app meanwhile.
  - The `state` value is checked, and each sign-in can be used once.
  - Apple TV and Android TV say sign-in isn't available there yet.
- **Tokens** last 31 days and are refreshed a day before they end. A refused token or refresh
  signs the app out and says so.
- **The list** is read 1,000 rows a page, with NSFW titles included so the content rules can
  judge them.
  - MAL ids are matched to AniList titles through the mapping, and AniList supplies the details.
  - MAL's own genres and rating are kept, so a title MAL labels Hentai (or rated `rx`) is
    always blocked, whatever AniList says.
- **Statuses and scores translate both ways:**
  - watching ↔ Watching
  - plan_to_watch ↔ Planning
  - completed ↔ Completed
  - on_hold ↔ Paused
  - dropped ↔ Dropped
  - A rewatch is MAL's Completed plus `is_rewatching`.
  - Scores convert between 0–100 and MAL's 0–10.
- **Saves** are one PATCH of the list status, carrying only the fields that changed.
- **Everywhere else** MyAnimeList appears beside the other two: a Settings row and page,
  *Score on MyAnimeList*, and a Status check. Anime Mode's Library uses the first connected
  service, in the order AniList, MyAnimeList, Kitsu.

**Tests:** Android has 133 tests, 7 of them new. They cover reading a list, statuses and scores,
the change form, MAL's labels surviving the match, the PKCE sign-in (verifier, state check,
single use), the code exchange, saves and signing out. The same cases are in
`ReelTests/MyAnimeListTests.swift`. The Linux harness runs 57 tests.

## 17. Phase 5 status (2026-11-29): player parity

**AniSkip.**
- **Timings.** Openings, endings and recaps come from `api.aniskip.com`, by MAL id and episode;
  Cinemeta episodes reach their MAL entry through the mapping.
- **Length matching happens in the app.** AniSkip's own length filter is very tight: a file
  30 s off gets nothing (checked 2026-11-29). So every timing is requested, and the one taken
  on the length closest to the file's is used, within 20 s. Endings are kept inside the file.
- **Apple.** The segments become chapters, so the Skip button, auto-skip, the scrubber marks
  and Up Next timing all use them. A file's own named chapters win.
- **Android.** It shared none of that logic, so it moved into the core (`SkipPlan`). Android now
  has a Skip Intro / Skip Recap / Skip Credits button. Its "Skip intros/recaps automatically"
  switches, which did nothing before, now work. Up Next starts at the ending.

**Sub or dub.** A new *Anime audio* setting: *Japanese with subtitles* (the default) or
*English dub*.
- **Subtitles:** Japanese audio, and the **full** subtitle track in your language rather than
  "Signs & Songs" (a forced track counts as signs).
- **Dub:** English audio, plus the signs-only track when there is one.
- **Order of precedence:** a series' own remembered choice still wins.
- **Ranking:** dub fans get dual-audio and dub releases first; sub fans get dub-only releases
  last.

**Up Next from a batch.** The next episode is ranked from the **same torrent** first, as long as
it's cached, ahead of any other release. Up Next's preparation does the same. Before, only
Torrentio's binge group (the same kind of release) was preferred.

**Styled subtitles (beta, on by default on both platforms since 2026-11-29): Settings → Player.**
- **Apple:**
  - The engine is opened with `preserveASSMarkup`, and its raw event lines are rebuilt into a
    script with `ASSScriptBuilder`. `swift-ass-renderer` 1.3.3 draws it through libass, in a
    layer the shape of the picture (fit or fill).
  - The file's attached fonts are added to libass as memory fonts, and CoreText supplies system
    fonts. Fonts that arrive after the first frame bring a new renderer.
  - Drawing is timed by the engine's source clock, moved on smoothly between its updates.
  - Any other track, or a failure, falls back to plain text with the ASS tags removed. Raw
    markup never shows.
  - The packages are `SwiftAssRenderer`, pinned to a revision because its test target follows a
    branch, and `SwiftLibass` 1.5.
- **Android:** `ass-media` 0.5.1 (libass, MIT) in its CUES mode, so libass draws into Media3's
  subtitle view.
  - Matroska ASS tracks and sidecar `.ass` files go to it. Subtitle timing and Picture in
    Picture keep working.
  - It is built against Media3 1.8, and compiles and packages with Reel's 1.9.4. The APK gains
    libass, about 3 MB per ABI. 0.6.0-beta01 would need Media3 1.11.
- **On by default** at the owner's request. Neither side can be checked from CI, so the switch stays for turning it off.
- **To check on a device:**
  - positioning in fit and fill;
  - fonts on Apple TV (memory);
  - Picture in Picture on Apple, where the engine's own compositor gets the raw lines;
  - performance on a 4K TV;
  - external `.ass` files.

**Tests:** Android 143. The Linux harness runs 67 tests, covering AniSkip, anime tracks and
ASS text. The Swift ranking test is in `RankingTests.swift`.

## 18. Phase 6 status (2026-11-29): extras

**Filler and recap badges.**
- **Source.** Episode lists mark filler and recap episodes, using MyAnimeList's flags through
  Jikan (`api.jikan.moe/v4/anime/{mal}/episodes`, no key, about 3 requests a second).
  HayaseDB has no episode data (§9.8), so it can't provide these.
- **Caching and mapping.** Flags are kept on disk for a week per title, with up to 15 pages read
  for long series. Cinemeta episodes reach their MAL entry through the mapping.
- **Skipping.** A new *Skip filler episodes in Up Next* switch (off by default) makes Up Next
  pass over filler and recap episodes.
- **Not checked live.** Jikan's API host couldn't be reached from the build machine: the
  connection was cut at the egress proxy. The client follows Jikan's documented episode format
  and is tested against it.

**Send to Real-Debrid.**
- **Adding.** Releases Real-Debrid hasn't cached get *Add to Real-Debrid* in the source list's
  menu. Reel fetches them without playing, two at a time, with the rest waiting, using the same
  single-file fetch as Phase 3b. A stall counts only after 30 minutes, since nobody is waiting at
  a screen.
- **Alerts.** Each release brings a "Ready to play" alert when it's done.
- **Where it shows.** The queue appears at the top of Downloads as *On Real-Debrid*, with
  progress, speed, Play, Try Again and Remove. Remove also deletes the torrent if Reel added it
  and it isn't finished.
- **Restarts.** The queue is kept across restarts. A fetch picks up again because the same
  torrent is found in the account.
- **Tests:** Kotlin 4 (ready, failure and retry, two at a time, restart). Swift 3, in CI.

**Release feeds.**
- **Settings → Content → Release Feeds** takes any RSS feed address. SubsPlease (1080p) and
  Nyaa (English-translated anime) are offered as suggestions.
- **Checking.** Feeds are read when the app opens, at most every half hour. A new release of
  something on My List, or of a title your anime lists say you're watching (Watching or
  Rewatching), brings an alert such as "Frieren 29 is out from SubsPlease."
- **Matching.** A release name is reduced to its show title, without the group, tags, episode
  number or extension, and compared with the title's names (display, romaji and English).
  Batches are left out.
- **No floods.** A feed's first read only learns what's already there, and each release is
  reported once.
- **Security.** XML is read with external entities and DTDs off.
- **Tests:** Kotlin 4 (RSS, show titles, new-once-and-no-flood, broken feed); Swift parser tests
  in the harness, plus the store's test in CI.
- **Not done:** checks while the app is closed (Apple background refresh, Android work
  scheduling).

## 19. No built-in keys (2026-11-29)

**Reel ships no API keys, client IDs or secrets.** Every service that needs one takes yours,
entered in Settings:

| Service | What you provide | Where it's made |
|---|---|---|
| Debrid (Real-Debrid, AllDebrid, Premiumize, TorBox) | API key | the service's account page |
| Trakt | Client ID and secret | trakt.tv/oauth/applications (redirect `urn:ietf:wg:oauth:2.0:oob`) |
| TMDB | API key or read token | themoviedb.org/settings/api |
| AniList | Client ID | anilist.co/settings/developer (redirect `reel://anilist`) |
| MyAnimeList | Client ID | myanimelist.net/apiconfig (type "other", redirect `reel://mal`) |

**Services that need no key:**

- **Kitsu.** Sign-in sends only the email and password. Checked 2026-11-29: with no client,
  `kitsu.io` checks the password; a made-up client is refused. The published Kitsu web
  client that was in the apps is gone.
- **Cinemeta, Torrentio, the OpenSubtitles addon, AniList reads, ani.zip, AniSkip and Jikan.**

**Storage.** AniList and MyAnimeList client IDs are kept in the Keychain on Apple and in
encrypted storage on Android, shared by every profile; each profile still signs in to its own
account. Sign-in stays disabled until an ID is entered. On Apple TV and Android TV, which can't
sign in to these two, the field isn't shown.

**What to know.**

- The repository's history still holds the AniList and MyAnimeList client IDs that were built
  in earlier. They are public identifiers, not secrets. You can delete those clients on AniList
  and MAL if you want them unusable.
- The MAL "web" client's secret was shared in chat, never in the repository. Delete that client
  or reset its secret.

## 20. Sources are addons; any number of debrid services (2026-11-30)

**No built-in source.** Reel ships no torrent indexer and no addon address. Releases come only
from the Stremio addons you add by pasting their install link, such as Torrentio, Comet,
MediaFusion or a self-hosted copy. There is no Torrentio-specific code left: no server setting,
providers, language order or results-per-quality. Those options are set on each addon's own
configure page. Reel's own rules apply to every addon alike: hidden qualities, maximum size,
minimum seeders and Instant only. Existing installs lose their built-in Torrentio and are asked to
add an addon (a choice made on purpose: no address stays in the app).

**Two kinds of addon result.**
- *A link* (an addon set up with your debrid key): played through the addon, with its ⚡ cached
  mark, as before. The torrent's hash is read from the link's path, so the same file from two
  addons is one row and can be fetched on another account.
- *A bare torrent* (an addon set up without a debrid service): Reel does the debrid part itself.

**Debrid services: an ordered list.** Settings → Sources → Debrid services takes any number of
accounts (Real-Debrid, TorBox, AllDebrid, Premiumize, Debrid-Link, EasyDebrid, Offcloud, Put.io),
each with its own key, tested against the service's account page, and reordered by hand. The old
main and second service become the first two entries. Keys stay in the Keychain / encrypted
storage, one per service.

**Cache checks.** TorBox (`checkcached`) and Premiumize (`cache/check`) are asked which bare
torrents they have; those are marked *Instant · TorBox*. Real-Debrid and AllDebrid no longer let
apps ask, so with one of them in the list a bare torrent shows *Not checked*: with Instant only on
it stays listed, and Play adds it and takes it back off unless it is ready within 8 seconds.

**Fetching what nobody has.** With Instant only off (any title), or for anime in Anime Mode,
releases no service has are listed too (those with no seeders are dropped). Play tries the best
one on the first account that can fetch it: Real-Debrid, TorBox, AllDebrid or Premiumize, each
driven through its own API (`DebridFetchers`). An account problem (refused key, full account, a
limit) moves the same release to the next account; a release problem (stalled, dead) moves to the
next release, up to 3. The waiting screen, the send-to-debrid queue, "prepare the next episode"
and the ready alerts name the service doing the work.

**Not checked against live accounts.** The TorBox, AllDebrid and Premiumize clients follow each
service's published API and are tested against answers shaped like theirs; no key was available
here to run them for real.

**Tests:** Kotlin 167 (new: TorBox, AllDebrid and Premiumize fetches, cache checks, marking,
account migration, account-versus-release errors, instant-only); Swift 79 in the Linux harness
(new `DebridAccountsTests`), with the parsing and store tests in CI.

**Follow-ups (2026-12-01).**
- *Ready releases still being moved.* A release an addon marked ready can answer "downloading"
  for a moment while Real-Debrid moves it into the account. Reel now asks again every 2 seconds,
  up to 4 times, before saying so, and no longer counts that as a failure of the release.
- *Use my debrid services* also works for **Comet**: its settings are base64 JSON in the path, so
  the service and key (and the newer list of services) are swapped in per account, keeping the
  rest of what was set on Comet's page. MediaFusion's settings are encrypted by its own server,
  so it still needs setting up there.
- *Remembering what was ready.* Torrents that played at once, or that an addon marked ready and
  that resolved, are remembered per service for two weeks (`ReadyMemory`). A bare torrent from an
  addon without your key then shows as ready on Real-Debrid or AllDebrid; one that turns out not to
  be is forgotten. Tests: Kotlin 171, Swift 82.
