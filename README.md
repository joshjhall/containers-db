# containers-db

Tool catalog consumed by [`luggage`](https://github.com/joshjhall/containers)
(and, in time, by stibbons and igor) to drive container feature installation.
This repo is **not user-facing**: humans interact with stibbons; stibbons
asks luggage; luggage reads this catalog.

Splitting the catalog out of the main repo means:

- Daily auto-scanner commits (one tool/version per file) don't pollute
  main-repo history.
- Consumers pin a snapshot SHA, so a bad scanner run can't break yesterday's
  builds.
- PRs stay small and reviewable — typically one tool or one version per file.

## Layout

```text
.
├── schema/
│   ├── tool.schema.json       # JSON Schema for tools/<id>/index.json
│   └── version.schema.json    # JSON Schema for tools/<id>/versions/<v>.json
├── fixtures/
│   ├── sample-tool/           # minimal fixture exercising the schemas
│   └── _negative/             # broken fixtures that MUST fail validation
├── tools/                     # populated tool by tool — pilot is rust (#401)
│   └── <id>/
│       ├── index.json
│       ├── versions/<v>.json
│       └── recipes/<name>.json
├── snapshots/                 # frozen catalog snapshots for client pinning (planned)
├── scanner/                   # daily catalog scanner (Rust crate)
├── validator/                 # semantic validator (Rust crate)
├── baseline/                  # repo-baseline spec, slices, templates
└── .github/workflows/
    ├── validate.yml           # ajv-cli + Rust validator on every push/PR
    └── scan.yml               # hourly upstream scan, opens PRs for new versions
```

`tools/`, `snapshots/`, and `recipes/` are scaffolded by the schemas but
populated by follow-up issues (#401 onward).

## Automation

The `scanner/` crate is a daily catalog scanner that walks every tool,
queries upstream sources for new releases, recomputes the activity
block, and opens one PR per tool with new `versions/<v>.json` files.
Failures open a tracking issue instead of a malformed PR.

Per-tool cadence is driven by `activity.scan_cadence_days` so
very-active tools (rust, node) are rechecked daily while quiet ones
are rechecked monthly or longer.

See [`docs/scanner.md`](docs/scanner.md) for the adapter authoring
guide, the activity tier rule table, and local dry-run usage.

[`baseline/`](baseline/README.md) is the single source of truth for the repo
baseline (spec, slice contract, language slices, and the templates `render.sh`
renders); consumers pin a containers-db commit until snapshots land.

See [`docs/baseline/hook-layering.md`](docs/baseline/hook-layering.md) for the
repo-baseline decision that git hooks call `just` recipes and only `just` calls
the tools.

The baseline's tool pins (`tools.versions`, `tools.sha256`, ruff/uv
`required-version`) are generated from the catalog's `tools/<id>/` entries by
`bin/baseline-pins.sh`; see [`docs/baseline/tool-pins.md`](docs/baseline/tool-pins.md).

## Schema versioning

Both schemas declare `schemaVersion: 1` as a const. Every breaking change
bumps the integer **and** cuts a new repo tag (`v0.1.0`, `v0.2.0`, …).
Consumers compare `schemaVersion` on read and refuse to load unknown
versions. Non-breaking additions (new optional fields) keep the version.

## 7-tier activity model

The `activity.score` field on every tool index is one of seven tiers.
Stibbons uses this for recommendation gating:

| Tier          | Meaning                                          | Stibbons behavior |
| ------------- | ------------------------------------------------ | ----------------- |
| `very-active` | multiple releases per quarter, daily commits     | Recommend         |
| `active`      | regular releases, weekly commits                 | Recommend         |
| `maintained`  | occasional releases, security fixes flow         | Recommend         |
| `slow`        | months between releases but still alive          | Warn              |
| `stale`       | over a year without a release                    | Warn              |
| `dormant`     | upstream silent, no clear successor              | Refuse            |
| `abandoned`   | upstream archived or explicitly EOL              | Refuse            |

The cutoff is **`maintained`**: anything `maintained` or better is
recommended; `slow`/`stale` warn; `dormant`/`abandoned` are refused entirely.
Scan cadence decays with activity — very-active tools are rescanned daily,
maintained ones every 30 days, stale ones every 90.

## Three-field support model

Every tool version expresses support across three intentionally separate
fields. Don't conflate them:

| Field                                       | Meaning                          | Example use                       |
| ------------------------------------------- | -------------------------------- | --------------------------------- |
| `support_matrix[]` (claim)                  | "we say this runs here"          | resolver gating                   |
| `tested[]` (evidence)                       | "CI proved it ran here"          | release notes, audit              |
| `available[].last_known_good_for` (fossil)  | "last version we tested here"    | finding compatible old versions   |

The claim/evidence split exists because shipping schedules force claims to
move ahead of CI runs; without separate fields, every claim would either
rot into a lie or block on CI.

## Dependency model

Dependencies in this catalog are **flat references**: every dependency
points at another catalog tool by id. There are no string-typed package
arrays — even OS packages like `gcc` and `ca-certificates` are
first-class catalog entries with `kind: "system_package"`. That gives
the future luggage resolver one shape to walk and one place to attach
activity decay, advisory gating, and remediation menus.

### Two levels of dependency

A version file has two distinct dependency arrays. Both share the
`Dependency` shape (`schema/version.schema.json#/$defs/Dependency`):

| Field                                  | Level   | Meaning                                                                          |
| -------------------------------------- | ------- | -------------------------------------------------------------------------------- |
| `requires[]`                           | version | Compatibility expectations that must hold across **all** install methods         |
| `install_methods[].dependencies[]`     | method  | Physical install chain for **this specific** install method on **this** platform |

Use `requires[]` for facts like "this version of cargo_X needs rust >=
1.8.5" — solver input that captures the diamond case where two install
methods of two different tools both pull in the same dep at conflicting
constraints. Use `install_methods[].dependencies[]` for the actual
prerequisites the platform needs before luggage runs the method's
fetch/extract/invoke steps (typically the system_package entries the
host package manager will install).

Versions of one tool are alternatives, since only one is ever installed.
Two rubocop releases may ask for disjoint Ruby ranges. The validator
rejects the catalog only when no choice of one version per tool satisfies
every `requires[]` edge on a target.

### Language targets

Some tools depend on the language version you select in two ways, and the
catalog answers each from a different place:

| Question                                          | Answered by                                      |
| ------------------------------------------------- | ------------------------------------------------ |
| Given Ruby 4.0.10, which rubocop?                 | `requires[]` on each of the tool's version files |
| And what goes in its `AllCops.TargetRubyVersion`? | `language_target` on the tool's `index.json`     |

```json
"language_target": {
  "tool": "ruby",
  "config": {
    "file": ".rubocop.yml",
    "key": "AllCops.TargetRubyVersion",
    "format": "{major}.{minor}"
  }
}
```

`format` takes `{major}`, `{minor}` and `{version}`, so Ruby 4.0.10 renders
as `4.0`. `containers-common` implements both halves: `newest_compatible`
picks the tool version and `ConfigTarget::render` produces the value.
`validator/tests/language_target.rs` is the worked example.

Every version of a tool with a `language_target` needs a `requires[]` edge
on that language with a version or range. A missing edge would read as
"works with any version", so the validator rejects it. Copy the range from
upstream's own metadata, such as a gemspec's `required_ruby_version`.

### Two `kind` fields, one nesting level apart

The catalog has two unrelated fields named for a "kind". They live in
different files on different objects, so JSON Schema keeps them apart —
but an author editing an entry should know which is which:

| Field                          | File                  | Meaning                                                                  |
| ------------------------------ | --------------------- | ------------------------------------------------------------------------ |
| `kind`                         | `tool.schema.json`    | Coarse category of the tool: `language`, `cli`, `library`, `runtime`, `service`, `system_package` |
| `install_methods[].method_kind`| `version.schema.json` | Install *shape* — which luggage installer implementation runs the method |

`method_kind` is deliberately not called `kind` for exactly that reason.
Its five values are `script-installer` (run a downloaded executable —
rustup-init, nvm), `binary-tarball` (unpack a prebuilt archive),
`package-manager` (defer to the host package manager),
`language-package-manager` (defer to a language's own, such as gem or
pip), and `source-build` (compile from source). luggage does not run the
two package-manager kinds yet; it reports them as not implemented.

`method_kind` carries the dispatch semantics; the sibling `name` is a
human-readable label for logs and error messages only. luggage switches
on `method_kind`, so a new catalog entry using an already-implemented
shape needs no luggage code change.

### `kind: "system_package"` entries

A system_package catalog entry is a tracking record only. It carries:

- `system_package.platforms` — a map of distro id → per-distro package
  name (e.g., `libc_dev` maps `debian: libc6-dev`, `rhel: glibc-devel`).
  luggage looks this up at install time when a Dependency targets the
  entry.
- `activity` — same scoring as any other tool, so a stale or compromised
  system package decays the recommendation tier of everything that
  depends on it.
- `validation_tiers` — typically Tier 1 because distro archives are
  GPG-signed by their respective archive keyrings.

system_packages do **not** carry `default_version` or `available[]` —
the host package manager (apt/apk/yum) owns version selection. The
schema enforces this with a conditional `if/then/else` block on
`tool.schema.json`.

### Constraint is a guard, not a selector

The catalog never **picks** a system_package version. apt does. The
catalog only **refuses** when a known-bad version is in the resolver's
view. That is why exact `version` pins on a Dependency targeting a
`kind: "system_package"` are forbidden — only `version_constraint`
expressions are allowed, and they act as guards (e.g. "refuse if
glibc < 2.31"). This rule cannot be expressed in pure JSON Schema
across files and is enforced by the Rust validator (`validator/`).

Constraint expressions are parsed by `containers-common::version`, the
shared Rust parser/comparator that backs every consumer of the catalog
(stibbons, luggage, and this repo's CI validator). One library, one
grammar — see `validator/` for the CI integration.

### Deliberate handoff to apt

Transitive system dependencies — what depends on glibc, what gets
pulled in by `apt install gcc` — are left to the host package manager.
The catalog tracks the direct edge ("rust depends on libc_dev"); apt
pulls in libstdc++, gcc-runtime, and the rest. We rely on the distro
security feeds (DSA / USN / RHSA) to cover transitive system libs;
wiring those feeds into the resolver's advisory-gating policy is a
separate piece of work, tracked as a follow-up.

### Alternatives are advisory only

A tool's `alternatives[]` array points at related tools (similar
capabilities, partial overlap, succession). The resolver **never
auto-substitutes** — alternatives surface only in remediation menus
and `stibbons info` output. Auto-substitution would silently change
what gets installed, which is the opposite of what a reproducible
catalog is for.

## Snapshot pinning

`snapshots/YYYY-MM-DD.json` (planned) freezes the catalog at a point in
time. Consumers (luggage, stibbons) pin a snapshot SHA in their config so
HEAD changes here can't break their builds. Day-to-day catalog updates are
visible only to consumers that explicitly opt in to floating refs.

## Validate locally

The CI workflow (`.github/workflows/validate.yml`) runs the same commands.
To reproduce locally:

```bash
# Install the pinned ajv toolchain from package-lock.json (same as CI)
npm ci --ignore-scripts

# Compile the schemas (catches schema-internal mistakes)
npx --no-install ajv compile --spec=draft2020 -c ajv-formats \
  -s schema/tool.schema.json
npx --no-install ajv compile --spec=draft2020 -c ajv-formats \
  -s schema/version.schema.json

# Validate fixtures
npx --no-install ajv validate --spec=draft2020 -c ajv-formats \
  -s schema/tool.schema.json -d fixtures/sample-tool/index.json
npx --no-install ajv validate --spec=draft2020 -c ajv-formats \
  -s schema/version.schema.json -d "fixtures/sample-tool/versions/*.json"
```

The schemas declare JSON Schema 2020-12; that dialect is required for
`unevaluatedProperties: false` composition (see issue #402, which layers
per-tier conditional validation onto `install_methods[].verification`).

The reserved placeholder vocabulary for `install_methods[].source_url_template`
and `install_methods[].verification.checksum_url_template` (`{version}`,
`{arch}`, `{os}`, `{os_version}`, `{libc}`, `{rustup_target}`,
`{distro_family}`) is documented inline on the `source_url_template`
description in `schema/version.schema.json`. Resolution is the consumer's
job (luggage); ajv does not enforce the vocabulary.

ajv covers shape; the Rust validator under `validator/` covers the
cross-file rules JSON Schema cannot express (unknown tool references,
pin-on-system_package, platform narrowing, version/constraint parsing,
mutual exclusion, and `requires[]` intersection across the catalog).
Run it with:

```bash
cargo run --release --manifest-path validator/Cargo.toml --bin validate-catalog
```

To re-run rule checks against a single file (the form CI uses for
negative fixtures):

```bash
cargo run --release --manifest-path validator/Cargo.toml \
  --bin validate-catalog -- --only fixtures/_negative/dep-pin-on-system-package.json
```

## Related

- Design notes:
  [`luggage-tooldb-design.md`](https://github.com/joshjhall/containers/blob/main/.claude/memory/luggage-tooldb-design.md)
  in the parent repo.
- Foundational issue: joshjhall/containers#400.
- Pilot dataset (rust): joshjhall/containers#401.
- Tier-conditional verification spec: joshjhall/containers#402.
- Luggage crate (consumer): joshjhall/containers#403.
- Daily scanner: joshjhall/containers#406.

## License

Dual-licensed under either of:

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE) or
  <https://www.apache.org/licenses/LICENSE-2.0>)
- MIT license ([LICENSE-MIT](LICENSE-MIT) or
  <https://opensource.org/licenses/MIT>)

at your option. This is the standard dual-license used across the Rust
ecosystem.

### Contribution

Unless you explicitly state otherwise, any contribution intentionally
submitted for inclusion in the work by you, as defined in the Apache-2.0
license, shall be dual licensed as above, without any additional terms or
conditions.
