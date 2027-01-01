# Album Sweep / PhotoSwipe — start here

## What this is

An on-device iOS photo cleaner: swipe to keep or mark, then delete one confirmed batch.
Users see **Album Sweep**; the repo, Xcode project, module, defaults keys and store files
keep the **PhotoSwipe** codename, and the folder on this Mac is still `PhotoTinder`. Bundle
id `com.prathamshah.albumsweep`. No accounts, no sync, no analytics, no network at all.

Read current state from Git and `PhotoSwipe.xcodeproj/project.pbxproj`, not a previous
agent's summary. At the start of each task run `git status -sb`, `git worktree list`,
`git log -5 --oneline`, and `git rev-list --count origin/main..HEAD` when that ref exists.
Remote-tracking refs describe the last fetch, not necessarily the live remote. Read
`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` and `IPHONEOS_DEPLOYMENT_TARGET` from the
project. Never reset, stash, stage or commit another task's changes.

## Read first, in this order

`AGENTS.md`, `docs/DECISIONS.md`, `LEARNINGS.md` and `README.md` travel with the checkout.
The other notes below are local context: read them when present, but a fresh worktree
must not depend on them. If a missing local note is essential to the task, ask for that
specific context. Decision entries are chronological records; later reversals and these
current instructions take precedence over historical workflow statements.

1. `docs/DECISIONS.md` — decisions, one line each, with why and where. Check its "Measured
   and closed" section before proposing a threshold, a model swap or an automatic rule.
2. `LEARNINGS.md` (tracked) — the mistakes that cost a day.
3. `FUTURE_ROADMAP.md` (local) — what is parked, the owner's own list, and roughly how big each item is.
4. `README.md` (tracked) — what the app does, the measured performance table, versions.
5. `docs/VERSIONS.md` plus `git tag -l` — every version from v1.0 is tagged, and
   `v6.1-mobileclip-adaface` archives the MobileCLIP / SigLIP 2 / AdaFace era.
6. `docs/README.md` (local) — index of the `fix-NN` notes, one per meaningful commit.
7. `UNDERSTANDING.md` — the owner's study guide to the code.
8. `docs/drafts/README.md` — privacy policy, support page, listing, privacy-link patch.

## Document map

| Path | Tracked | Kind | For |
| --- | --- | --- | --- |
| `AGENTS.md` | tracked | living | Shared instructions for every agent and LLM |
| `README.md` | tracked | living | Public description, device numbers, build steps |
| `CONTRIBUTING.md` | tracked | living | Bug reports, building and pull requests, for outside contributors |
| `LEARNINGS.md` | tracked | living | Lessons worth keeping in the repo |
| `THIRD_PARTY_LICENSES.md` | tracked | living | What ships, under whose licence |
| `FUTURE_ROADMAP.md` | local | living | Parked work and the owner's list, with pointers into `docs/` |
| `UNDERSTANDING.md`, `OVERVIEW.MD` | local | living | Walkthroughs of the code |
| `docs/DECISIONS.md` | tracked | living, append-only | Newest line at the bottom of its section |
| `docs/README.md` | local | living | Index of everything in `docs/` |
| `docs/drafts/*` | local | mixed | Store material; its index marks the historical files |
| `docs/fix-NN-*.md` | local | historical | Per commit: problem, change, verification |
| `docs/00-performance-plan.md`, `v6-acceptance.md`, `v6-final-overview.md`, `siglip2-*`, `ponytail-audit-*`, `model-license-findings.md` | local | historical | Assessments from the pass that produced them |
| `PhotoSwipe_v*_Instructions.md` | local | historical | The briefs the app was built from |

Historical files are never edited, not even to add a "superseded" banner. When later work
makes one wrong, say so in the new fix note, in a new `DECISIONS.md` line, or in that file's
row in `docs/README.md`.

## Working rules

* Broad or vague ask: report what is there and propose a ranked plan, then edit once the owner picks.
* Laziest correct change (ponytail: full): reuse before writing, delete before adding, and mark a deliberate shortcut with a `ponytail:` comment naming its ceiling.
* One fix per commit, build-checked first. Short conventional subject, no body, no co-author trailer, explicit paths staged rather than `git add -A`.
* Each meaningful commit gets a local `docs/fix-NN-slug.md`, plus a `DECISIONS.md` line when a real choice was made. The integrator assigns the next unused number from the owner's local `docs/fix-*` notes at integration time; workers do not reserve numbers independently.
* Prose goes through the humanizer skill; code comments, identifiers, commit subjects and licence quotations are exempt.
* Never push, move a tag, or rewrite pushed history unless asked. Check remote-tracking history rather than trusting a fixed commit cutoff. When publication status is uncertain, preserve the existing commits.
* `PhotoSwipe.xcodeproj/project.pbxproj` is hand-managed and authoritative: never run xcodegen, add files by editing it (the app target's Sources phase is the second one in the file).
* Never commit a `DEVELOPMENT_TEAM`; it lives in the gitignored `Local.xcconfig`.
* Model packages and weights are gitignored. Debug builds run without them and gate those features off; Release builds fail outright, by design.
* Thresholds come from device numbers the owner pastes back from the DEBUG `[search]`, `[people]` and `[perf]` lines. Simulator timings once ranked two models in the wrong order.
* Implementation usually goes to subagents, and the owner tests on device before a commit when behaviour changes. Keep reports short, one decision at a time.

## Concurrent work and integration

* Each independent implementation task uses its own branch and worktree, normally
  `codex/<task>`. Prefer a suitable free worktree. In Codex, inspect attached worktrees
  and use the managed worktree tool; in other tools, use native `git worktree add -b
  codex/<task> <path> <base>`. Record the exact base revision and worktree path in the
  handoff. Do not switch branches in a checkout another task is using.
* Read-only reviewers may share a checkout. Helpers within one task may edit disjoint
  files under its lead agent; stop all writers before final verification. Coordinate
  ownership of shared files such as the project, README and decisions through that lead.
* The agent the owner assigns to integrate is the only writer to the integration
  checkout. For a single task, its lead is the integrator. Do not run two integrators
  concurrently. Preserve existing uncommitted work; bring in only the task's changes.
* Build and test in the task worktree, then verify the combined source after integration.
  A pass on each branch does not establish that their combination passes. Recheck after
  conflict resolution or further source changes. Keep the owner's device check before
  committing changes to app behaviour.
* Use `scripts/verify.sh` as the shared automated check; do not claim a pass from a
  previous agent's log. Report its source fingerprint, revision, command, result path,
  failures and skips. A Debug pass without local model packages does not verify model
  behaviour or a Release build. Device checks remain separate.
* Before handing off, compare the final diff with the request and affected living docs.
  State which docs changed or why none needed changes. Write the commit subject from
  that diff. If another LLM does not automatically load `AGENTS.md`, explicitly give it
  this file before it starts. Tool-specific instructions should point here rather than
  duplicate the rules.

## Commands

```sh
# Debug build and non-performance tests; choose an installed iOS Simulator UDID.
xcrun simctl list devices available
./scripts/verify.sh --destination 'platform=iOS Simulator,id=<UDID>'
# Separate unsigned Release build; requires the ignored model packages/provenance.
./scripts/verify.sh --release
# Runnable checks for the verification script itself (no Xcode build).
./scripts/test-verify.sh
# The performance classes, which only mean anything on a real phone
xcodebuild -project PhotoSwipe.xcodeproj -scheme PhotoSwipe \
  -destination 'platform=iOS,name=<the iPhone>' test \
  -only-testing:PhotoSwipeTests/SearchPerformanceTests
git tag -l                            # every version from v1.0
git checkout v6.1-mobileclip-adaface  # retired model era; git switch - to come back
git diff v6.1 v6.2-checkpoint --stat
```

The verification script creates a fresh output directory for every run and prints its
location. Keep the logs and result bundle with the handoff. They are local artifacts,
not files to commit. A standalone manual Xcode check also needs its own DerivedData path
to avoid stale test bundles and concurrent build interference.

## Do not

* Retry anything under "Measured and closed" in `docs/DECISIONS.md` or `FUTURE_ROADMAP.md` without a new measurement that contradicts it.
* Re-add the People strength slider or any full re-cluster: its apply path ran `resetAssignments` and destroyed every name and merge.
* Reintroduce MobileCLIP, SigLIP 2, AdaFace or SFace here. They live in the tag.
* Add networking, analytics or any account system.
* Use the word "Tinder" anywhere a user or an App Store reviewer can see it.
* Edit a historical document.
