# Repo Baseline — Swift Slice

Language slice for Swift. Conforms to `../slice-contract.md`; adds to
`../core.md`, never relaxes it.

**Provisional.** No repo uses this slice yet. Its recipes were run on arm64 Linux
against a small sample package; the CI jobs and macOS were not tried. It stays
provisional until a real project has used it (see `## Open decisions`).

It covers **one SwiftPM package at the repo root**. An app built from an Xcode
project or workspace is not covered: `swift test` sees only the package. No Swift
templates exist yet, so the `just` recipes are written out here under
`## Hook entries`.

## Tools & versions

| Tool         | Purpose                       | Pinned version | Single source / accessor                                       | Class    |
| ------------ | ----------------------------- | -------------- | -------------------------------------------------------------- | -------- |
| swift        | compiler, package manager, test runner | 6.4.4 | `.swift-version` / `cat .swift-version`                        | required |
| swift-format | format (auto-fix)             | 6.4.4          | `.swift-version` (ships with the toolchain, as `swift format`) | required |
| oldest Swift | oldest Swift the package supports | 6.2 (floor) | `Package.swift` first line / `swift package tools-version`    | required |
| swiftlint    | lint                          | 0.65.1         | `.swiftlint.yml` / `sed -n 's/^swiftlint_version: //p' .swiftlint.yml` | optional |
| osv-scanner  | known vulnerabilities in dependencies | 2.8.1  | `justfile` / `just --evaluate osv_scanner_version`             | optional |

`swift` and `swift format` are the build toolchain, so their hooks are **never**
skip-guarded (`core.md` § 1). SwiftLint and osv-scanner are **optional**: their
hooks are guarded, and CI runs them unguarded.

- **The Swift pin is checked, not only recorded.** swiftly, Swift's toolchain
  manager, runs the version in `.swift-version`. Xcode and a system-wide Swift
  ignore that file, so the recipes that run Swift call `check-swift` first, which
  fails on any other version.
- **SwiftLint checks its own pin.** It exits 2 when its version is not
  `swiftlint_version`.
- **Why swift-format.** It is part of the toolchain, so there is nothing more to
  install or pin.

## Config files

`.swift-version` — required.

```text
6.4.4
```

`Package.swift` — required: the first line and the loop at the end.

```swift
// swift-tools-version: 6.2
// per-repo: the line above is the oldest Swift the package supports.

import PackageDescription

// per-repo: the package's own name and targets.
let package = Package(
    name: "Example",
    targets: [
        .target(name: "Example"),
        .testTarget(name: "ExampleTests", dependencies: ["Example"], path: "tests/ExampleTests"),
    ]
)

// Compiler warnings are errors, in every target that has source code.
for target in package.targets
where [.regular, .executable, .test, .macro].contains(target.type) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}
```

`treatAllWarnings` needs tools version 6.2, so that is the lowest floor this slice
supports. A package that must support an older Swift removes the loop.

`Package.resolved` — required once the package has a dependency, and committed,
in a library too. The test run and the audit fail, rather than editing it, when it
is missing or out of date; run `swift package resolve` to update it.

`.gitignore` — required: this line, added to core's.

```text
.build/
```

`.swift-format` — required. The defaults, except for the indentation: swift-format
uses two spaces, and Xcode uses four.

```json
{
  "version": 1,
  "indentation": { "spaces": 4 },
  "lineLength": 100
}
```

swift-format ignores a misspelled top-level key without a warning.

`.swiftlint.yml` — required.

```yaml
# The pin: SwiftLint exits 2 when its own version differs.
swiftlint_version: 0.65.1

# Warnings fail too.
strict: true

excluded:
  - .build

# Bug-finding rules only: swift-format owns layout and naming. A misspelled rule
# prints a warning and is then ignored, so read the output after an edit.
only_rules:
  - blanket_disable_command
  - block_based_kvo
  - class_delegate_protocol
  - deployment_target
  - discarded_notification_center_observer
  - discouraged_direct_init
  - duplicate_conditions
  - duplicate_enum_cases
  - duplicated_key_in_dictionary_literal
  - dynamic_inline
  - force_cast
  - force_try
  - identical_operands
  - invalid_swiftlint_command
  - invisible_character
  - legacy_hashing
  - legacy_random
  - non_optional_string_data_conversion
  - notification_center_detachment
  - ns_number_init_as_function_reference
  - nsobject_prefer_isequal
  - overridden_super_call
  - private_unit_test
  - self_in_property_initialization
  - superfluous_disable_command
  - unhandled_throwing_task
  - unused_control_flow_label
  - unused_optional_binding
  - unused_setter_value
  - weak_delegate
```

- **Why not SwiftLint's default rules.** Some reject what swift-format writes:
  `trailing_comma` and `opening_brace` do. Others repeat its naming rules, or limit
  file and function length, which `core.md` § 7 keeps in one place. On
  swift-argument-parser, vapor and swift-nio, those style and size rules made most
  of the reports.
- **`force_try` and `force_cast` apply to tests too.** A failed `try!` or `as!`
  crashes the test process, so the remaining tests do not run. Use a throwing test
  with `try`, and `#require` or `XCTUnwrap`.
- **`force_unwrapping` is left out.** It also reports safe uses, such as a URL made
  from a constant string.

`tests/run.sh` — required: the single entry point (`core.md` § 6).

```bash
#!/usr/bin/env bash
# Single test entry point: the pre-push hook and CI both call this.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

just check-swift
# Fail when Package.resolved is missing or stale, instead of changing it.
swift test --force-resolved-versions "$@"
```

This is the single-slice runner. It has no `77` skip: Swift is required, so a
missing Swift is a failure. In a repo with several slices, the last three lines
become one stage of the composed runner.

SwiftPM looks for tests in `Tests/`, but `core.md` § 6 uses `tests/`. Those are two
directories on Linux and usually one on a Mac. Keep everything in `tests/` and give
each test target a `path:`, as above.

`.github/dependabot.yml` — required on GitHub: this entry, added to core's
`updates:` list (`core.md` § 8). Dependabot updates only what the file lists.

```yaml
- package-ecosystem: swift
  directory: /
  schedule:
    interval: weekly
  groups:
    swift:
      patterns:
        - "*"
```

This covers the packages in `Package.swift`, not the pins above or the `container:`
tags in the workflow. Bump those by hand, Swift at least for every security release.

On GitLab, core's `renovate.json` needs no addition: Renovate finds `Package.swift`
and the image tags in `.gitlab-ci.yml` by itself. The other pins are still bumped by
hand. That includes `.swift-version`, so Renovate's merge request for the image fails
until you bump that file there too.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    swift-format:
      glob: "*.swift"
      run: just fmt-swift {staged_files}
      stage_fixed: true

    swiftlint:
      glob: "*.swift"
      skip:
        - run: "! command -v swiftlint >/dev/null 2>&1"
      run: just lint-swift {staged_files}
```

`lefthook.yml` — pre-push:

```yaml
pre-push:
  commands:
    swift-format:
      glob:
        - "*.swift"
        - ".swift-format"
        - ".swift-version"
      run: just fmt-swift-check

    swiftlint:
      skip:
        - run: "! command -v swiftlint >/dev/null 2>&1"
      run: just lint-swift

    osv-scanner:
      glob: "Package.resolved"
      skip:
        - run: "! command -v osv-scanner >/dev/null 2>&1"
      run: just audit-swift

    tests:
      glob: "*"
      run: just test
```

`justfile` — the slice's recipes, added to core's justfile (which sets
`positional-arguments` and defines `test` as `bash tests/run.sh`):

```just
osv_scanner_version := "2.8.1"

# Fail unless the Swift on PATH is the one in .swift-version.
check-swift:
    #!/usr/bin/env bash
    set -euo pipefail
    want="$(cat .swift-version)"
    have="$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p')" || true
    # A .0 release can print two numbers, such as 6.0 for 6.0.0.
    case "$have" in
        *.*.*) ;;
        *.*) have="$have.0" ;;
    esac
    if [ "$have" != "$want" ]; then
        echo "ERROR: swift is '$have', .swift-version is $want: run 'swiftly install'" >&2
        exit 1
    fi

# Format Swift in place. No arguments: every tracked *.swift.
fmt-swift *files: check-swift
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.swift' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || swift format format --in-place --parallel -- "$@"

# Check every tracked *.swift without writing. It takes no file list, so its
# hook can also run when only the config or the Swift version changes.
fmt-swift-check: check-swift
    #!/usr/bin/env bash
    set -euo pipefail
    list="$(mktemp)"
    trap 'rm -f "$list"' EXIT
    git ls-files -z '*.swift' >"$list"
    while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    # Without --strict, findings are warnings and it exits 0.
    [ "$#" -eq 0 ] || swift format lint --strict --parallel -- "$@"

# Lint Swift. No arguments: every tracked *.swift.
lint-swift *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.swift' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    # With no files, swiftlint would lint the whole directory.
    [ "$#" -eq 0 ] || swiftlint lint --quiet -- "$@"

# Report known vulnerabilities in the locked dependencies. Asks osv.dev.
audit-swift: check-swift
    #!/usr/bin/env bash
    set -euo pipefail
    # SwiftPM fails here when Package.resolved is stale, or missing but needed.
    swift package resolve --force-resolved-versions
    if [ ! -e Package.resolved ]; then
        echo "No Package.resolved: the package has no dependencies to audit"
        exit 0
    fi
    osv-scanner scan source --lockfile Package.resolved

# Install the pinned swiftlint and osv-scanner where core's tools go. Linux
# only, like core's installer; needs curl and unzip.
install-swift-tools:
    #!/usr/bin/env bash
    set -euo pipefail
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64)
            arch=amd64
            swiftlint_sha=caeed6f4a679c35539ffaf124f6c4ab4a8416917f7d8796279dc52b74026059d
            osv_scanner_sha=57f5f728d1d2e5fe74c38e9e900d3ce707316b206360cfc3a798eb997d183b1f
            ;;
        Linux-aarch64 | Linux-arm64)
            arch=arm64
            swiftlint_sha=9ffa52f478e6d8eb485d37d14715ffac90abc81c58f3370d598bf75be05605f8
            osv_scanner_sha=883a9bd165b837e92a745ec87d7a307d663420009f553d1a78415a399a7d63fc
            ;;
        *)
            echo "ERROR: install-swift-tools supports Linux x86_64/aarch64 only" >&2
            exit 1
            ;;
    esac
    swiftlint_version="$(sed -n 's/^swiftlint_version: //p' .swiftlint.yml)"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL --retry 3 -o "$tmp/swiftlint.zip" "https://github.com/realm/SwiftLint/releases/download/$swiftlint_version/swiftlint_linux_$arch.zip"
    curl -fsSL --retry 3 -o "$tmp/osv-scanner" "https://github.com/google/osv-scanner/releases/download/v{{ osv_scanner_version }}/osv-scanner_linux_$arch"
    # Nothing is unpacked or installed until both files match their hash. Without
    # --strict, a malformed hash would only be a warning.
    printf '%s  %s\n' "$swiftlint_sha" "$tmp/swiftlint.zip" "$osv_scanner_sha" "$tmp/osv-scanner" | sha256sum --strict -c -
    # The other binary in the archive also needs libcurl and SourceKit.
    unzip -q "$tmp/swiftlint.zip" swiftlint-static -d "$tmp"
    bin="${TOOLS_BIN:-$HOME/.local/bin}"
    mkdir -p "$bin"
    install -m 0755 "$tmp/swiftlint-static" "$bin/swiftlint"
    install -m 0755 "$tmp/osv-scanner" "$bin/osv-scanner"
```

Core's `lint` recipe also runs `just fmt-swift-check` and `just lint-swift`.

- **swift-format can pass at pre-commit and fail at pre-push.** Formatting fixes
  layout, but the check also reports names it cannot fix, such as a constant in
  `snake_case`.
- **The pre-push SwiftLint hook has no glob**, an exception to the slice
  contract. Its recipe takes files, so `hook-just-gate.sh` allows only the glob
  `*.swift`. That would skip a change to `.swiftlint.yml` alone, which can fail
  the hook.
- **On a Mac**, install both tools with Homebrew. If Homebrew has a newer
  SwiftLint than the pin, download the pinned release instead.
- **A vulnerability with no fix** can be accepted in `osv-scanner.toml`, with a
  reason and an expiry date.
- **The `tests` glob is everything.** A Swift test can read any file in the repo,
  so a narrower glob would skip tests that a change can break.

## CI job

**The jobs run on Linux on both platforms**, in the official Swift image. It is the
only way to get the exact pin: GitHub's `ubuntu-24.04` runner has its own Swift,
which changes with the runner image. A package that uses Apple-only frameworks,
such as SwiftUI, does not build on Linux and needs a macOS job instead (see
`## Open decisions`).

These are the **single-slice** jobs. They slot into core's `lint`, `test` and
`security` stages, and call the recipes the hooks call. On GitHub, add every job
you use to `merge-gate`'s `needs:`.

A repo rendered from `templates/` already has core's own `lint` and `test` jobs,
and those reach Swift through `just lint` and `just test`. There, add only
`swift-security`, and prepare core's two jobs:

- **GitHub:** give both jobs the `container:` line and the two steps after the
  checkout from `swift-lint`, and put `- run: just install-swift-tools` before
  `just lint`.
- **GitLab:** set each job's `image:` to the one `swift-lint` uses, and put
  `just install-swift-tools` before `just lint`.

GitHub Actions — `lint`, `test` and `security` stages:

```yaml
swift-lint:
  runs-on: ubuntu-24.04
  container: swift:6.4.4-trixie # pinned tag, never :latest
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils
    - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"
    - run: bash bin/install-tools.sh
    - run: just install-swift-tools
    - run: just fmt-swift-check
    - run: just lint-swift

swift-test:
  runs-on: ubuntu-24.04
  container: swift:6.4.4-trixie
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils
    - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"
    - run: bash bin/install-tools.sh
    - run: just test

swift-security:
  runs-on: ubuntu-24.04
  container: swift:6.4.4-trixie
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils
    - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"
    - run: bash bin/install-tools.sh
    - run: just install-swift-tools
    - run: just audit-swift
```

GitLab CI — `lint`, `test` and `security` stages:

```yaml
swift-lint:
  stage: lint
  image: swift:6.4.4-trixie # pinned tag, never :latest
  script:
    - just install-swift-tools
    - just fmt-swift-check
    - just lint-swift

swift-test:
  stage: test
  image: swift:6.4.4-trixie
  script:
    - just test

swift-security:
  stage: security
  image: swift:6.4.4-trixie
  script:
    - just install-swift-tools
    - just audit-swift
```

- **The Swift image has no curl or unzip**, which both installers need. On GitHub
  the `apt-get` step adds them. On GitLab the rendered `before_script` does, and it
  also runs `bin/install-tools.sh` and puts `~/.local/bin` on PATH; a hand-written
  one must do the same.
- **`safe.directory`:** in a container job the checkout belongs to another user, so
  git refuses to list its files until this is set.
- The image tag is a second copy of the Swift pin. Bump it with `.swift-version`.
  `check-swift` catches a mismatch: every job runs it, and it fails when the image's
  Swift is not the pinned one. containers-db's
  `tests/baseline/swift-slice.test.sh` compares only the copies in this document.
- A vulnerability can be published without any change to the repo, and none of
  these jobs runs on a schedule. Add one. On GitHub, put the `swift-security` steps
  in a second workflow with an `on: schedule` cron trigger, and give it the same
  top-level `permissions: contents: read` as the main one (`core.md` § 3). On
  GitLab, create a pipeline schedule in the project's settings.

## Test framework & runner

**Swift Testing** (`import Testing`) for new tests, run as `swift test` **from** the
single entry point `tests/run.sh` (`core.md` § 6), never as a second CI job or hook
beside it. It ships with the toolchain, and a failed `#expect` shows the values it
compared. The same command also runs XCTest tests, so existing ones can stay, and
XCTest is still needed for performance and UI tests.

**Selector.** The Swift mapping for `test-tiers.md` § The selector contract. It maps
a path to its target, and a target to every test target that depends on it. The
templates render no selector; until a repo adds one, `tests/run.sh` runs the full
suite, which is always allowed.

| Changed path | Tests selected |
| ------------ | -------------- |
| a file in a target's directory (`Sources/<target>/**`, resources too) | every test target that depends on that target, directly or not |
| a file in a test target's directory (`tests/<target>/**`) | that test target |
| `Package.swift`, `Package.resolved`, `.swift-version`, shared test support (`tests/*Support/**`), `justfile`, `tests/run.sh`, lint, CI and hook config | **full suite** |
| a deleted path, any path not listed above, or a selection that is empty | **full suite** |

When a path matches two rows, the wider selection wins. For the first two rows,
with `file` set to the changed path, this prints the `--filter` for it. It needs
jq, which the Swift image does not have:

```bash
swift package describe --type json | jq -r --arg file "$file" '
  .targets as $all
  | def users: ., (.name as $n | $all[] | select(.target_dependencies // [] | index($n)) | users);
  [$all[] | select(.path as $dir | $file | startswith($dir + "/")) | users
    | select(.type == "test") | .c99name]
  | unique | select(length > 0) | "^(" + join("|") + ")[.]"'
```

Pass each line to `tests/run.sh` as its own `--filter`. Two failures are silent, so
the selector must check for them and select the full suite:

- The command prints nothing when no target owns the path or no test depends on it.
- `swift test` exits 0 when a filter matches no test. Check that each filter matches
  a line of `swift test list`.

`swift test` still builds every target, so a narrowed run notices a target that no
longer compiles. The mapping misses a test that reads another target's files or runs
a program it does not depend on, and code compiled only on another system. The full
run after merge covers those, as far as it runs on those systems.

## Size-budget override

`swift` — the `per_language.swift` key under `review_size_thresholds` in
`check-decomposition/thresholds.yml`.

## Open decisions

- **Validation on a real project.** Remove the provisional mark once a repo has used
  the slice with its hooks and CI. Owner: the repo-baseline epic (#557).
- **A macOS job.** The options are none, a second `swift-test` on GitHub's macOS
  runner, or macOS instead of Linux for a package that needs Apple frameworks. The
  runner must have an Xcode with the pinned Swift: 6.4.4 comes with Xcode 27.3, which
  is not the default on any GitHub runner as of 2026-12-22. GitLab's hosted macOS
  runners were not evaluated. Owner: the repo-baseline epic (#557), with the first
  repo that needs one.
- **Where the pins come from.** Baseline pins derive from the catalog, but `tools/`
  has no Swift, SwiftLint or osv-scanner entry. The versions and the SHA-256 hashes
  are set by hand, and `bin/baseline-pins.sh` (#623) does not write this slice.
  Owner: the repo-baseline epic (#557).
