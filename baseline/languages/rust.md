# Repo Baseline — Rust Slice

Language slice for Rust. Conforms to `../slice-contract.md`; adds to
`../core.md`, never relaxes it. It is written for a Cargo **workspace**; the
single-crate variant is noted under `## Config files`.

The values are joshjhall/containers' configuration at commit `397bcf8`.
`## Differences from containers` lists where the slice departs from it, with the
reason. No Rust templates exist yet, so the `just` recipes are written
out here under `## Hook entries`.

## Tools & versions

| Tool       | Purpose                       | Pinned version | Single source / accessor                                  | Class    |
| ---------- | ----------------------------- | -------------- | --------------------------------------------------------- | -------- |
| rust       | compiler, cargo, test runner  | 1.99.0         | `rust-toolchain.toml` `channel` / read by rustup itself   | required |
| clippy     | lint                          | 1.99.0         | `rust-toolchain.toml` `components` (ships with the toolchain) | required |
| rustfmt    | format (auto-fix)             | 1.99.0         | `rust-toolchain.toml` `components` (ships with the toolchain) | required |
| MSRV       | oldest Rust the code supports | 1.99 (floor)   | `Cargo.toml` `rust-version`; `clippy.toml` `msrv` repeats it | required |
| cargo-deny | advisories, licenses, bans    | 0.22.3         | `justfile` / `just --evaluate cargo_deny_version`         | optional |

The first three are the build toolchain, so their hooks are **never**
skip-guarded (`core.md` § 1): a machine without cargo cannot produce a Rust
change worth committing. cargo-deny is **optional**: its pre-push hook is
guarded, and CI runs it unguarded.

The toolchain pin and the MSRV answer different questions. The pin is the exact
compiler everyone runs, so a new clippy lint cannot fail CI and pass locally.
The MSRV is a promise to users, and may be older. While both name the same
minor release, the ordinary jobs also test the MSRV; once the pin moves ahead,
add a job that builds on the MSRV.

`rust-toolchain.toml` works only through rustup. A cargo from Homebrew or a
Linux distribution ignores the file, and then only the `rust-version` floor
protects the build.

## Config files

`rust-toolchain.toml` — required.

```toml
[toolchain]
channel = "1.99.0"
profile = "minimal"
components = ["clippy", "rustfmt"]
```

`Cargo.toml` — required: these tables, in the workspace root manifest.

```toml
[workspace]
resolver = "3"
# per-repo: the workspace's crates.
members = ["crates/*"]

[workspace.package]
edition = "2024"
# per-repo: the oldest Rust the code supports; must match clippy.toml's msrv.
rust-version = "1.99"

[workspace.lints.rust]
unsafe_code = "forbid"

[workspace.lints.clippy]
all = "warn"
pedantic = "warn"
nursery = "warn"
```

`crates/<name>/Cargo.toml` — required: these lines, in **every** member. Without
`[lints]`, the workspace lint tables do not apply to that crate, and nothing reports it.

```toml
[package]
edition.workspace = true
rust-version.workspace = true

[lints]
workspace = true
```

The lints are `warn` so a local build stays usable; the `lint-rs` recipe turns
every warning into an error. A single-crate repo has no workspace: it puts
`edition` and `rust-version` under `[package]`, and the lint tables under
`[lints.rust]` and `[lints.clippy]`.

`clippy.toml` — required.

```toml
# Workspace lint levels are in Cargo.toml [workspace.lints.clippy].
# per-repo: must match Cargo.toml's rust-version.
msrv = "1.99"
```

When the two versions disagree, clippy prints a warning and follows
`clippy.toml`, so keep them equal.

`.rustfmt.toml` — required.

```toml
# Must match Cargo.toml's edition: rustfmt does not read Cargo.toml.
edition = "2024"
max_width = 100
tab_spaces = 4
use_small_heuristics = "Max"
```

`edition` is needed here because the recipes call `rustfmt` on files directly.
Only `cargo fmt` passes the manifest's edition along.

`deny.toml` — required.

```toml
# Tuning: raise individual exceptions (skip a single crate, allow a single
# license) instead of widening whole categories, and give each one a reason.

[graph]
all-features = true

[output]
feature-depth = 1

[advisories]
version = 2
yanked = "deny"
# per-repo: { id = "RUSTSEC-…", reason = "why it cannot affect this repo" }
ignore = []

[licenses]
version = 2
# per-repo: the licenses this project may ship.
allow = [
  "MIT",
  "Apache-2.0",
  "Apache-2.0 WITH LLVM-exception",
  "BSD-2-Clause",
  "BSD-3-Clause",
  "ISC",
  "Unicode-3.0",
  "Zlib",
]
confidence-threshold = 0.8
# per-repo: { allow = ["<license>"], crate = "<name>" }
exceptions = []

[bans]
multiple-versions = "warn"
wildcards = "deny"
# Lets unpublished workspace crates depend on each other by path, without
# weakening the wildcard check for published crates.
allow-wildcard-paths = true
highlight = "all"
workspace-default-features = "allow"
external-default-features = "allow"
allow = []
deny = []
# per-repo: { crate = "<name>:<range>", reason = "who pulls it in" }
skip = []
skip-tree = []

[sources]
unknown-registry = "deny"
unknown-git = "deny"
allow-registry = ["https://github.com/rust-lang/crates.io-index"]
# per-repo: git dependencies, each pinned by full commit SHA in Cargo.toml.
allow-git = []
```

`Cargo.lock` — required, and committed for libraries too: every recipe that
resolves dependencies passes `--locked`, which fails when the lockfile is
missing or out of date.

`tests/run.sh` — required: the single entry point (`core.md` § 6).

```bash
#!/usr/bin/env bash
# Single test entry point: the pre-push hook and CI both call this.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

cargo test --workspace --locked "$@"
```

This is the single-slice runner. It has no `77` skip: cargo is required, so a
missing cargo is a failure. In a repo with several slices, the `cargo test` line
becomes one stage of the composed runner.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    rustfmt:
      glob: "*.rs"
      run: just fmt-rs {staged_files}
      stage_fixed: true

    clippy:
      glob:
        - "*.rs"
        - "*Cargo.toml"
        - "Cargo.lock"
        - "clippy.toml"
        - "rust-toolchain.toml"
        - ".cargo/*"
      run: just lint-rs
```

`lefthook.yml` — pre-push:

```yaml
pre-push:
  commands:
    rustfmt:
      glob:
        - "*.rs"
        - ".rustfmt.toml"
        - "rust-toolchain.toml"
      run: just fmt-rs-check

    clippy:
      glob:
        - "*.rs"
        - "*Cargo.toml"
        - "Cargo.lock"
        - "clippy.toml"
        - "rust-toolchain.toml"
        - ".cargo/*"
      run: just lint-rs

    cargo-deny:
      glob:
        - "*Cargo.toml"
        - "Cargo.lock"
        - "deny.toml"
      skip:
        - run: "! command -v cargo-deny >/dev/null 2>&1"
      run: just deny-rs

    tests:
      glob: "*"
      run: just test
```

`justfile` — the slice's recipes, added to core's justfile (which sets
`positional-arguments` and defines `test` as `bash tests/run.sh`):

```just
cargo_deny_version := "0.22.3"

# Format Rust in place. No arguments: every tracked *.rs.
fmt-rs *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.rs' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || rustfmt -- "$@"

# Check the formatting of every tracked *.rs without writing. It takes no file
# list, so its hook can also run when only the rustfmt config changes.
fmt-rs-check:
    #!/usr/bin/env bash
    set -euo pipefail
    list="$(mktemp)"
    trap 'rm -f "$list"' EXIT
    git ls-files -z '*.rs' >"$list"
    while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    [ "$#" -eq 0 ] || rustfmt --check -- "$@"

# Lint the whole Rust workspace, tests and examples included. Warnings fail.
lint-rs:
    cargo clippy --workspace --all-targets --locked -- -D warnings

# Audit dependencies: advisories, licenses, duplicate versions, sources.
deny-rs:
    cargo deny --locked check
```

Core's `lint` recipe also runs `just lint-rs` and `just fmt-rs-check`.

- **clippy lints the whole workspace, even at pre-commit.** This is the one
  exception to `core.md`'s staged-files rule: clippy checks crates, not single
  files. Incremental builds keep the repeat runs short. Its recipe takes no
  file list, so its glob only decides when it runs.
- **Write `*Cargo.toml`, never `**/Cargo.toml`.** On lefthook 2.2.1,
  `**/Cargo.toml` misses the root manifest and `Cargo.toml` misses the crates'
  manifests, so either one silently skips the hook. `*Cargo.toml` matches both.
- **The `tests` glob is everything.** A Rust test can read any file in the repo
  (`include_str!`, fixtures), so a narrower glob would skip tests that a change
  can break.
- **rustfmt follows `mod` lines.** Given `lib.rs`, it also formats the child
  modules that file declares. A child that was not staged is formatted in the
  working tree but left out of the commit.

## CI job

These are the **single-slice** jobs. They slot into core's `lint`, `test` and
`security` stages, and call the recipes the hooks call. On GitHub, add every job
you use to `merge-gate`'s `needs:`.

A repo rendered from `templates/` already has core's own `lint` and `test` jobs,
and those reach cargo through `just lint` and `just test`. There, add only
`rust-security`, and give core's two jobs the toolchain:

- **GitHub:** add `- run: rustup toolchain install` before the `just` step. The
  runner already has rustup.
- **GitLab:** set each job's `image:` to the one `rust-lint` uses, and put
  `rustup toolchain install` first in its `script:`. Core's default image has no
  cargo, so without this both jobs fail.

`bin/install-tools.sh` is core's installer and provides `just`. `rustup
toolchain install` with no arguments installs what `rust-toolchain.toml` names,
so no job repeats the Rust version. It needs rustup 1.28 or newer.

GitHub Actions — `lint`, `test` and `security` stages:

```yaml
rust-lint:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: rustup toolchain install
    - run: just fmt-rs-check
    - run: just lint-rs

rust-test:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: rustup toolchain install
    - run: just test

rust-security:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: rustup toolchain install
    - name: Install cargo-deny
      run: |
        deny_version="$(just --evaluate cargo_deny_version)" || exit 1
        cargo install --locked "cargo-deny@$deny_version"
    - run: just deny-rs
```

GitLab CI — `lint`, `test` and `security` stages:

```yaml
rust-lint:
  stage: lint
  image: rust:1.99.0-slim-trixie # pinned tag, never :latest
  script:
    - rustup toolchain install
    - just fmt-rs-check
    - just lint-rs

rust-test:
  stage: test
  image: rust:1.99.0-slim-trixie
  script:
    - rustup toolchain install
    - just test

rust-security:
  stage: security
  image: rust:1.99.0-slim-trixie
  script:
    - rustup toolchain install
    - deny_version="$(just --evaluate cargo_deny_version)" || exit 1
    - cargo install --locked "cargo-deny@$deny_version"
    - just deny-rs
```

- The GitLab jobs inherit core's `default: before_script`, which runs
  `bin/install-tools.sh`. That script needs a Debian-based image, so do not use
  `-alpine`.
- The image ships rustup's minimal profile, without clippy or rustfmt. The
  `rustup toolchain install` line adds them.
- The image tag is a second copy of the Rust pin. Bump it with
  `rust-toolchain.toml`. Nothing in your repo compares the two: on a mismatch,
  rustup downloads the pinned version and the job passes. Check that they match in
  every change to either, Renovate's included. containers-db's
  `tests/baseline/rust-slice.test.sh` compares only the copies in this document.
- On GitHub, add two entries to `.github/dependabot.yml` (`core.md` § 8): `cargo` for
  the crates and `rust-toolchain` for `rust-toolchain.toml`. The first does not
  cover the second.
- On GitLab, core's `renovate.json` needs no addition: Renovate finds `Cargo.toml`,
  `rust-toolchain.toml` and the image tags in `.gitlab-ci.yml` by itself. It
  normally updates the last two in one merge request.
- An advisory can appear without any change to the repo, and none of these jobs
  runs on a schedule. Add one, as containers does. On GitHub, put the
  `rust-security` steps in a second workflow with an `on: schedule` cron
  trigger, and give it the same top-level `permissions: contents: read` as the
  main one (`core.md` § 3). On GitLab, create a pipeline schedule in the project's settings.

## Test framework & runner

Rust's built-in test harness, run as `cargo test --workspace --locked` **from**
the single entry point `tests/run.sh` (`core.md` § 6), never as a second CI job
or hook beside it. This includes doctests. Unit tests sit in a `#[cfg(test)]`
module beside the code; integration tests are `crates/<name>/tests/*.rs`.

**Selector.** The Rust mapping for `test-tiers.md` § The selector contract. It
uses cargo-nextest filtersets by **module path**, because selecting by crate
gains nothing when most code is in one large crate. It is provisional until
nextest is adopted (`## Open decisions`); until then `tests/run.sh` runs the full
suite, which is always allowed.

| Changed path | Tests selected |
| ------------ | -------------- |
| `crates/<name>/src/<module>.rs`, `crates/<name>/src/<module>/**` | that module's unit tests, the crate's integration tests, and every test in the crates that depend on it |
| `crates/<name>/src/lib.rs`, `crates/<name>/src/main.rs`, `crates/<name>/src/bin/**` | the whole crate and the crates that depend on it: `rdeps(<name>)` |
| `crates/<name>/tests/<file>.rs` | that integration test: `binary_id(<name>::<file>)` |
| `Cargo.toml` (any), `Cargo.lock`, `build.rs`, `rust-toolchain.toml`, `.cargo/**`, shared test helpers (`tests/common/**`), `tests/run.sh`, CI and hook config | **full suite** |
| a deleted path, or any path not listed above | **full suite** |

When a path matches two rows, the wider selection wins. For a change to
`crates/mycrate/src/parser.rs`, the first row is:

```bash
cargo nextest run -E '(package(mycrate) & (test(/^parser::/) + kind(test))) + (rdeps(mycrate) - package(mycrate))'
```

The subtraction matters: `rdeps(mycrate)` includes `mycrate` itself, so a plain
`test(/^parser::/) + rdeps(mycrate)` selects the whole crate. The first row can
still miss a test in another module of the same crate that calls the changed one;
the full run after merge covers that. nextest does not run doctests, so a
narrowed run adds `cargo test --doc`, with `-p` for the changed crate and for
each crate that depends on it.

## Size-budget override

`rs` — the `per_language.rs` key under `review_size_thresholds` in
`check-decomposition/thresholds.yml`.

## Open decisions

- **Where the pins come from.** Baseline pins derive from the catalog, but
  `tools/` has no `cargo-deny` entry, so its version is set by hand in the
  justfile. The Rust pin equals `tools/rust/index.json`'s `default_version`
  today, but is also copied by hand: `bin/baseline-pins.sh` (#623) does not
  write this slice. Owner: the repo-baseline epic (#557).
- **Adopting cargo-nextest.** It would make the selector above usable. Against
  it: it has no catalog entry either, and it does not run doctests, so
  `cargo test --doc` would have to stay beside it. Owner: the repo-baseline
  epic (#557).

## Differences from containers

`.rustfmt.toml`, `clippy.toml` and the lint levels have the same settings as
containers. The rest of the config, hooks and checks differs as follows. How
containers' workflows are wired (path filters, caches, rollup jobs, private git
access) is not listed.

| Area               | containers at `397bcf8`                       | This slice                         | Why |
| ------------------ | --------------------------------------------- | ---------------------------------- | --- |
| Toolchain pin      | `1.99` in CI; no `rust-toolchain.toml`        | exact, in `rust-toolchain.toml`    | `core.md` § 4: an exact pin in one source |
| rustfmt hook       | checks only                                   | fixes and re-stages                | `core.md` § 1: formatters auto-fix |
| rustfmt call       | `cargo fmt`                                   | `rustfmt` on every tracked `*.rs`  | the hook passes staged files, and CI runs the same recipes |
| clippy scope       | per staged crate in the hook; CI omits `--all-targets` | whole workspace with `--all-targets`, everywhere | the hook and CI run one recipe, and test code is linted |
| `--locked`         | not passed                                    | clippy, tests and cargo-deny       | CI must not resolve versions the lockfile does not name |
| Missing cargo      | hook prints a rebuild hint, then fails        | hook fails                         | the hint is about containers' own image |
| Tests at pre-push  | only the pushed crates                        | full suite                         | `core.md` § 1: the hook runs what CI runs |
| Lint at pre-push   | no rustfmt or clippy hook                     | both run again                     | `core.md` § 1: the hook runs what CI runs |
| clippy and rustfmt triggers | crate sources, the root `Cargo.toml` and `.rustfmt.toml` | also `Cargo.lock`, crate manifests, `clippy.toml`, the toolchain and `.cargo/` | each of them can change the result. A commit that changes only `.rustfmt.toml` is checked at pre-push, not at pre-commit: the pre-commit hook fixes staged `*.rs` files |
| cargo-deny hook    | runs on every push                            | runs when a manifest, `Cargo.lock` or `deny.toml` changes | nothing else in a push changes the result; new advisories need the scheduled run described under `## CI job` |
| Newest stable Rust | a non-blocking clippy job on floating `stable` | omitted                           | `core.md` § 4: exact pins; add it to see new lints before a toolchain bump |
| cargo-audit, osv-scanner | run beside cargo-deny                   | omitted                            | cargo-deny reads the same RustSec advisories as cargo-audit; osv-scanner is not a Rust tool |
| CI runners         | an OS matrix                                  | one Linux runner                   | core's jobs use one runner; add a matrix if the repo supports other systems |
| CI build step      | `cargo build --workspace` after the tests     | omitted                            | `lint-rs` already checks every target |
| cargo-deny in CI   | separate scheduled workflow                   | `security` stage on every change; the schedule is left to the repo | `core.md` § 3: the stage includes the dependency audit |
| cargo-deny pin     | `lib/features/rust-dev.sh`                    | `justfile`                         | that script is part of containers' image build |
| `deny.toml` advisory ignores, license exception, duplicate skips, git source | filled in | empty lists | each entry is specific to containers' dependencies |
| `deny.toml` `db-path`, `db-urls` | set                             | omitted                            | cargo-deny's defaults fetch the same database |
| `.cargo/config.toml` | caps test threads at 4 and fetches git with the CLI | omitted                  | both suit containers' own build environment |
| `Cargo.toml` members, `license`, `repository`, dependencies, `dist` profile | set | `crates/*`; the rest omitted | specific to containers' crates |
