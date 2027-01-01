# Contributing to Album Sweep

Thanks for taking a look. Bug reports, small fixes and documentation corrections
are all welcome. The v6 feature set is finished, so please open an issue before
you build anything new. A pull request for a feature nobody discussed may be
turned down even if the code is good.

## Reporting a bug

Open an [issue](https://github.com/ItisPratham/PhotoSwipe/issues) with:

* the device, the iOS version and the app version
* the steps that lead to it, and what you expected instead
* roughly how many photos are in the library, if it is about speed or scanning

Issues are public. Check your screenshots for faces, addresses and documents
before you attach them.

## Building

You need Xcode 16 or later and iOS 18 or later.

```sh
git clone https://github.com/ItisPratham/PhotoSwipe.git
cd PhotoSwipe
open PhotoSwipe.xcodeproj
```

Debug builds run without the Core ML models. Search and People say their model
is missing, and everything else works. Release builds fail without the models;
the README explains how to make the face model, and
`scripts/convert_pe_core.py` makes the search ones.

To sign for your own phone, create `Local.xcconfig` in the repo root. Git
ignores it:

```
DEVELOPMENT_TEAM = YOURTEAMID
```

Never commit a team ID. You will probably also need your own bundle identifier
and App Group, so keep those changes out of your pull request.

## Ground rules

* Photos stay on the phone. No networking, analytics or accounts.
* Nothing is deleted without review. Swiping only marks a photo. Deletion
  goes through the Review screen and the iOS confirmation.
* The Xcode project is edited by hand. Don't regenerate it with XcodeGen.
* Thresholds and model choices need numbers from a real phone. Read
  "Measured and closed" in [docs/DECISIONS.md](docs/DECISIONS.md) first, because
  the idea may already have been tried. Simulator timings don't count.
* Ask before adding a dependency. There is one Swift package today.

[AGENTS.md](AGENTS.md) has the full set of working rules, for people and coding
agents alike. Some of the notes it mentions are not in the repo, and you don't
need them.

## Sending a pull request

1. Fork the repo and branch from `main`.
2. Keep to one fix per commit, with a short subject such as
   `fix(deck): keep the undo stack after a refresh`.
3. Add or update a test when you change logic.
4. Commit, then run the shared check with a simulator you have installed:

   ```sh
   xcrun simctl list devices available
   ./scripts/verify.sh --destination 'platform=iOS Simulator,id=<UDID>'
   ```

5. Say in the pull request what changed, how you tested it and whether you ran
   it on a real iPhone. Add a screenshot if the interface changed.

## License

The project uses the [MIT License](LICENSE), and contributions are accepted
under the same terms. Only submit work you have the right to share, and list
any third-party code or model in
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
