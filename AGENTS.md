# AGENTS.md

Tern is an SSH client for iPhone and iPad with an AI assistant: SwiftUI on top, SSH in a Rust crate. The app is called Tern, but the project, scheme and app target are all `llm-ssh`. The bundle ID is `com.anshulg.tern`.

`CLAUDE.md` is a symlink to this file. Edit `AGENTS.md`.

## Ground rules

- **iOS is the target.** The project also builds for macOS, but don't spend effort on Mac-only problems or add Mac capabilities unless asked. A Mac test run is a fallback, not proof.
- **No 256-bit elliptic-curve sign-in keys.** That rules out Ed25519, ECDSA P-256 and Secure Enclave P-256, whether generated, imported or used. Allowed: ML-DSA, ECDSA P-384 or P-521, RSA with at least 3072 bits. `rust/src/keys.rs` enforces it. Servers' *host* keys may be 256-bit.
- **Swift is for the UI and what sits next to it,** such as models. Protocols and systems are implemented in Rust. The few parts that stay in Swift, such as network I/O and the Keychain, are under [Rust and the C interface](#rust-and-the-c-interface).
- **Wrap unsafe code instead of spreading it around.** In both Swift and Rust, put an unsafe object or operation behind a small safe wrapper whose soundness can be checked on its own, and use the wrapper everywhere else.
- **The repo is public.** Keep credentials, key IDs, hostnames and local paths out of commits and PRs.
- **Upload to TestFlight only when asked.** `scripts/testflight.sh` uploads unless you pass `--archive`.
- **Say what you didn't run.** Many checks need a working simulator or a real iPhone. Name the ones you skipped in the PR.

## Layout

| Path | What's there |
| --- | --- |
| `llm-ssh/Models` | App state, SwiftData records, terminal and coding agent sessions, assistant and task logic |
| `llm-ssh/Views`, `llm-ssh/Theme` | SwiftUI |
| `llm-ssh/Services/SSH` | Swift side of SSH: network I/O, the Rust bridge, keys |
| `llm-ssh/Services/AI` | Model setup, prompts, command safety |
| `rust/` | The `tern-ssh` crate: SSH protocol on russh, shells in tmux, and coding agents, with a C interface |
| `llm-sshTests`, `llm-sshUITests` | Unit and integration tests; UI tests |
| `TestSupport/sshd` | The container that the integration tests sign in to |

## Before you start

Several agents often work here at once, and the main checkout may be on someone else's branch. Use your own worktree:

```sh
git fetch origin main
git worktree add --no-track -b <branch> ../llm-ssh-<topic> origin/main
```

Look at the open PRs too, in case one already changes the same code.

## Build

You need Xcode 27 and [rustup](https://rustup.rs). An Xcode build phase runs `rust/xcode-build.sh`, so there is no separate Rust step. This builds the app and tests without booting a simulator:

```sh
xcodebuild build-for-testing -project llm-ssh.xcodeproj -scheme llm-ssh \
  -destination 'generic/platform=iOS Simulator' \
  -skipPackagePluginValidation -skipMacroValidation \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages
```

The two `-skip` flags stand in for the prompts that ask you to trust package plug-ins and macros.

- The project file is `llm-ssh.xcodeproj/project.xcproj`, not `project.pbxproj`.
- The three Swift folders are synced: a new file joins its target without a project edit. That goes for stray files too, even ones git ignores. Tool state such as `.omc/` in there can break the build with "Multiple commands produce…".
- Xcode generates `Info.plist`. Set its keys as `INFOPLIST_KEY_*` build settings.

## Test

```sh
scripts/test.sh ios -only-testing:llm-sshTests    # unit and integration tests, iPhone 17 simulator
scripts/test.sh                                   # the UI tests as well
```

The script starts a throwaway SSH server, in Docker by default. `TERN_TEST_SSH_SERVER=local` uses the Mac's own sshd instead. The header of the script lists the other options.

- **Without the test server environment, tests that need the server skip.** A green `xcodebuild test` alone doesn't prove SSH coverage.
- **`TmuxSessionTests` also skip if the server has no tmux.** The Docker one has it. For `local`, install it with Homebrew.
- **Docker runs can't overlap,** even from different worktrees: they share a container name. For parallel runs use `local`, each with its own `TERN_TEST_SSH_PORT`.
- **A single test** needs its parentheses: `'-only-testing:llm-sshTests/ShellSessionTests/name()'`.
- **If a run hangs before the first test,** suspect the simulator. "Booted" in `simctl` doesn't mean it finished starting. Put a time limit on `simctl` calls, since they can block forever.
- **On the Mac** (`scripts/test.sh macos`), tests that store keys fail with keychain error -34018, and some in `ConnectingTests` never finish. Compare with `main` before blaming your change.

### Rust

Run in `rust/`. CI runs the same checks:

```sh
cargo +nightly fmt
cargo clippy --locked --all-targets -- -D warnings
cargo clippy --locked --target aarch64-apple-ios-sim -- -D warnings
RUSTDOCFLAGS="-D warnings" cargo doc --locked --no-deps
cargo test --locked
MIRIFLAGS=-Zmiri-ignore-leaks cargo +nightly miri test --locked --lib    # after changing unsafe code
```

Stable rustfmt ignores some of our options. If nightly's formatting differs from CI's, use the version in `RUST_NIGHTLY` in `.github/workflows/ci.yml`.

## Swift

Follow [Google's Swift style guide](https://google.github.io/swift/). CI doesn't check it, so format and lint before you commit:

```sh
xcrun swift-format format -i <files>
xcrun swift-format lint --strict -r llm-ssh llm-sshTests llm-sshUITests
```

The linter misses parts of the guide, such as comments over 100 columns.

- The app and unit tests are `MainActor` by default. Mark code that runs elsewhere `nonisolated`.
- Strict memory safety is on in the app. Mark unsafe expressions with `unsafe`, after checking why each one is sound. A missing marker is only a warning, so read the build's warnings.
- Prefer `Sendable` to `@unchecked Sendable`.
- Import the module that defines each member you use. Another file's import doesn't count.

### Prompts

Text for the models lives in `llm-ssh/Prompts.xcstrings`, and Xcode generates a Swift function for each entry.

- To change a prompt for a new model, add a `-v2` entry instead of editing the old one.
- Fill in values with `String(prompt: Prompts.connectFailedV1, name, reason)`, never `String(localized:)`. That one can wrap values in invisible characters, which changes the commands and server names that the model sees.

### Command safety

`CommandSafety.swift` is an allowlist of read-only commands that the assistant and tasks may run without asking. For anything it doesn't recognize, a Claude model may be asked (`SafetyChecker`), and if that gives no clear yes, the user decides. Keep both failing toward asking the user, and add tests for every rule you change.

## Rust and the C interface

Follow [Google's Rust style guide](https://google.github.io/styleguide/rustguide.html), including its rules for libraries.

- **Swift does the I/O and the scheduling.** `NetworkTransport` owns the connection, so SSH follows the phone's network settings, and Swift tasks poll the Rust futures. Don't open sockets or add an executor in Rust.
- **Keychain, Face ID and Secure Enclave code stays in Swift.** Rust calls back for signatures.
- **Don't use `pub(crate)` or `pub(super)`.** An item is either `pub` or private. Control how far a `pub` item reaches with the visibility of its module.
- **The rules for pointers and ownership** are at the top of `rust/src/ffi.rs`. Read them before you touch either side.
- **`rust/include/tern_ssh.h` is generated.** After changing the interface or its docs, run `UPDATE_HEADER=1 cargo test --locked --test header` and commit the result.
- **`llm-sshTests/TmuxScreens.json` is generated too.** It has what `rust/src/tmux/screen.rs` prints, for `TmuxScreenTests` to put on a real terminal. After changing that, run `UPDATE_SCREENS=1 cargo test --locked screens_for_swift`, and then those tests.
- **Coding agents belong in `rust/src/agents`.** That's where the Agent Client Protocol is, along with the scripts that keep an agent running on the server. Swift only gets changes to show, in a small JSON format of our own. Agents run on their own tmux socket, never on the one for tabs, because tmux can crash if a session starts or ends while a control mode client connects.
- **`llm-sshTests/AgentChanges.json` is generated too.** It has an example of everything that Rust tells Swift about agents. After changing that, run `UPDATE_CHANGES=1 cargo test --locked changes_for_swift`, and then `AgentChangeTests`.
- **Document every exported function in full,** with its arguments and return value. Every `unsafe` function needs a `# Safety` section.
- **A panic crashes the app on purpose** (`panic = "abort"`), so that the crash report shows the line. Don't add `catch_unwind`. Return an error for anything that isn't a bug.
- **`rust/russh-util` is a patched copy** that belongs to the exact russh version in `Cargo.toml`. Update the two together; its `Cargo.toml` says how.

## Git and CI

- Commit subjects are plain imperative sentences without a prefix: "Keep old connection attempts out of new ones".
- PRs land as merge commits, so a new branch starts on one. Check `git log` before `git commit --amend`.
- After changing a workflow's actions, update `.github/workflows/actions.lock` with `gh actions-lock`.
- "Unit and integration tests" sometimes times out because the runner is overloaded. Check whether any test ran, and how `main` is doing, before you blame the change.
- `gh pr checks --watch` can exit 0 right after a push, having seen only the lockfile check. Use `gh run watch <run id> --exit-status`.
- The UI tests run only by hand, from the Actions tab.

## Releases

`scripts/testflight.sh --archive` makes a signed Release archive. Without the flag the script uploads it too.

- It deletes `build/Tern.xcarchive` first. Rename the old archive to keep its crash symbols.
- The app declares that it uses only standard encryption. The script's header says when that stops being true.
