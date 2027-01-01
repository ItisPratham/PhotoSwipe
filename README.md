# Album Sweep

**An open-source, private photo cleaner for iPhone.** Swipe left to mark a photo
for deletion, swipe right to keep it. Nothing is deleted until you review the
batch and confirm it.

It also finds duplicates, groups photos by the people in them, and searches your
library from a description. All of that runs on the phone. Album Sweep has no
account, no ads and no tracking, and it never uploads your photos.

This is a portfolio project, built in Swift and SwiftUI. On an iPhone 14 Plus, a
warm search over a 30,000-photo index takes about 30 ms
([all measurements](#final-v6-handoff)).

[![Watch the Album Sweep video on YouTube](https://i.ytimg.com/vi/BkitWdQ0-_o/maxresdefault.jpg)](https://youtu.be/BkitWdQ0-_o)

**[Watch the video on YouTube](https://youtu.be/BkitWdQ0-_o)**

| Swipe, review, delete | Mark for deletion | Browse | Biggest files |
| :---: | :---: | :---: | :---: |
| <img src=".github/images/swipe-review-delete.gif" width="200" alt="Swiping right to keep and left to mark, then reviewing two marked photos and deleting them"> | <img src=".github/images/clean-swipe.png" width="200" alt="A photo dragged left in the Clean tab, showing the Delete stamp"> | <img src=".github/images/browse.png" width="200" alt="The Browse tab with On this day, Albums, Videos, Screenshots, Biggest files, Duplicates and Categories"> | <img src=".github/images/biggest-files.png" width="200" alt="Biggest files, a photo grid sorted by size, with kept photos ticked"> |

These are captures of the app running in the iOS Simulator, with CC0 and
public-domain photos as the library.

Current version: **6.2** (iOS 18+). Version 6.2.1, a small round of fixes, is
being tested on a phone. The app is called **Album Sweep** and ships as
`com.prathamshah.albumsweep`. The Xcode project, its targets, the module and
the source folders keep `PhotoSwipe` as a codename.

The v6 feature set is complete. What was measured, what was left unmeasured, and
what I got wrong along the way are in the handoff below and in `LEARNINGS.md`.

---

> **License:** the code is under the [MIT License](LICENSE). The Core ML models
> are not in this repository and keep their own terms: PE-Core-S16-384 and
> AuraFace-v1 are published under Apache 2.0. Exact source revisions, checksums,
> conversions, and AuraFace's unresolved training-data provenance are recorded in
> `THIRD_PARTY_LICENSES.md` and generated provenance files.

Bug reports and small fixes are welcome. Start with
[CONTRIBUTING.md](CONTRIBUTING.md).

---

## Compared with Apple Photos

Photos already does a lot of this. Album Sweep works on the same library and is
mainly for getting through a big cleanup. I checked the Apple column against the
iOS 27 iPhone User Guide on 1 January 2027.

| | Album Sweep | Apple Photos (iOS 27) |
| --- | --- | --- |
| **Cleaning up** | Swipe each photo to keep or mark it, then review and delete one batch. It remembers what you've already judged. | [Delete one photo at a time, or select several](https://support.apple.com/guide/iphone/delete-or-hide-photos-and-videos-iphb4defbde9/ios). The guide describes no swipe review. |
| **Duplicates** | Groups bursts and near-identical shots, suggests which to keep, and has a sensitivity control. | [Finds duplicates and merges them](https://support.apple.com/guide/iphone/merge-duplicate-photos-and-videos-iph1978d9c23/ios). Nothing to scan or set up. |
| **Search** | Describe a photo on any iPhone with iOS 18 or later. Needs the search model. | [Dates, places, text, captions and categories](https://support.apple.com/guide/iphone/search-for-photos-and-videos-iph392d77d5f/ios) on every iPhone. Describing a photo needs Apple Intelligence (iPhone 15 Pro, or 16 and later). |
| **People** | Groups faces after a scan you start, and lets you swipe through one person's photos. Needs the face model. | [Groups people, dogs and cats](https://support.apple.com/guide/iphone/find-and-name-people-and-pets-iph9c7ee918c/ios) on its own. |
| **Categories** | Receipts, documents, whiteboards, food, pets and memes, each ready to swipe. | [Receipts, identity documents, handwriting, illustrations and QR codes](https://support.apple.com/guide/iphone/find-receipts-qr-codes-edited-photos-iph995007f21/ios), among others. |
| **Biggest files** | Photos and videos sorted by size. | [Sorts by date added or date taken](https://support.apple.com/guide/iphone/sort-and-filter-the-photo-library-iph2e66e2f2c/ios). iPhone Storage in Settings can [suggest large files to review](https://support.apple.com/105061). |
| **Syncing, editing, sharing** | None. | All built in. |

If you only want to merge exact copies or find one photo, use Apple Photos.
Album Sweep is for sitting down and clearing out thousands of them.

---

## How the app is organised

Four tabs, each with its own navigation stack, plus a settings gear in every
tab's toolbar.

| Tab | What it does |
| --- | --- |
| **Clean** | Lands straight in the default deck: every photo, oldest first, skipping anything you've already judged. |
| **Browse** | A day-grouped grid of the library. Tap a photo or day header to start swiping from there. Entry points at the top for **On this day**, **Albums**, browse-first grids for **Videos**, **Screenshots**, and **Biggest files**, plus **Duplicates** and the opt-in **Categories** (Receipts, Documents, Whiteboards, Food, Pets, Memes). |
| **Search** | Describe a photo ("dog on the beach") and get ranked matches, worked out on the phone. Person chips narrow the results to a face cluster. Tap a result to inspect it, or send the whole ranked list to the deck. Needs a search model installed (see below); without one the tab says so and nothing else changes. |
| **People** | Opt-in on-device face scan. A grid of people; open one to browse or swipe through their photos. “Also with…” lists only people who actually share a photo, then opens those shared photos as a grid. Rename, merge, hide, and answer merge suggestions. Select photos in a person to move them to someone else or to a new person, and file the ones the scan left in **Unsorted faces**. |

**Settings** (gear) holds the read-only **Activity** log, the **Swipe up
does…** choice (favorite, or add to a chosen album), a replay of the first-run
tutorial, **Contact support** (pre-fills app and iOS version), **Reset review
history**, **Delete People data**, **Delete Search data**, and
**Acknowledgements**. The two deletes empty that feature's stored analysis and
switch its opt-in back off, so it asks again before it scans.

Every entry point feeds the same deck engine through a `DeckSource` value, so
reviewed-skipping, undo, marks, and batch delete behave identically everywhere.

## How it works

Three things read your photos: duplicate detection, face clustering, and
search. Duplicate/category analysis keeps its 256 px PhotoKit image; PE-Core
requests a separate 384 px source during the same index pass. Each writes its
results as optional columns on a single index. A scan computes only what is
missing, so opting into a second feature later backfills the gap.

Everything runs on the phone. The models are Core ML, the maths is Accelerate,
and nothing is uploaded.

## Highlights

**The swipe deck**
* Fast swipe-to-decide review with direction tint, Keep/Delete stamps, drag-to-tilt,
  and multi-step undo (up to 50 swipes back).
* **Swipe up** keeps the photo and favorites it in Photos, or adds it to an
  album you pick once in Settings. No system prompt; undo reverts it.
* **More like this** on any photo card opens a deck of its nearest neighbours
  (from the Duplicates index), nearest first.
* Decisions persist, so a photo you've judged never comes back.
* Fullscreen pinch-to-zoom inspector with clamped, rubber-banded panning.
* Decks and grids keep your place across tab switches and refresh silently
  when the library changes underneath them.
* Fully VoiceOver-accessible, with an interactive first-launch tutorial and an
  animated launch screen.
* Long photo grids get a drag-to-scrub scrollbar (DMScrollBar, pinned) that
  appears only while scrolling. Native scrolling and VoiceOver are untouched.

**Ways in**
* The whole library, oldest first (the Clean tab).
* Any **album**, or jump into the timeline from a specific **day** or photo.
* **Screenshots** — browse every system screenshot before starting an
  oldest-first cleaning deck (metadata, no ML).
* **On this day** — photos taken on today's date in earlier years, when there
  are any.
* **Categories** — an opt-in on-device pass sorts photos into Receipts,
  Documents, Whiteboards, Food, Pets, and Memes. Each category is a
  Browse-style grid you can swipe from any photo. See *Categories* below.
* **Videos** — browse all videos first, then review them in the deck: poster first, then muted looping
  autoplay, a duration badge, tap to play/pause, a scrubber to seek, and a
  per-card mute toggle. Videos get a playable preview in the review grid too.
* **Biggest files** — browse photos and videos sorted by on-device size before
  starting the same largest-first deck, to reclaim the most space fastest.
* **Duplicates** — an on-device scan groups camera bursts and near-identical
  shots; open a group to review just those, with the keeper suggested by a
  weighted score (sharpness, face quality, pixel count, and Vision's
  aesthetics) rather than pixel count alone.
* **People** — an opt-in on-device face scan clusters your photos by the people
  in them. Open a person to swipe through only their photos — the whole set,
  a single day, or from a chosen photo onward. “Also with…” filters out people
  with no shared photos and opens the shared set as a Browse-style grid. You
  can rename, merge, or hide people, and move photos from one person to
  another when the grouping gets someone wrong.

**On the home screen**
* A **widget** in small and medium sizes shows how much space you have freed
  this month and how many photos are waiting to be deleted. The medium one adds
  a seven-day activity strip and a Clean link. An extension can't read the app's
  own files, so the app writes a small summary to a shared App Group container
  and the widget reads that. If the summary isn't there yet it says "Open
  Album Sweep to update" instead of showing zeroes it can't stand behind.
* **Siri and Shortcuts**: "Start cleaning in Album Sweep" (Screenshots, Biggest
  files and Duplicates work as starting points too), "How much space have I
  freed with Album Sweep", "How many photos are marked in Album Sweep". The two
  questions answer straight from that summary, without opening the app or
  touching your library.
* **Deep links**: `photoswipe://clean`, with `?entry=screenshots`,
  `?entry=biggest` or `?entry=duplicates`. A link that arrives during
  onboarding or the launch splash waits until you are through them, then
  replaces whatever Clean was showing rather than piling up screens.

**Safe, batched deletion**
* Swiping only *marks* photos. A **Review** screen lets you spare anything before
  a single confirmed batch delete.
* After deleting, Album Sweep shows the space reclaimed and logs every batch in a
  read-only **Activity** history.

## Search

Search is opt-in and stays on the phone. The embedding pass rides along with
the scan that already runs for duplicates and categories, and asks for the
384 px source PE-Core needs while it is there. Each photo ends up with one
vector stored as another optional column on the duplicate index.
Typing runs the query through the text tower and ranks everything by cosine
similarity in a single Accelerate matrix-vector product.

Results come from two paths, merged into one ranked list. A query of one or
two words that names something in Apple Vision's label taxonomy — "beach",
"wedding", "birthday cake" — first collects the photos the scan already
labelled with it; those are ranked among themselves by the model and shown
first, with no score floor, because the label has already vouched for them.
Everything else is the model's own ranking, filtered by a measured cosine
floor and a margin below the best match, and de-duplicated against the first
group. A divider separates the two when both are present. A query that
names nothing in the taxonomy, or that runs longer than two words, is answered
by the model alone exactly as before.

Short queries are embedded as "a photo of X", because CLIP text towers are
trained on captions rather than bare nouns. Every score then has the photo's
score against a neutral "a photo" partly subtracted, which pushes down the
images that match any text at all.

The search field stays pinned above the results rather than scrolling away
with them, and recent searches can be cleared from their own header.

The labels come from `VNClassifyImageRequest`, which the scan has always run
for Categories. Vision is an OS framework and bundles no model of its own.
Storing those labels for search recall rather than category precision changed
the storage rule, so the first scan after upgrading re-runs the labelling pass
once over the whole library; Categories is empty until it finishes and then
returns unchanged.

Model weights are not in the repository. Release search uses
**PE-Core-S16-384**, converted into separate Float16 Core ML image and text
towers by `scripts/convert_pe_core.py`.

PE-Core uses CLIP BPE with a 32-token context, squashes the full image to
384×384, and normalizes RGB pixels with mean/std 0.5. Switching to its pinned
fingerprint clears older search vectors before reindexing. If it is absent, the
Search tab says the model isn't available. Everything else in the app carries
on as usual.

The optional compilation phase compiles only the packages it allowlists,
PE-Core's two towers and AuraFace, and a Release build fails outright if one of
them is missing.

## Final V6 handoff

Every limitation recorded at the v6 review has been fixed: streaks now age from
the last swipe, the widget summary waits for the review file to reach disk,
Search reports a failed query over existing results, Settings names the
installed model, and the retired models' compiled products were cleaned out of
the bundle.

The simulator build passes 78 regression tests, beside the two performance
classes (`SearchPerformanceTests` and `FacePerformanceTests`) that only run
where the model packages are installed.

Validated on device: signed App Group access from both the app and the widget,
widget rendering from the shared summary, and all three intents through
Shortcuts and Siri.

PE-Core's search latency, memory, and projected scan time are now measured on a
phone, with the retired models kept beside them for comparison. A cell reads
"not recorded" where that model was never measured for it.

| Measurement | MobileCLIP S2, 14 Plus | SigLIP 2, 14 Plus | PE-Core-S16-384, 14 Plus |
| --- | --- | --- | --- |
| Cold load and first query | 8.3 s | 7.0 s | 3.18 s |
| Text query, warm | 6.5 ms | not recorded | 3.9 ms |
| Ranking 30,000 vectors | 2.4 ms | not recorded | 2.1 ms |
| Warm query, end to end | 35.9 ms | 22.6 ms | 29.4 ms |
| Image embedding, per photo | 26.1 ms | 22.2 ms | 35.8 ms |
| Projected inference for 30,000 photos | 13 min | not recorded | 18 min |
| Process footprint holding the index and both towers | 169.2 MB | 550.3 MB | 111.8 MB |
| Search matrix, 30,000 x 512 Float32 | 58.6 MB | not recorded | 58.6 MB |
| Search bundle cost | 193 MB | 720 MB | 166 MB |

`SearchPerformanceTests` produces these: MobileCLIP S2 and SigLIP 2 on an
iPhone 14 Plus (A15) on 2026-09-05, PE-Core on the same iPhone 14 Plus (A15)
on 2026-09-19, run twice with all five tests passing — so every column is the
same phone and the comparison is like for like. PE-Core's column is the
first run's medians; the second agreed within 5% on every row. The same
2026-09-05 run on an iPhone 14 Pro (A16) is recorded in the engineering notes.

Search got faster on every measure but one: cold load fell from 8.3 s to
3.18 s, the warm text query from 6.5 ms to 3.9 ms, and the footprint from
169.2 MB to 111.8 MB, a fifth of SigLIP 2's and well under the test's 500 MB
budget. Indexing is the one regression, about 37% slower per photo (26.1 ms to
35.8 ms), because the tower is fed a 384 px square rather than 256 px; 30,000
photos are roughly 18 minutes of inference instead of 13, excluding the
thumbnail loading the shared scan overlaps. Every one of those numbers times a
single ranking pass.

The label-first path (the second rank pass, the label lookup and the baseline
subtraction) is benchmarked separately, and the first measurement found the
worst query in the app. On the 14 Plus it took **1.79 s**, six times the
300 ms budget, and nearly all of it was one thing: the per-query fetch
and decode of every categorized row, 1.62 s at 30,000 photos of 24 labels.
Everything else together was 158.9 ms. That fetch is now a labels-to-assets
postings index built once in the `SearchIndex` actor and rebuilt only when the
stored labels change, so the query does a dictionary lookup instead. On the
same 14 Plus the full label-first query is now **55.8 ms** against 1.79 s
before, beside 30.0 ms for the model-only query, and the one-time build is
1.79 s off the main thread at the same warm-up that loads the text tower.

The face path is measured on the same phone: AuraFace embeds an aligned face in
**5.5 ms** (median) after a 3.03 s cold load and first face, and clustering
takes **153.2 ms** for 5,000 faces and **669.7 ms** for 20,000 — so a
20,000-face library re-clusters in well under a second.

The whole Release app is 303 MB: PE-Core's two towers are 166 MB (45 MB image,
121 MB text, compiled) and AuraFace is 125 MB.

Still unrecorded: the long scrollbar endurance run and the accessibility sweep.

V6 is closed. Nothing follows it.

## Version history

| Version | Added |
| --- | --- |
| 1.0 | Swipe deck, undo, one confirmed batch delete |
| 2.0 | Onboarding you swipe through, app icons |
| 2.1 | `DeckSource`, Browse as home, albums, zoom inspector |
| 3.0 | Video in the deck |
| 3.1 | Largest-first order |
| 3.2 | Duplicate grouping, SwiftData, iOS 17 |
| 4.0 | Tab bar, People face clustering |
| 5.0 | Screenshots, 50-step undo, swipe up to favourite or file |
| 5.1 | More like this, keeper scoring |
| 5.2 | Categories, On this day, merge suggestions, Also with |
| 6.0 | Search, fast scrollbar |
| 6.1 | Widget, App Intents, deep links, streaks |
| 6.2 | PE-Core search model, AuraFace faces, label-first search |

## Why deletion is batched

iOS never lets an app silently delete photos — every deletion is confirmed
through the system Photos dialog, by design. So Album Sweep marks as you swipe,
then deletes the whole batch behind **one** system prompt. Deleted photos go to
the system's *Recently Deleted*, recoverable for ~30 days.

## Categories

The Categories screen (from Browse) is opt-in and runs entirely on-device. For
each photo it uses the same 256 px index thumbnail and runs
Vision's built-in scene classifier (`VNClassifyImageRequest`), the cat/dog
detector, and text-rectangle detection, and measures sharpness (Laplacian
variance) and aesthetics. The results are stored as optional
columns on the duplicate index, with no bundled model or new license. Rules
over those signals bucket each photo into its first
matching category (receipt before document, never a meme if it's a system
screenshot). Rules lean toward precision: a label needs a clear confidence
and text coverage alone never makes a document. Once opted in, the Categories
screen refreshes new photos incrementally.

## Duplicate detection

The Duplicates finder is opt-in and runs entirely on-device. It warns before
starting, shows cancelable progress, and caches its work so re-scans are
incremental. It uses PhotoKit burst grouping plus Vision image feature prints
(`VNGenerateImageFeaturePrintRequest`) — whole-image similarity, **not** face
recognition. Matching is library-wide, so the same shot saved twice years apart
still groups. A Sensitivity control tunes how aggressively shots are grouped
(re-grouping only, no rescan), and the screen auto-refreshes as your library
changes.

## People / face clustering

The People feature uses an on-device face-embedding pipeline:

1. **Detect** — Vision's `VNDetectFaceLandmarksRequest` finds faces and their
   5 landmark points.
2. **Align** — a similarity transform (the canonical ArcFace/AdaFace template)
   warps each face to a 112×112 crop, eyes-level.
3. **Embed** — AuraFace-v1 (optional Core ML model) produces a 512-d vector
   for each face.
4. **Cluster** — cosine-distance greedy clustering + centroid-merge groups
   faces by identity.

All processing is **on-device**. Nothing about your faces is sent anywhere.
Opening the People tab performs no scan, photo fetch, model load, or face-index
read before you opt in. A scan starts only from the explicit Scan/Rescan
button, shows determinate progress, can be cancelled, and is incremental (only
new photos are scanned on re-runs; a photo whose image could not be loaded is
retried next time rather than remembered as "no faces"). Returning to the tab
after opting in loads saved clusters but never starts a scan automatically.

Grouping is not tunable. The threshold is pinned at
`FaceClusterer.defaultThreshold`, so everyone gets the same grouping and
nothing re-partitions your people behind your back. For the everyday case of
one person split in two, the People screen lists **possible matches** (cluster
centroids just under the merge floor) and asks "Same person?" — Yes merges, No
is remembered per pair. Rename people, merge two clusters, or hide ones you
don't care about; normal navigation and incremental re-scans keep those edits.
Hidden people stay reachable from a row above the grid so they can be restored.
Each person's cover crops to their detected face, chosen by a capture-quality
score.

When a person holds photos of somebody else, open them, tap **Select photos**,
tick the wrong ones and move them to another person or to a new one. The move
is remembered: a later scan never puts them back, and People will not offer to
merge the two again. To undo one, open the new person and merge it into the
old one.

A face turned too far from the camera, or too poor for the model to place, is
not allowed to be the only reason a person exists, which is where most of the
one-photo "people" came from. It groups like any other face, and the group it
lands in becomes a person if it holds a face that may start one or if enough
faces agree with each other. A group of such faces that matches somebody you
already have joins them instead. Whatever is left over waits in **Unsorted
faces**, a row above the people grid, where the same Select photos works. The
bucket is not a person: it has no name, it cannot be hidden or merged, it is
not offered as a Search person chip, and it is not in the people count. Every
scan looks at it again, so a person who later gains a good photo picks up their
poor ones. People you already have are left exactly as they are.

### Producing the face model (one-time, owner action)

The Core ML model is produced from the pinned official AuraFace ONNX checkpoint:

```sh
python3 -m venv .venv && source .venv/bin/activate
pip install torch coremltools numpy onnx onnx2torch onnxruntime huggingface_hub
python scripts/convert_auraface.py
```

Leave `AuraFace.mlpackage` and its provenance in `PhotoSwipe/Resources/`; the optional-model
build phase compiles it automatically. Do not add it to Sources again. Without it
the People scan shows a "face model not installed" state — all other features
work normally. The checkpoint, the ONNX alternative, and the converted package
are all git-ignored.

### Attribution

AuraFace-v1 is published under Apache 2.0. Its model card does not fully document
training-data provenance. Details are in `THIRD_PARTY_LICENSES.md` and in-app
under **Settings ▸ Acknowledgements**.

## Requirements

* Xcode 16 or later (currently built with Xcode 27)
* iOS 18.0 or later
* A physical iPhone or iPad — the Simulator has no real photo library

## Building

```sh
open PhotoSwipe.xcodeproj
```

In Xcode: select the **PhotoSwipe** target → **Signing & Capabilities** → choose
your Apple Developer Team, then build and run on a connected device. The widget
needs the **App Groups** capability with `group.com.prathamshah.albumsweep` on
both the app and the `PhotoSwipeWidget` target. Without it the app still runs;
the widget and the two read-only intents just have nothing to read.

Every Core ML package is git-ignored. Debug builds work without them and disable
the features they back; Release builds require all three packages and their
provenance files. The committed Xcode project is
the source of truth. The marketing version is set once at the project level
(`MARKETING_VERSION`) and `Info.plist` reads it from there, so a release bump
is one edit.

## Tech Stack

* Swift + SwiftUI (MVVM, async/await — no Combine). One third-party Swift
  package: DMScrollBar, pinned to a reviewed revision.
* WidgetKit + App Intents — home-screen widget, Siri phrases, and Shortcuts
* PhotoKit — fetch, thumbnail-first loading, library-change observation, and
  batched delete
* AVFoundation / AVKit — video playback in the deck
* Vision — face detection/landmarks (People) and feature prints (Duplicates)
* Core ML — AuraFace-v1 face embedding and PE-Core-S16-384 image/text embedding
  (fp16, on-device)
* Accelerate / vDSP — feature-print distances and cosine-similarity clustering
* SwiftData — on-disk stores for the duplicate index and the face/people index

## Privacy & data

* **Everything is on-device.** No sync, no accounts, no analytics, no network
  calls beyond iCloud photo downloads handled by PhotoKit itself.
* Because state is local, reinstalling the app or moving to a new device starts
  the review history and indexes fresh — a deliberate trade-off for
  zero-server privacy.

Where each piece of state lives:

| State | Storage |
| --- | --- |
| Reviewed and marked-for-deletion photo IDs | JSON file, `Application Support/review.json` (debounced writes; migrated from `UserDefaults` on first launch after 4.1) |
| Activity log and total space freed | `UserDefaults` |
| Swipe-up choice (favorite / album id + title), categories, People, and Search scan opt-ins | `UserDefaults` |
| Per-asset byte-size cache (Biggest files) | `UserDefaults` |
| Duplicate index (feature prints, sizes, sharpness, aesthetics, category signals, search embeddings and model fingerprint) | SwiftData, `Application Support/duplicates.store` |
| Face index (embeddings, people, names, hides, declined merges) | SwiftData, `Application Support/faces.store` |
| Per-day swipe activity and the last session time (streaks) | inside `review.json` |
| Recent search queries | `UserDefaults` |
| Widget/intent summary (marks, freed space, streak, 7-day activity) | JSON file in the `group.com.prathamshah.albumsweep` App Group container |

The App Group file is the only thing extensions can read. The app writes it as
one complete snapshot, never a partial update, and neither the widget nor the
intents fall back to the app's private container.

The two SwiftData indexes deliberately use separate files: a shared default
store would let each container migrate the other's tables away on open.

## Project Structure

```
<repo root>/
├── PhotoSwipe.xcodeproj
├── PhotoSwipe/
│   ├── App/                 # @main entry
│   ├── DesignSystem/        # Theme tokens
│   ├── Models/              # DeckSource, PhotoAsset, SwiftData rows, UI aggregates
│   ├── Services/            # PhotoKit, stores, scan + grouping pipelines
│   ├── ViewModels/          # Per-screen state, serialized scan queue
│   ├── Views/               # SwiftUI screens and components
│   └── Resources/           # Assets, Info.plist, .mlpackages (ignored)
├── PhotoSwipeWidget/        # WidgetKit extension (reads the App Group summary)
├── PhotoSwipeTests/         # Tokenizer, retrieval, face grouping, streak, summary, link tests
├── scripts/                 # convert_pe_core.py, convert_auraface.py
├── Design/                  # Owner-supplied app-icon source SVGs
├── CONTRIBUTING.md          # Bug reports, building, pull requests
├── LICENSE                  # MIT
└── THIRD_PARTY_LICENSES.md  # Model and DMScrollBar license notes
```

`PhotoSwipe.xcodeproj` is hand-managed and authoritative. Edit it in Xcode, or
edit the pbxproj by hand and check the result with a build. There is no spec to
generate it from. Converter fixtures stay local.

Shared agent instructions live in [AGENTS.md](AGENTS.md). Independent tasks use separate
branches and worktrees; one integrator verifies their combined changes. Every agent
should read that file before editing.

Run the shared Debug build and non-performance tests with an installed simulator:

```sh
xcrun simctl list devices available
./scripts/verify.sh --destination 'platform=iOS Simulator,id=<UDID>'
```

The command creates fresh build output and records the revision, source fingerprint,
commands and results. It rejects a pass if the source changes during verification.
Run `./scripts/verify.sh --release` separately with the local model packages installed;
this checks an unsigned Release build, not signing or an App Store archive. Device
behaviour and performance still need checks on a real phone.

`AGENTS.md`, `CONTRIBUTING.md`, `docs/DECISIONS.md`, `README.md`, `THIRD_PARTY_LICENSES.md` and
`LEARNINGS.md` are tracked. Other engineering notes, build briefs and personal
scratch notes stay local. Historical references in the decision log may therefore
point to files available only in the owner's original checkout.
