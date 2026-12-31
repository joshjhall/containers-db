# Repo Baseline — Test Tiers

Companion to `core.md` § 6. **When** each part of the test suite runs, and the
contract for the script that decides which subset to run. The default without
this is the full suite at every tier — pre-push, every MR/PR pipeline, the
default branch, and again on every rebase — and with fast-forward-only merges
and parallel contributors that repetition, not the tests, sets the pace of the
merge flow.

Language slices fill in the concrete selector (`slice-contract.md` § Test
framework & runner); this file states what every selector must guarantee. The
templates render no selector yet: a rendered `tests/run.sh` runs the full suite
at every tier, which conforms.

---

## The tier model

| Tier | Runs | Selection |
| ---- | ---- | --------- |
| `pre-push` | fast lints + tests for the diff | diff against the merge-base; a patch-identical rebase may skip the tests (and records that it did) |
| `MR / PR gate` | full lints; tests for the affected units **and their dependents** | the path → selector mapping |
| `default branch post-merge` | full suite + coverage | everything |
| `scheduled` | slow suites, nightly-toolchain and cross-platform matrices, dependency audits | everything |
| `release` | everything + performance + API-compatibility checks | everything |

Two rules hold across every row:

- **A tier may run more than its selection, never less.** A repo whose MR gate
  runs the full suite conforms; one whose post-merge run is a subset does not.
- **Lints are not tiered below the MR gate.** Narrowing applies to tests; the
  MR gate always runs every linter over the whole tree (`core.md` § 3), because
  a lint is cheap and a whole-tree invariant has no owning path.

---

## The selector contract

The selector is where repos get tiering wrong, so its guarantees are fixed:

- **One mapping source, one script.** The path → selector mapping lives in
  **one** checked-in source — a map file, or a mapping *derived* from checked-in
  files (librarian derives it from its shard manifest and gate text) — read by
  **one** script that every hook and CI job that narrows calls. Two mappings
  drift.
- **Fails toward running more.** A path the mapping does not cover, a
  **deleted** path, or a **cross-cutting** path — dependency manifests,
  lockfiles, CI config, the hook config, shared test infrastructure, the
  selector and its mapping — selects the **full suite**. So does an undecidable
  range (no merge-base, an empty or unreadable change list), and so does a
  changed path whose rule matches no test: an empty selection is never a pass.
  Under-selection is silent; over-selection only costs time. Build the change
  list with `git diff --no-renames --name-only`: with rename detection on, a
  rename lists only the new path and hides the deleted one.
- **States what it can miss.** A mapping is an approximation. A slice names the
  dependents its mapping cannot see and does not send to the full suite; the full
  run after merge covers those.
- **No filter in front of it.** A hook or CI job that narrows calls the selector
  for every change; one that always runs the full suite does not need it. A hook
  `glob:` or a CI path filter that leaves out a path skips the selector for that
  path, so nothing falls back to the full suite. Widen or remove the slice's
  `tests` glob when adding one.
- **Prints its selection and the reason.** Every run names what it selected,
  what it narrowed out, and — on a full-suite fallback — which path or condition
  forced it. A narrowed run says it is narrowed, so it is never read as a full
  pass.
- **An override forces the full suite.** An MR/PR label, `ci::full-tests` on
  both forges, at the MR gate, and an environment variable at pre-push, each
  select everything. A repo adds the label together with its selector;
  `platform/labels.yml` leaves it out, because without a selector nothing reads
  it.
- **A patch-identical rebase may skip, and records it.** When the pushed range's
  `git patch-id --verbatim` values (git 2.39+) are the same, in the same order,
  as those of one range already tested, pre-push may skip the tests; it prints
  the skip, and still runs the lints. Matching commits one by one is not enough:
  a rebase that drops or reorders commits would pass, and its tree was never
  tested. Do not use `--stable`: it ignores whitespace, so an indentation-only
  change to Python or YAML would count as already tested. A range holding a
  commit with no patch ID, such as a merge, never qualifies.
- **A red default branch blocks merges.** Once the MR gate runs a subset, the
  post-merge full run is the coverage guarantee — so a red default branch must
  block further merges until it is green again, or a defect the subset missed
  compounds under every later merge. This is the merge-queue rule
  (joshjhall/librarian#1277).

---

## Per-language selectors

Each slice's `## Test framework & runner` names its concrete selector in a
`**Selector.**` paragraph; `tests/baseline/validate-slices.sh` fails a slice
without one. The shapes:

- **Rust** — `cargo nextest` filtersets by **module path**. Crate-level
  selection buys nothing in the common one-large-crate repo, so map paths to
  module prefixes. Provisional until nextest is adopted; `languages/rust.md` has
  the path table. For a change to `crates/mycrate/src/parser.rs`:

  ```bash
  cargo nextest run -E '(package(mycrate) & (test(/^parser::/) + kind(test))) + (rdeps(mycrate) - package(mycrate))'
  ```

  A plain `test(/^parser::/) + rdeps(mycrate)` narrows nothing, because
  `rdeps(mycrate)` includes `mycrate` itself.
- **Python** — pytest node selection: in a package, map `src/<pkg>/…` to
  `tests/<pkg>/`; in a flat scripts repo, select the tests whose text names the
  changed script. A script or package that another one imports or runs selects
  the full suite. Pass the result to the single entry point. A change to
  `conftest.py`, `pyproject.toml`, or the lockfile is cross-cutting.
- **TypeScript/JS** — `vitest related`, which follows imports, so no mapping is
  written by hand. Run it per changed file with `--passWithNoTests=false`: by
  default it exits 0 for a file that no test imports. The manifest, lockfile,
  `tsconfig*.json`, and test config and setup files are cross-cutting.
- **Go** — packages, by import: the changed package and every package whose tests
  reach it, found with `go list -test`. `go.mod`, `go.sum` and shared test helpers
  select the full suite. `languages/go.md` has the path table and the command.
- **Ruby** — test files that mirror the source path: `lib/<dir>/<path>.rb` maps
  to `test/<dir>/<path>_test.rb`. A top-level `lib/<name>.rb` selects the full
  suite, as do the `Gemfile` and its lockfile. Provisional, like the slice;
  `languages/ruby.md` has the path table.
- **Swift** — test targets, by dependency: the changed target's own tests and those
  of every target that depends on it, found with `swift package describe`.
  `Package.swift`, `Package.resolved` and shared test support select the full suite.
  Provisional, like the slice; `languages/swift.md` has the path table and the
  command.
- **Shell** — test-file selection by text match, librarian's pattern below. A
  script that another script sources or runs selects the full suite.

---

## Reference implementation

librarian's own narrowing is the reference for the shell slice:
`tests/lib/narrow.sh`. At pre-push `bin/prepush-quality-gates.sh` drives it,
handing `tests/run-all.sh --changed-files <list>` the pushed range; in PR CI
`bin/ci-select.sh` calls the same mapping. What it shows (paths and issue
numbers in this section are librarian's, read at commit `c338ff3`):

- **The mapping is derived, not restated** — stages come from the shard
  manifest, and a stage is selected when its gate's text names a changed path,
  its basename, or its owning directory.
- **Always-run is a property, not a list** — every `lint-*` gate, and any gate
  whose text walks the tree, runs on every push.
- **Fail-open paths** — `tests/lib/`, `tests/shards/`, `bin/`, `.github/`, the
  runner and the hook config, and any unmapped path, fall back to the full suite.
- **Deleted paths fall short of the contract.** `narrow.sh` treats a deleted
  path as an ordinary one. If no gate names it, it is unmapped and the full
  suite runs; if a gate's text still names it, only that gate is selected, where
  the contract requires the full suite. joshjhall/librarian#1296 pinned both
  behaviors with tests; it did not change them. Do not copy this part, nor its
  treatment of a path matched only by its directory: `narrow.sh` counts that as
  mapped, so a script with no test of its own can run only unrelated suites. The
  shell slice selects the full suite there.
- **Visible narrowing** — `[NARROWED]` per skipped stage and a closing
  `NARROWED RUN … NOT a full pass` banner; `LIBRARIAN_PREPUSH_FULL=1` forces
  everything.
- **Smoke subsets inside a gate** — narrowing picks *stages*; a gate whose cost
  is a whole-tree regression sweep also needs a *smoke* subset of itself.
  `tests/lib/tier.sh` resolves `LIBRARIAN_TEST_TIER`: smoke on a narrowed run,
  full otherwise, `LIBRARIAN_TEST_TIER=full` or `LIBRARIAN_PREPUSH_FULL=1`
  force full, and an unknown value fails loud. Smoke keeps every negative
  fixture, the changed files, and a fixed canary set. A changed *subject* of the
  sweep (a scanner, the gate itself) escalates it to full.

It is a **text-match approximation**: it cannot follow an indirect dependency (a
sourced helper whose only consumer is the file a gate names). librarian accepts
that because the tiers above it run more; the shell slice does not, and selects
the full suite for a script that another script uses. Where librarian itself
falls short of this contract is recorded in `core.md` § 9; extracting the
selector into a script the scaffold renders is future work.

### Scheduled tier

librarian's `scheduled` row is `.github/workflows/regression-tier.yml`: weekly
cron plus `workflow_dispatch`, running the full sweeps of the three tiered gates
(shell portability, the bash↔python pre-scan differential, lint-gate
integrity). A gate moves there only if it is regression-only for unchanged
inputs. The macOS `bsd-probe` job stays per-PR: it costs no wall clock and is a
merge-gate component. A red run must not read as silence. `bin/regression-tier.sh`
refuses to call a sweep green unless it ran **full** with **nothing skipped**,
and on red it opens a tracking issue or comments on the open one.
