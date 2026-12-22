# Repo baseline

The repo-baseline standard: the hook layout, always-on tools, CI shape,
version-pinning policy, and docs/test minimums every repo gets, plus the
templates that render it. containers-db is the single source of truth (#558);
consumers pin a containers-db commit SHA until catalog snapshots land.

| Path                             | What it is                                                         |
| -------------------------------- | ------------------------------------------------------------------ |
| `core.md`                        | The language-neutral spec                                          |
| `slice-contract.md`              | The headings every language slice must carry                       |
| `test-tiers.md`                  | When each part of the test suite runs, and the test-selector contract |
| `languages/<lang>.md`            | One slice per language (`shell`, `python`, `rust`, `typescript`, `go`, `ruby`, `swift`) |
| `templates/`                     | `manifest.tsv`, `render.sh`, and the per-slice template files      |
| `platform/`                      | API-only host settings (rulesets, merge settings, labels)          |
| `SOURCE`                         | Provenance of the imported tree                                    |
| `Cargo.toml`, `build.rs`, `src/` | The `repo-baseline` crate that embeds `templates/` and `platform/` |

Render a repo's files with:

```bash
baseline/templates/render.sh --slices shell,python --ci github --out DIR
```

## Consuming the templates from Rust

`baseline/` is also the `repo-baseline` crate. Its `build.rs` embeds every file
under `templates/` into `repo_baseline::FILES` (`(path, bytes)`, sorted), so a
consumer pins a snapshot by commit and renders offline with no checkout:

```toml
[dependencies.repo-baseline]
git = "https://github.com/joshjhall/containers-db"
rev = "<full commit sha>"
```

`repo_baseline::get(path)` looks up one file, and `repo_baseline::TEMPLATES_DIR`
is the build-host path of `templates/` (for tests that run `render.sh` against
the same snapshot). joshjhall/containers' `stibbons setup standards` is the
first consumer.

The crate embeds `platform/` too, as a separate table so a template path and a
platform path never collide: `repo_baseline::platform::FILES`,
`repo_baseline::platform::get("github.yml")`, and `repo_baseline::platform::DIR`
(the build-host path, for tests). One rev pins both trees, so the ruleset's
required `merge-gate` check always matches the CI template it came with.
`stibbons setup platform` reads the spec from here. The build refuses a symlink
or other non-regular file in either tree, a file or directory name containing a
control character, and a tree root that is itself a symlink.

## Provenance

Imported from librarian 0.18.0 (`plugins/dev-core/skills/repo-baseline/`) plus
the `pygments>=2.20.0` pin that joshjhall/containers' stibbons carried as a
local patch, so the templates are byte-identical to the copy stibbons shipped
at the move.

Tool pins (`templates/*/tools.versions`, `templates/*/tools.sha256`, and the
ruff/uv `required-version`) are generated from the catalog by
`bin/baseline-pins.sh`. Rendered repos refresh them by re-rendering; see
`core.md` § 4 Pin maintenance.

## Gates

| Script                                 | Checks                                                      |
| -------------------------------------- | ----------------------------------------------------------- |
| `tests/baseline/validate-slices.sh`    | Slices conform to the contract and name a test selector; config fences match templates |
| `tests/baseline/rust-slice.test.sh`    | The Rust slice's pins, hook guards and CI jobs agree with each other |
| `tests/baseline/typescript-slice.test.sh` | The same for the TypeScript/JS slice, and Biome leaves JSON to dprint |
| `tests/baseline/go-slice.test.sh`      | The same for the Go slice, and its lint config and recipes |
| `tests/baseline/ruby-slice.test.sh`    | The same for the Ruby slice, and its Ruby and rubocop pins equal the catalog's |
| `tests/baseline/swift-slice.test.sh`   | The same for the Swift slice, and its configs, recipes and test selector |
| `tests/baseline/validate-templates.sh` | Manifest, fence parity, render behavior, rendered-repo hooks |
| `tests/baseline/whole-tree-recipes.test.sh` | A recipe with no arguments checks every tracked file that exists, whatever its name |
| `tests/baseline/render-parity.test.sh` | Every slice × CI render equals its golden (`--update` regenerates) |
| `tests/baseline/validate-platform.sh`  | `platform/` parses; GitHub requires the CI template's `merge-gate`; labels |
| `tests/baseline/validate-platform-mutations.test.sh` | Each single break of the spec or CI template fails `validate-platform.sh` |

`tests/baseline/install-tools.sh` installs every pinned tool through the
templates' own installer. CI runs the gates with `BASELINE_REQUIRE_TOOLS=1`,
which turns a missing-tool skip into a failure.
