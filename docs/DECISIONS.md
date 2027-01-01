# Decisions

One line per decision, newest at the bottom of each section. Append only:
nothing above is ever edited, and a reversal is a new line saying "reverses
<date/ref>". `docs/` is local and not in the repo.

Format: `date · decision · why · where`. A few lines cite `chat <date>`, which
is a session transcript on the owner's machine rather than a document.

## Product and scope

* 2026-06-25 · Deletion is batched, never per swipe · PhotoKit raises a system confirmation on every delete call and it cannot be bypassed · brief v1 §2
* 2026-06-25 · Full library access or nothing · duplicates, biggest files, faces and search all enumerate the whole library, which a picker cannot serve · brief v1 §2, fix-47
* 2026-06-25 · Review state is local, never synced · reinstall means a fresh start, accepted for the MVP and kept as the zero-server stance since · brief v1 §2, brief v6 §10
* 2026-07-04 · No in-app restore of deleted photos · iOS already keeps them in Recently Deleted for about 30 days · brief v2 §1
* 2026-07-05 · Every entry point is a `DeckSource` filter on one deck engine, videos included · a second swipe implementation would fork the review state with it · brief v2 §1, brief v3 §1
* 2026-07-08 · Duplicates match library-wide, not inside a time window · a 15 s / 12-photo window missed re-downloads and memes saved twice · a896263
* 2026-09-03 · No bundled model in v5 · Apple's Core ML catalog duplicates `VNClassifyImageRequest`, which ships with the OS and costs no licence · brief v5
* 2026-09-03 · Swipe up is a third gesture (favourite or add to album), not a replacement for left and right · only deletes are gated by a prompt, so it stays instant · brief v5
* 2026-09-04 · Search is a fourth tab rather than a Browse entry · typing, browsing results, then swiping is a different mode of use and needs its own stack · brief v6
* 2026-09-04 · Blurry category removed · a 5th-percentile Laplacian score always selects a bottom slice, so visibly sharp photos landed in it · fix-24
* 2026-09-04 · Videos, Screenshots, Biggest files and shared-person results open a grid before the deck · the user wants the whole set first · fix-26
* 2026-09-10 · Arrow keys, space and cmd-Z in the deck · the owner runs the app on an M1 iMac as a Designed for iPad build · e54f600, chat 2026-09-09
* 2026-09-17 · Light mode removed, the app is dark only · the owner's call, made against a reference photo-deleting UI he liked · 1ac8400, chat 2026-09-17
* 2026-09-19 · Stay iPad-capable, `TARGETED_DEVICE_FAMILY = "1,2"` · the owner uses the app daily on the Mac, so narrowing to iPhone would break how it is actually used · fix-42
* 2026-09-19 · Limited photo access will not be implemented · every feature except the basic deck would need a second, picker-shaped data path · fix-47
* 2026-09-20 · App Store debut keeps version 6.2 · the app has six versions of history and the project already reports 6.2; restarting at 1.0 would break the tags and the README table · chat 2026-09-20

## Architecture and project setup

* 2026-06-25 · The Xcode project is committed and authoritative, so the app opens and builds with no generation step · cbcc682
* 2026-07-08 · iOS 17 minimum with SwiftData for the duplicate index · the owner chose to drop iOS 16 rather than gate SwiftData behind `@available` · abeabd0, brief v3
* 2026-07-08 · No third-party dependency unless one is genuinely required · brief v1 §4; DMScrollBar is still the only one
* 2026-09-03 · Each SwiftData index gets its own file · two containers on the default store migrate each other's tables away, and the damage shows up much later · 2aa9e52, LEARNINGS
* 2026-09-04 · One process-wide permit governs index scans · per-screen guards each looked correct alone and still let a second scan start on re-entry · fix-21
* 2026-09-04 · Scan limits are 1 scan, 4 assets in flight, 2 Vision analyses · recovers throughput after the one-at-a-time stability build without the old four-wide Vision pressure · fix-23
* 2026-09-04 · Widgets and intents read a summary file in the App Group, never `review.json` · the app writes, extensions only read · brief v6
* 2026-09-05 · Core ML packages are optional at build time · a fresh clone failed on "Build input file cannot be found" before the runtime gates could apply · fix-32
* 2026-09-19 · A Release build with a missing model package or provenance file fails outright · an archive would otherwise ship with Search and People gated off and no sign of it · fix-42
* 2026-09-20 · `project.yml` deleted; the `.pbxproj` is the only project description · xcodegen was never run over the committed project anyway · fix-60, 24a76b0
* 2026-09-20 · New test classes park inside existing test files · the pbxproj is hand-managed and a new file costs four hand-edited entries · fix-45, fix-55
* 2026-09-20 · Minimum raised to iOS 18, reversing the iOS 17 minimum set on 2026-07-08 · 17 was only ever SwiftData's floor, and 18 brings `#Index` and makes the two `#available(iOS 18)` guards around the aesthetics request dead code; DMScrollBar needs 14 and no Info.plist pins a version · fix-71, 93311ed

## Swipe, review and delete flow

* 2026-09-03 · Review decisions move from UserDefaults to a debounced `review.json` · every swipe re-serialised a multi-megabyte plist on the main actor · fix-02
* 2026-09-03 · The root view and tab shell hold stores as plain references, not observed objects · a swipe re-evaluated all three navigation stacks · fix-08
* 2026-09-04 · Multi-step undo caps the stack at 50 and clears it on a batch delete · brief v5
* 2026-09-05 · The summary publishes only after the review file is written · a crash inside the debounce window could advertise decisions the app had not kept · fix-31
* 2026-09-05 · A widget streak ages from the last decision, not the last publish · opening the app republished the snapshot and kept a dead streak alive · fix-31
* 2026-09-19 · The delete button says "Delete N photos", not "Delete permanently" · PhotoKit moves assets to Recently Deleted, recoverable for about 30 days · fix-42
* 2026-09-19 · One guarded `PHAssetResource.fileSize` read with a pixel and duration estimate behind it · the undocumented key's failure mode was a silent "Freed 0 bytes" in three copied call sites · fix-49
* 2026-09-27 · Keeping an asset also clears its pending deletion mark · the kept photo must not remain in the confirmed delete batch · fix-73
* 2026-09-27 · Undo removes album membership only after its own add succeeds · this preserves membership that existed before the swipe and avoids racing the asynchronous add · fix-74
* 2026-09-27 · The delete review stays locked until the captured batch finishes · the user must not change or dismiss a review whose request is already running · fix-75

## Duplicates and the index

* 2026-07-08 · Bursts group by `burstIdentifier`, near-duplicates by feature print · identity is a different problem and grouping needs no model for it · brief v3 §1, abeabd0
* 2026-09-03 · `AssetIndex` stores raw Float32 vectors and old archived prints convert lazily on read · unarchiving every observation per regroup cost hundreds of MB · fix-03
* 2026-09-03 · Pairwise matching is one `cblas_sgemm` per 128-row block · 8000 × 768 went from 3.24 s naive to 0.09 s · fix-03
* 2026-09-03 · Sizes have one source: the duplicate index feeds `SizeStore`, which the deck reads · fix-05
* 2026-09-03 · Library-change notifications that touch no asset stop bumping the version · an album rename made four screens re-enumerate the library · fix-10
* 2026-09-04 · Duplicate scans skip category enrichment · Categories owns the extra Vision models; an embedding is one inference on a thumbnail already in memory · fix-23, fix-28
* 2026-09-05 · Duplicate and category scans fill in search embeddings once search consent is on · a consenting user otherwise paid a second full walk · fix-28

## Search

* 2026-09-04 · MobileCLIP S2 chosen over OpenAI CLIP ViT-B/32 · size and on-device latency, accepting research-only weights against the then non-commercial stance · brief v6
* 2026-09-05 · SigLIP 2 added as a second family behind `SearchModelSpec` · MobileCLIP's weights forbid product development and search had no other licence-clean way out · fix-33
* 2026-09-05 · The text tower warms when the Search tab opens · cold load was 8.3 s on the A15, so the wait moves to where the user is typing · v6-acceptance
* 2026-09-05 · SigLIP 2 shipped as an alternative and MobileCLIP stayed the default · SigLIP retrieved poorly on the owner's library at every cutoff tried · v6-acceptance, c5bb99c
* 2026-09-18 · PE-Core-S16-384 becomes the only release search model · 42.6 COCO text-to-image under Apache-2.0 at 166 MB, on the permissive frontier at that size · fix-34
* 2026-09-18 · Two thumbnails are fetched per asset, 256 px for Vision and 384 px for the tower · feeding a 256 px thumbnail to a 384 px tower upscaled before encoding · fix-34
* 2026-09-18 · One- and two-word queries embed as "a photo of X" · CLIP text towers are trained on captions, so a bare noun lands somewhere vaguer · fix-36
* 2026-09-18 · A 0.06 top-score margin replaces any per-query statistic · an absolute floor alone returned 200 photos of which the first three were right · fix-37
* 2026-09-18 · The neutral-prompt baseline is subtracted at weight 0.5 · full weight helped cake (0.296 to 0.305) and hurt flowers (0.306 to 0.284) · fix-38
* 2026-09-18 · The cosine floor moves from the untuned 0.15 to a measured 0.27 · correct hits read 0.269–0.336 and wrong ones 0.234–0.281 on the owner's library · fix-39
* 2026-09-18 · Look at Vision's built-in classifier before adding another model · the owner's point that most queries are one word and Vision ships with the OS at no licence cost · chat 2026-09-18, fix-40
* 2026-09-19 · Vision labels stored under Apple's high-recall filter, capped at 24, and Search's own pass now writes them · under the precision gate `beach` survived on 1 of 20 beach photos, under high recall on 9 of 20 · fix-40
* 2026-09-19 · Category rules still see only the old eight labels, via a `forCategories` flag · widening storage for Search must not move a photo into a category · fix-40
* 2026-09-19 · Label matches rank ahead of model matches, with no absolute floor and no margin · inside a set the labels have vouched for, the floor only drops correct photos · fix-41
* 2026-09-19 · Queries of three words or more never map to labels · those read as descriptions and belong to the model · fix-41
* 2026-09-19 · Labels answer from an in-memory postings index on the `SearchIndex` actor · the per-query fetch was 1.62 s of a 1.79 s query at 30k on the 14 Plus; now 55.8 ms · fix-46
* 2026-09-20 · One `sgemv` per query feeds both rank passes · `SearchIndex.search` ran a full product over the library twice · fix-60, e22533f
* 2026-09-20 · The search field is pinned with `.navigationBarDrawer(displayMode: .always)` · the default placement rolled the tab's one control away as soon as results scrolled · fix-68
* 2026-09-20 · A Clear button on the recents header, no per-row swipe delete · the recents are a `ForEach` in a `LazyVStack`, so `.onDelete` does not apply · fix-69
* 2026-09-18 · PE-Core-S16-384 chosen for Search · 72.7% ImageNet zero-shot against MobileCLIP S2's 74.4%, but the same 49k CLIP BPE tokenizer and text-tower shape, so `CLIPTokenizer.swift` and the vocab files were reused unchanged; 384 px input and 35.8 ms against 26.1 ms per photo were the accepted cost · model-selection-2026-09 (recorded 2026-09-20), README

## People

* 2026-09-02 · AdaFace IR-50 bundled as the first model dependency · Vision gives detection, landmarks and quality but no identity embedding · brief v4 §1
* 2026-09-03 · A merge carries the source's name and cover when the destination has neither · merging a named person into an unnamed one dropped the typed name · fix-09
* 2026-09-04 · People does nothing at all until the user taps Scan · existing face rows are not consent, and the tab paused 2–3 s loading Core ML on appear · fix-25
* 2026-09-18 · AuraFace-v1 replaces AdaFace IR-50 · AuraFace's weights are Apache-2.0 while AdaFace's MS1MV2 checkpoint blocks any commercial release · fix-35, model-license-findings
* 2026-09-18 · The face store wipes by fingerprint when the model changes · AuraFace wants RGB and `/127.5` where AdaFace wanted BGR and `/128`, so stored vectors are meaningless across the swap · fix-35
* 2026-09-19 · A person's cover resolves from the faces the store still has · deleting the cover photo left a blank circle that never came back · fix-45
* 2026-09-19 · Faces of deleted photos are pruned centrally in the change observer, before `libraryVersion` bumps · Search's chips and the keeper score read stale rows from other tabs; 38.3 ms against the old sweep's 569.1 ms · fix-50
* 2026-09-19 · The strictness slider is deleted and the threshold pinned at 0.488 · its apply path ran `resetAssignments` and destroyed every name and merge; 0.488 is 90% of the slider's span toward loose · fix-51
* 2026-09-19 · Existing installs are not regrouped on update · membership lives on `FaceRow.personID`; the merge-suggestion floor drops to 0.468 so pairs surface one tap at a time instead · fix-51
* 2026-09-20 · `FaceStore.move` reassigns `personID` per photo, with no schema change, and undo is the existing "Merge into…" item · the screen the user selects in is a photo grid · fix-62, fix-63
* 2026-09-20 · A split records the pair as a declined merge · their centroids are close by construction, so the app would otherwise suggest putting it straight back · fix-62
* 2026-09-20 · A face past 45° of yaw or under 0.35 capture quality may not found a person · every fragment the owner named was side-on, and a five-point warp cannot fit a profile · fix-64
* 2026-09-20 · Held-back faces live under a reserved `personID` "unsorted" rather than unassigned · unassigned is what the incremental path re-clusters, and Vision's yaw is gone by then · fix-64
* 2026-09-20 · The unsorted row sits above the People grid, not at its end · nobody scrolls to the end of 220 people · fix-65
* 2026-09-20 · Existing single-face people are not dissolved · a one-way sweep over 139 rows is not something to ship without the owner asking · fix-64
* 2026-09-20 · The held-back rule moves from the face to the group, judged after clustering · reverses the face-level rule of 2026-09-20 (fix-64): on an empty store no person existed to join, so 642 of 1,863 faces parked without one comparison · fix-66
* 2026-09-20 · A group of poor faces becomes a person at `minimumPoorGroupSize` 2 · a guess, with a DEBUG what-if table over five rules printed to replace it · fix-66
* 2026-09-20 · A new group may rejoin an existing person at the 0.548 stage-2 floor · stage 2 had only ever merged new groups with each other, so nothing could rejoin on a later scan · fix-66
* 2026-09-20 · No guard against one person absorbing two faces from the same photo · about 30 lines across three loops plus an exemption for `move`, and mirrors, posters and collages are real · fix-66
* 2026-09-18 · AuraFace-v1 (`glintr100.onnx`, 112×112 in, 512-d out) chosen for faces · no commercially clean model matches AdaFace IR-50 and this is the closest: LFW 99.65 / CFP-FP 95.19 / AgeDB 96.10 against 99.82 / 97.86 / 97.85, at the same input and output shape, so only the thresholds needed re-tuning · model-selection-2026-09 (recorded 2026-09-20)
* 2026-09-18 · Rejected for faces: OpenCV SFace, a paid InsightFace licence, synthetic-data models · SFace is 37 MB and 128-d at LFW 99.40, so the gap would show in clustering; InsightFace publishes no pricing; synthetic models are non-commercial, unreleased or WebFace-dependent at about CFP-FP 91 · model-selection-2026-09 (recorded 2026-09-20)
* 2026-09-18 · The advice expected the People strength slider to absorb part of AuraFace's accuracy loss · reversed on 2026-09-19 when the slider was deleted and the threshold pinned at 0.488; see that line · fix-51, model-selection-2026-09

## Performance

* 2026-09-05 · Simulator numbers never set a constant · the Mac has no Neural Engine and ranked two models in the wrong order; PE-Core embeds at 413 ms there and 35.8 ms on the phone · LEARNINGS, fix-34
* 2026-09-19 · A benchmark must call the function the UI calls · every search timing read 31 ms while the shipping query was 1.79 s, because the tests timed one ranking pass on a synthetic matrix · LEARNINGS, fix-43
* 2026-09-19 · No latency budget asserted for People · nothing in the code states one, and a budget set from Simulator numbers would be noise · fix-44
* 2026-09-19 · Neither scan backs off for thermal state or Low Power Mode · the owner's position is that a scan is a one-off followed by incremental work; an opt-in probe exists to show otherwise · fix-52
* 2026-09-20 · `#Index` on `FaceRow.localIdentifier` and `personID` only · they were the two hot columns without an index, since `@Attribute(.unique)` already carries one; pruning one deleted asset went 40.5 ms → 13.0 ms at 20,000 faces, and the bulk reads that touch every row stayed put · fix-72, 5da6a2b
* 2026-09-20 · A store that already exists keeps its rows and never gains the index · proven by opening a pre-change store with the indexed models: no plan needed and no crash, but SwiftData only honours `#Index` when it creates the table, so the win needs a fresh install or a deleted `faces.store` · fix-72

## Privacy, licensing and naming

* 2026-09-04 · Face work is on-device only, with a one-time explainer before the first scan · face data is sensitive and no network is used for any ML · brief v4 §1
* 2026-09-05 · SigLIP 2 checkpoints read as CC-BY 4.0, the narrower of two upstream statements · the checkpoint page is more specific than big_vision's top-level Apache claim · model-license-findings
* 2026-09-17 · The app licence should be non-commercial with attribution required · the owner's first instruction, left open because bundled models carry their own terms · chat 2026-09-17
* 2026-09-19 · `LICENSE` is all rights reserved; the repo is source-available, not MIT · reverses 2026-09-17; only the tracked tokenizer files and DMScrollBar carry an open licence · b1cb55c, chat 2026-09-19
* 2026-09-19 · `.limited` access becomes its own state with its own copy · the blocked screen was written for someone who said No, and `presentLimitedLibraryPicker` was never called from anywhere · fix-47
* 2026-09-19 · `PHPhotoLibraryPreventAutomaticLimitedAccessAlert` set true · the system's "select more photos" sheet is unanswerable in an app that needs the whole library · fix-47
* 2026-09-19 · `PrivacyInfo.xcprivacy` declares UserDefaults under CA92.1, not 1C8F.1 · every call site is `UserDefaults.standard`, and the App Group is shared through a file · fix-48
* 2026-09-19 · The widget ships no manifest of its own · its three compiled files touch no required-reason API and the target has no Resources phase · fix-48
* 2026-09-19 · `ITSAppUsesNonExemptEncryption` false · nothing in the app encrypts anything; the only SHA-256 is a hash string read out of provenance and compared · fix-42
* 2026-09-19 · The MIT notices for the CLIP tokenizer files and DMScrollBar now ship inside the app · MIT wants the notice in all copies, and the app is a copy · fix-42
* 2026-09-19 · `CODE_SIGN_IDENTITY` removed from the app's Release config · pinning a development identity in the configuration an archive uses can pick the wrong certificate · fix-42
* 2026-09-19 · No `DEVELOPMENT_TEAM` in any tracked file; `Local.xcconfig` stays gitignored · fix-57
* 2026-09-19 · The app is renamed Album Sweep · "PhotoSwipe: Photo Cleaner Pro" has been live on the App Store since 2026-01-15 and Apple allows one app per name · fix-53, naming-options
* 2026-09-19 · Only user-facing strings were renamed; the project, module, defaults keys and store files keep the PhotoSwipe codename · renaming them costs a data migration or a day of churn for nothing a user sees · fix-53
* 2026-09-19 · "Tinder" wording leaves the README and the one code comment · guideline 2.3.7, and the repo is the most publicly indexed thing in the project · fix-54
* 2026-09-19 · Settings can delete People data and Search data and revoke the opt-ins · guideline 5.1.1 wants consent revocable in-app, and deleting the app was the only way · fix-55
* 2026-09-19 · Categories has no delete row of its own · its labels are the same columns Search's label path reads and Search's own pass writes · fix-55
* 2026-09-19 · The bundle id and App Group move to `com.prathamshah.albumsweep` · they cannot change after the first upload; the cost is a new install, a full re-index, and names that do not carry over · fix-57
* 2026-09-19 · Debug diagnostics print no query text, asset id, name or face id · people are ordinals and labels are ordinals · fix-39, fix-58, fix-61
* 2026-09-20 · The privacy policy and support page will be hosted from a separate public site repo · the app repo is private and GitHub Pages on the Free plan needs a public one · hosting-options, ROADMAP
* 2026-09-18 · Only `glintr100.onnx` is taken from the AuraFace repo · the SCRFD detector and landmark files shipped beside it come from InsightFace's antelopev2 and are non-commercial, so detection and landmarks stay with Apple Vision · scripts/convert_auraface.py, THIRD_PARTY_LICENSES, model-selection-2026-09
* 2027-01-01 · `LICENSE` is MIT, reversing 2026-09-19 · the owner's choice as the repo goes public; model weights are not in the repo and keep their Apache-2.0 terms · chat 2027-01-01

## Repo and workflow

* 2026-06-26 · All `.md` ignored by default; only README, LEARNINGS and THIRD_PARTY_LICENSES are force-added, and `docs/` and the version briefs follow · they are reference notes, not repo artifacts · 7446dec, 9708b65, f6602de
* 2026-09-17 · Commits stay short with no co-author line, and each carries a `docs/fix-NN` note in the untracked part · owner's instruction, repeated on 2026-09-18 · chat 2026-09-17, chat 2026-09-18, docs/README
* 2026-09-18 · The `auraface-pe-models` branch stays local for now · the owner wanted the public-repo and licensing questions settled first · chat 2026-09-18
* 2026-09-18 · Implementation work goes to Opus subagents · it keeps the main session's context free for review and direction · chat 2026-09-18
* 2026-09-19 · The humanizer pass covers documents and app text, not code comments · rewording comments would churn code commits for little benefit · chat 2026-09-19
* 2026-09-20 · Old documents are never edited, only superseded in place with a banner · they record the decisions that were made; fix-33, fix-45 and fix-64 each carry one · chat 2026-09-20, drafts/README
* 2026-09-20 · The retired model era is archived at a tag, not kept on a branch · `v6.1-mobileclip-adaface` holds MobileCLIP, SigLIP 2, AdaFace and SFace, so the branch carries only what it loads · fix-60, ROADMAP
* 2026-09-20 · `IndexScanCoordinator` and `IndexVisionProcessor`'s permits stay separate · about 70 lines, and rewriting the code that fixed the scan hang costs a hang if it is only nearly equivalent · fix-60, ROADMAP
* 2026-09-20 · `FaceRow.isIgnored` keeps its column and its five predicates · "Not this person" is planned, so removing them now means putting them back · fix-60
* 2026-09-20 · The build phase's stale-model cleanup stays for one more release · the owner's derived-data tree still holds the retired products, and two lines of shell beat a 120 MB dead model in an archive · fix-60
* 2026-09-20 · Stale-model cleanup removed from the build phase, reversing the line above · that release has been taken, and all three of the owner's build folders now hold only AuraFace and the two PE-Core towers, so the loops had nothing left to delete · fix-70, ae59a47
* 2026-09-20 · `main` and all 15 version tags pushed to the private repo `ItisPratham/PhotoSwipe`, reversing the 2026-09-18 line that kept the branch local · the public-repo and licensing questions it was waiting on are settled and the build was tested on the phone first; history up to `d8084c4` is now fixed, so those commits are not to be amended, dropped or rebased, and only `auraface-pe-models` stays local · git ls-remote, chat 2026-09-20
* 2026-09-20 · `ROADMAP.md` renamed to `FUTURE_ROADMAP.md` · it holds the owner's own list now, not only what the notes left unbuilt; every earlier reference to `ROADMAP.md`, here and in the fix notes, means this same file · chat 2026-09-20
* 2026-09-20 · Branches `auraface-pe-models`, `codex/v6-search` and a stray `list` deleted; `main` is the only branch · all three were fully merged into `main`, which is pushed, and the version tags already mark every checkpoint; this updates the same-day line that said `auraface-pe-models` stays local · git branch --merged, chat 2026-09-20

* 2026-09-27 · Track AGENTS.md and this decision log, reversing the 2026-06-26 rule for these two files only · every agent and fresh worktree needs the same instructions and settled decisions; other docs remain local, including historical references in this log · AGENTS.md, .gitignore
* 2026-09-27 · Independent tasks use separate branches and worktrees, with one integrator checking the combined source · concurrent edits and passing branch builds do not establish that the final combination works · AGENTS.md
* 2026-09-27 · scripts/verify.sh is the shared Debug build and non-performance test command, with a separate unsigned Release mode · fresh per-run output and source fingerprints prevent stale or concurrently edited source from being reported as verified; device checks remain separate · scripts/verify.sh
* 2026-09-27 · Current instructions prohibit any edit to historical documents, reversing the 2026-09-20 banner exception · later corrections belong in a new note, index entry or decision · AGENTS.md
* 2026-09-27 · The fix-73, fix-74 and fix-75 decisions above describe pending work in the owner's original checkout at the time this log becomes tracked · their code is uncommitted and device checks are pending; do not infer that those fixes exist on every branch · owner checkout on 2026-09-27
* 2027-01-01 · README images live in `.github/images` and show only CC0 and public-domain photos · `docs/` is ignored by default, and a real library or the CC-BY demo set would bring privacy or credit duties · chat 2027-01-01

## Measured and closed

* 2026-09-04 · The hand-written fast scroller is deleted and DMScrollBar pinned at `52b6624` · programmatic jumps overloaded PhotoKit and the overlay did not fit the grid · fix-26, v6-scrollbar-evaluation
* 2026-09-05 · SigLIP 2 not made the default despite being faster and better licensed · retrieval was poor at every cutoff on the owner's library, and fp16, preprocessing and tokenizer parity were all ruled out as the cause · v6-acceptance
* 2026-09-18 · Mean + 3σ and median + MAD floors deleted rather than tuned · on 1306 real rows the robust floor sat at 0.326 against a top score of 0.292 and kept nothing · fix-37
* 2026-09-18 · No swap to SigLIP v1 B/16-384 · 49.7 COCO text-to-image against PE-Core's 42.6 costs about 407 MB and a second tokenizer, and benchmark standing did not transfer last time · fix-34, ROADMAP
* 2026-09-19 · No minimum confidence on Vision label matches · the one wrong match sat at 0.21 while correct background matches ran as low as 0.01, so any bar removed more truth than error · fix-41
* 2026-09-20 · No centroid, member or mutual-nearest merge rule for face fragments · same-name centroid similarity runs 0.195–0.417 and different-name 0.011–0.494, so no floor separates them · fix-61
* 2026-09-20 · No automatic filing of side-on faces · of six labelled fragments one had its own person at rank 1, with a margin of 0.000, and `autofile` reported right=0 at every margin · fix-61
* 2026-09-20 · Grouping rules settled on the device reading unsorted 642 → 119 · 1,744 of 1,863 faces land in people and the biggest person is back to 476 · ROADMAP
