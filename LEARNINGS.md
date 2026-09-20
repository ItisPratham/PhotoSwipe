# What building this taught me

Things that cost me a day, or would have shipped quietly broken. Kept short on
purpose; the working notes stay out of the repository.

## Models on a phone

**SentencePiece is two different algorithms.** Gemma's model is BPE, and its
per-piece "scores" are merge ranks rather than log probabilities. I wrote a
Unigram tokenizer instead. It produced sensible-looking tokens that were simply
the wrong ones, so search returned mediocre results rather than an error. If
the scores are integers descending by id, it is BPE.

**The right amount of text normalisation was none.** NFC and NFKC both broke
parity against the reference tokenizer, because it treats a decomposed `cafe`
+ ◌́ as its own token sequence. Whitespace is preserved too. Every plausible
default was wrong, and only measuring against the reference showed it.

**Swift compares strings by canonical equivalence.** `"café"` and `"cafe"` +
◌́ are the same dictionary key in Swift, while a tokenizer vocabulary holds
them as different pieces with different ids. My lookups silently conflated
them. Anything that has to match an external byte-exact table should be keyed
by bytes.

**A similarity cutoff belongs to the training objective, not the task.** CLIP
scores a good match around 0.20–0.35; SigLIP, trained with a sigmoid loss,
scores a perfect caption near 0.13 and an unrelated one below zero. Reusing
CLIP's 0.15 threshold discarded every SigLIP result, so the app returned
nothing at all for every query while computing everything correctly.

**Simulator numbers for Core ML can invert the answer.** SigLIP measured 2.5×
slower than MobileCLIP on the Simulator and is faster on an A15. The Mac has
no Neural Engine, so it does not merely round differently — it ranks two
models in the wrong order. The scale is wrong in both directions too: PE-Core
embeds a photo in 413 ms on the Simulator and 35.8 ms on the phone, and the
Simulator's 347 MB footprint — the number that read like a memory problem — is
112 MB on the phone.

**A benchmark that is not the shipping path measures nothing.** Every search
timing said 31 ms, comfortably inside a 300 ms budget, because every test timed
one ranking pass on a synthetic matrix. The query the app actually runs was
1.79 s — 1.62 s of it a SwiftData fetch of every categorized row, per
keystroke, that no benchmark went near. The component numbers were all correct
and all irrelevant. Write the test against the function the UI calls, then
subtract.

**Float16 conversion looked lossy and was not.** The converted image tower
scored 0.985 cosine against its fp32 reference, which sounds alarming, and it
reproduced the reference's caption ranking exactly. Test the property you
depend on, which here is ordering, not elementwise closeness.

**A better model can still be the wrong model.** SigLIP 2 is faster on device,
permissively licensed, and faithfully converted, and it retrieves worse on my
camera roll than MobileCLIP does. Benchmark standing does not transfer to one
person's photos. The test that decided it was typing "flower" and looking at
the grid.

**A cutoff you cannot see is a cutoff you cannot set.** The cosine floor
shipped at 0.15 with a comment promising to tune it, and there was no way to:
the Simulator has no library and the grid showed no numbers. Printing the
score on each thumbnail took ten lines and made the two bands readable at
once — correct hits 0.269–0.336, wrong ones 0.234–0.281 — so the floor became
0.27 instead of an adjective.

**A per-query statistical floor does not survive a real photo library.** Mean
plus three standard deviations looked obviously right and returned *nothing*
for "wedding", because a library with hundreds of wedding photos is bimodal
and the matches drag the mean and the deviation up past the top score
(0.356 against a top of 0.31). Median plus MAD fixed my synthetic fixture and
still failed on the phone: 1306 photos are a continuum, not two modes, so the
real spread was 0.030 and the floor landed at 0.326 against a top of 0.292.
There was no useful multiplier at either end, so I deleted it rather than
tuned it. A fixture that makes a statistic look right can be exactly the
distribution the data does not have.

**A bare word is not a caption.** CLIP text towers are trained on sentences,
so "beach" lands somewhere vaguer than "a photo of beach". Wrapping one- and
two-word queries in the template cost four lines and moved the whole band.

**Cancelling a bias can cancel the signal with it.** Subtracting each photo's
score against a neutral "a photo" removes the per-image bias that makes some
photos match any text — but the query is itself "a photo of X", which shares
most of its tokens with the baseline. At full strength it helped the specific
queries (cake 0.296 → 0.305) and hurt the generic ones (flowers 0.306 →
0.284). Half was the answer.

**Check what the OS is already computing before adding a model.** Vision's
classifier had been running on every scanned photo for months and only
Categories read it. The blocker was the storage gate, not the classifier: it
kept the top eight labels by precision, and because Apple's taxonomy is
hierarchical, those eight were the *parents* — a beach photo stored `outdoor`
and `landscape` and dropped `beach`. Under a precision gate `beach` survived
on 1 of 20 real beach photos; under Apple's high-recall filter, 9 of 20.
Ranking those label matches ahead of the model's took "wedding" from 0 results
to 23 right ones, and "sunset" from 6 to 18.

**Two signals can have inverted confidence bands.** I tried to drop the one
wrong Vision label match with a minimum confidence, until the numbers came
back: the wrong one (a cat labelled `dog`) sat at 0.21, and correct matches
for something in the *background* ran as low as 0.01. Any bar that removed the
error removed most of the truth. Some signals are membership only.

**Print one line per query, and a query that returns nothing stops being a
mystery.** The empty result is the case most worth understanding and the one
that shows you the least. Row count, top score before and after correction,
each floor, and how many survived. None of it prints the query text or any
identifier.

**Benchmark rank did not decide the model; the licence did.** PE-Core-S16-384
sits at 42.6 COCO text-to-image under Apache-2.0 at 166 MB, on the Pareto
frontier of what can actually be shipped. The only plausible upgrade, SigLIP
v1 B/16-384 at 49.7, costs 2.4× the size and a different tokenizer; MetaCLIP
2, MobileCLIP2 and DFN were ruled out on licence alone. Seven points of
benchmark is not what my camera roll was missing.

**Swapping a face model is a preprocessing rewrite.** AuraFace wants RGB and
`(px−127.5)/127.5`; AdaFace wanted BGR and `/128`. Nothing errors if you get
it wrong — you just get confident, meaningless embeddings. The stored vectors
have to be wiped by fingerprint on the way in, too, or the old space and the
new one get clustered together.

**A profile face is a model limit, so the fix was a product one.** Every
fragment I could name on my own library turned out to be a side-on face:
Vision yaw past 45 degrees, quality 0.23 to 0.45, against frontal clusters at
yaw 0. A five-point warp cannot fit a face with one eye hidden, so the
embedding is consistent and not the person's. The measured same-name and
different-name bands overlap, and no centroid or member rule separates them.
No threshold was going to fix it. What shipped instead is a rule that stops
those faces starting a person, one bucket that keeps them visible, and a way
to move photos between people by hand.

**A rule about a face is not a rule about a group.** Stopping those faces from
starting a person also stopped them from starting a *group*, and the group was
the whole mechanism: a poor face seeds a small cluster, other faces of the same
person join, the average of six of them is a far better vector than any one,
and stage 2 merges that cluster into the real person. Forbidding the first step
silently removed the last, and 642 of 1,863 faces ended up in the bucket
without one of them ever being compared to a person, because a scan from an
empty store has no people to compare against yet. The rule belongs on what the
group turned out to be, judged after clustering, not on the face going in.

## iOS

**Give every SwiftData index its own file.** Two containers pointed at the
default store will migrate each other's tables away on open, and the damage
shows up much later as missing data.

**`#Index` only applies to a table SwiftData is creating.** Adding one to a
model whose store already exists is safe — the store opens, the rows are all
there, no migration plan needed — and it quietly does nothing. The new index
shows up in `sqlite_master` on a fresh store and never on the old one, so a
measurement taken on a clean install says nothing about the phone in your
pocket. Check the schema, not just that the app launched.

**`@Attribute(.unique)` is already an index.** It creates a real unique index
on that column, so adding `#Index` for it buys nothing. Only the columns a
predicate filters on that are *not* unique are worth declaring.

**Don't let the root view observe a store that changes on every swipe.** Held
as an observed object it re-renders the whole tab tree; held as a plain
reference, screens observe only what they read.

**A scan that can re-enter itself will deadlock.** One process-wide permit,
taken before the work starts, replaced a set of per-screen guards that each
looked correct alone.

**A free Personal Team does provision App Groups.** The common advice says
otherwise, so the widget was built expecting to fail signing, and it signed.

**A widget streak has to age from the last decision, not the last publish.**
Opening the app republishes the summary, which kept a dead streak alive
indefinitely.

**Never tell a widget about state that has not reached disk.** The review file
write could fail silently and the summary would still publish, advertising
decisions a crash would take back.

**Some ideas only fail on real data.** A percentile-based "Blurry" category was
defensible on paper and useless on an actual library, and a hand-written fast
scroller had to be deleted and replaced with a pinned third-party one.
