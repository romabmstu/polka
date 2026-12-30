# Contributing

Thanks for taking the time.

## Getting set up

```sh
brew install xcodegen
make project
open Polka.xcodeproj
```

`Polka.xcodeproj` is generated from `project.yml` and is not checked in. Change `project.yml`, not the project file.

To sign with your own team instead of running ad hoc, create `Config/Local.xcconfig` (it is git-ignored):

```
DEVELOPMENT_TEAM = ABCDE12345
CODE_SIGN_IDENTITY = Apple Development
```

## Before opening a pull request

- Run `make test` for PolkaKit and `make test-models` for the panel and application models. The model tests use temporary libraries and do not launch Polka.
- CI also starts the Release app for 20 seconds before publishing a beta or tagged release. Run the launch check only on the disposable CI runner because a second copy of Polka can close the first.
- With an official copy in `/Applications`, run `POLKA_VERIFY_RELEASES=1 swift test --package-path Packages/PolkaKit --filter verifyPublishedArchive` to download and verify both update channels against the installed copy. This check does not install or launch the downloads.
- `make format` has been run.
- User-facing strings are added to `App/Resources/Localizable.xcstrings` with an English source and a Russian translation. If you speak another language, translations are very welcome.
- Anything that runs a process, builds a script or touches the network follows the rules in [SECURITY.md](SECURITY.md).

Keep pull requests focused: one change, one reason. Describe what you tested and on which hardware (notch or external display).

## Commit messages

Imperative mood, short subject line, details in the body if needed:

```
Show meeting countdown in the closed notch

Only for events with a video link that start within 30 minutes.
```
