# Repo Baseline — TypeScript/JS Slice

Language slice for TypeScript and JavaScript. Conforms to
`../slice-contract.md`; adds to `../core.md`, never relaxes it. It is written
for one npm package at the repo root, in TypeScript that Node runs directly. A
plain-JavaScript repo uses the same slice without type checking: see
`## Plain-JavaScript repos`.

The style values come from joshjhall/containers' Node templates at commit
`ece35a1a`. `## Differences from containers` lists where the slice departs from
them. No TypeScript templates exist yet, so the `just` recipes are written out
here under `## Hook entries`.

## Tools & versions

| Tool        | Purpose                           | Pinned version | Single source / accessor                              | Class    |
| ----------- | --------------------------------- | -------------- | ----------------------------------------------------- | -------- |
| node        | runtime; brings npm               | 26.13.1        | `.node-version` / read by `setup-node` and version managers | required |
| node floor  | oldest Node the code supports     | 26 (floor)     | `package.json` `engines.node`                         | required |
| biome       | lint, format, import order        | 2.6.11         | `package.json` `devDependencies` / `npm ci`           | required |
| typescript  | type check (`tsc --noEmit`)       | 7.1.2          | `package.json` `devDependencies` / `npm ci`           | required |
| @types/node | Node's types, for the type check  | 26.6.12        | `package.json` `devDependencies` / `npm ci`           | required |
| vitest      | test framework                    | 5.1.2          | `package.json` `devDependencies` / `npm ci`           | required |

- **Why Biome, not ESLint and Prettier.** It is one tool with one config, and
  the one containers pins. ESLint would also hold TypeScript back:
  `typescript-eslint` 8.77.0 accepts only `typescript` below 6.1.0.
- **Why npm.** It comes with the pinned Node, so it needs no pin of its own.
- **npm tools are pinned by `package.json` and `package-lock.json`,** not by the
  catalog. The lockfile holds a hash of every package, and `npm ci` checks it.
  Write exact versions, never `^` or `~`. Dependabot, or Renovate on GitLab,
  updates both files together.
- **Nothing is skip-guarded.** Node is the build toolchain (`core.md` § 1), and
  `npm ci` installs everything else. The recipes call
  `node_modules/.bin/<tool>`, so they never pick up a global copy, and they fail
  when `npm ci` has not been run.

## Config files

`.node-version` — required.

```text
26.13.1
```

`.npmrc` — required.

```ini
# Fail, not warn, when Node is older than package.json's engines.node.
engine-strict=true
# npm install writes 1.2.3, not ^1.2.3.
save-exact=true
# Never run a package's install scripts.
ignore-scripts=true
```

An install script runs arbitrary code on every machine that runs `npm ci`, and
none of the tools above needs one. If a dependency does, run
`npm rebuild --ignore-scripts=false <package>` after `npm ci`. The setting also
turns off `pre` and `post` scripts in `package.json`; recipes do that job here.

`package.json` — required. Per repo: `name`, `version`, `private`, and
`engines.node`, the oldest Node the code supports.

```json
{
  "name": "example",
  "version": "0.0.0",
  "private": true,
  "type": "module",
  "devDependencies": {
    "@biomejs/biome": "2.6.11",
    "@types/node": "26.6.12",
    "typescript": "7.1.2",
    "vitest": "5.1.2"
  },
  "engines": {
    "node": ">=26"
  }
}
```

`package-lock.json` — required, and committed. `npm install` writes it; `npm ci`
fails when it is missing or disagrees with `package.json`. Core's large-file
hook refuses a lockfile over 1 MB, so a repo that reaches that size excludes it
from that hook.

`biome.json` — required.

```json
{
  "$schema": "./node_modules/@biomejs/biome/configuration_schema.json",
  "vcs": {
    "enabled": true,
    "clientKind": "git",
    "useIgnoreFile": true
  },
  "files": {
    "includes": ["**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}"]
  },
  "formatter": {
    "indentStyle": "space",
    "indentWidth": 2,
    "lineWidth": 100
  },
  "javascript": {
    "formatter": {
      "quoteStyle": "single"
    }
  }
}
```

`files.includes` keeps Biome off JSON, which it would otherwise format too.
Core's dprint owns JSON, `biome.json` and `package.json` included, so no file
has two formatters. The lint rules are Biome's recommended set.

`tsconfig.json` — required.

```json
{
  "compilerOptions": {
    "target": "es2024",
    // per-repo: add "dom" for browser code.
    "lib": ["es2024"],
    "module": "nodenext",
    "types": ["node"],
    "strict": true,
    "verbatimModuleSyntax": true,
    "erasableSyntaxOnly": true,
    "allowImportingTsExtensions": true,
    "skipLibCheck": true,
    "noEmit": true
  },
  // per-repo: every directory that holds TypeScript.
  "include": ["src", "tests"]
}
```

Node runs `.ts` files by removing the types. `erasableSyntaxOnly` rejects the
syntax that this cannot handle, such as `enum`, and
`allowImportingTsExtensions` allows the `./add.ts` import paths it needs. A repo
that publishes compiled JavaScript adds a second config for its build; this one
only checks.

`.gitignore` — required: these lines, added to core's. Biome reads this file, so
it skips the same paths.

```text
node_modules/
coverage/
dist/
```

`.github/dependabot.yml` — required on GitHub: this entry, added to core's
`updates:` list (`core.md` § 8). Dependabot updates only what the file lists, so
without it the npm pins go stale.

```yaml
- package-ecosystem: npm
  directory: /
  schedule:
    interval: weekly
  groups:
    npm:
      patterns:
        - "*"
```

The entry does not update `.node-version`, and Dependabot has no ecosystem that
does. On GitHub, bump it by hand, at least for every Node security release:
`npm audit` does not report Node's own advisories.

On GitLab, core's `renovate.json` needs no addition: Renovate finds
`package.json`, `.node-version` and the image tags in `.gitlab-ci.yml` by itself.
It normally updates the last two in one merge request.

`tests/run.sh` — required: the single entry point (`core.md` § 6).

```bash
#!/usr/bin/env bash
# Single test entry point: the pre-push hook and CI both call this.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

node_modules/.bin/vitest run "$@"
```

This is the single-slice runner. It has no `77` skip: Vitest is required, so a
missing one is a failure. In a repo with several slices, the `vitest` line
becomes one stage of the composed runner.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    biome:
      glob: "*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}"
      run: just fmt-js {staged_files} && just lint-js {staged_files}
      stage_fixed: true
```

`lefthook.yml` — pre-push:

```yaml
pre-push:
  commands:
    biome:
      glob: "*"
      run: just js-check

    types:
      glob: "*"
      run: just lint-types

    tests:
      glob: "*"
      run: just test
```

`justfile` — the slice's recipes, added to core's justfile (which sets
`positional-arguments` and defines `test` as `bash tests/run.sh`):

```just
# Format JS and TS in place and sort imports. No arguments: every tracked file.
fmt-js *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.js' '*.jsx' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.mts' '*.cts' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || node_modules/.bin/biome check --write --linter-enabled=false --no-errors-on-unmatched -- "$@"

# Lint JS and TS. Warnings fail. No arguments: every tracked file.
lint-js *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.js' '*.jsx' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.mts' '*.cts' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || node_modules/.bin/biome lint --error-on-warnings --no-errors-on-unmatched -- "$@"

# Check formatting, import order and lint over the whole tree, without writing.
js-check:
    node_modules/.bin/biome check --error-on-warnings

# Type-check the whole project.
lint-types:
    node_modules/.bin/tsc --noEmit -p tsconfig.json

# Audit dependencies for known vulnerabilities. Needs the npm registry.
audit-js:
    npm audit --audit-level=high
```

Core's `lint` recipe also runs `just js-check` and `just lint-types`.

- **One pre-commit hook, not two.** Core runs pre-commit hooks in parallel, so a
  separate lint hook could read a file while the formatter rewrites it.
- **`--no-errors-on-unmatched` is only on the recipes that take files.** A
  commit may stage only files that Biome ignores, and that must not fail.
  `js-check` leaves it out, so a config that matches nothing fails.
- **The pre-push globs are everything.** A test can read any file in the repo,
  and a config, a lockfile or an imported JSON file can change the other two
  results. Those two take well under a second on a small project.
- **`tsc` is not a pre-commit hook,** because it checks the whole project, not
  the staged files.
- **`audit-js` runs only in CI.** It needs the registry, so in a hook it would
  block every offline push. `npm audit` has no list of accepted advisories; the
  level is the only setting to tune.

## CI job

These are the **single-slice** jobs. They slot into core's `lint`, `test` and
`security` stages, and call the recipes the hooks call. On GitHub, add every job
you use to `merge-gate`'s `needs:`.

A repo rendered from `templates/` already has core's own `lint` and `test` jobs,
and those reach Biome, `tsc` and Vitest through `just lint` and `just test`.
There, add only `ts-security`, and give core's two jobs Node:

- **GitHub:** add the `setup-node` step and `- run: npm ci` before the `just`
  step.
- **GitLab:** set each job's `image:` to the one `ts-lint` uses, and put
  `npm ci` first in its `script:`.

`bin/install-tools.sh` is core's installer and provides `just`.

GitHub Actions — `lint`, `test` and `security` stages:

```yaml
ts-lint:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - uses: actions/setup-node@<40-char-sha> # vX.Y.Z
      with:
        node-version-file: .node-version
    - run: bash bin/install-tools.sh
    - run: npm ci
    - run: just js-check
    - run: just lint-types

ts-test:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - uses: actions/setup-node@<40-char-sha> # vX.Y.Z
      with:
        node-version-file: .node-version
    - run: bash bin/install-tools.sh
    - run: npm ci
    - run: just test

ts-security:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - uses: actions/setup-node@<40-char-sha> # vX.Y.Z
      with:
        node-version-file: .node-version
    - run: bash bin/install-tools.sh
    - run: just audit-js
```

GitLab CI — `lint`, `test` and `security` stages:

```yaml
ts-lint:
  stage: lint
  image: node:26.13.1-trixie-slim # pinned tag, never :latest
  script:
    - npm ci
    - just js-check
    - just lint-types

ts-test:
  stage: test
  image: node:26.13.1-trixie-slim
  script:
    - npm ci
    - just test

ts-security:
  stage: security
  image: node:26.13.1-trixie-slim
  script:
    - just audit-js
```

- The GitLab jobs inherit core's `default: before_script`, which must install
  `git`, `curl`, `ca-certificates`, `unzip` and `xz-utils` before it runs
  `bin/install-tools.sh`: the `-slim` image has none of them. The rendered
  `.gitlab-ci.yml` does this with `apt-get`, so do not use `-alpine`.
- The image tag is a second copy of the Node pin. Bump it with `.node-version`.
  Nothing in your repo compares the two, so check that they match in every
  change to either, Renovate's included. containers-db's
  `tests/baseline/typescript-slice.test.sh` compares only the copies in this
  document.
- `npm audit` reads the lockfile, so `ts-security` does not install packages.
- An advisory can appear without any change to the repo, and none of these jobs
  runs on a schedule. To catch one early, also run `ts-security` from a
  scheduled workflow or pipeline.

## Test framework & runner

[Vitest](https://vitest.dev/), run as `node_modules/.bin/vitest run` **from** the
single entry point `tests/run.sh` (`core.md` § 6), never as a second CI job or
hook beside it. Tests are `tests/**/*.test.ts`, or `*.test.ts` beside the code.
Vitest finds both with no config file, and fails when it finds no test at all.
It does not check types; `just lint-types` does, for the tests too.

Vitest rather than Node's built-in `node:test`, because `vitest related` selects
tests by following imports. With `node:test`, the selector below would need a
mapping of its own.

**Selector.** `vitest related` finds the tests that import a changed file,
directly or through other files. So the mapping is derived from the code, and a
changed module also selects the tests of the modules that depend on it.

| Changed path | Tests selected |
| ------------ | -------------- |
| a JS or TS source file, or a helper that tests import | every test that imports it, directly or not |
| a test file | itself |
| `package.json`, `package-lock.json`, `.npmrc`, `.node-version`, `tsconfig*.json`, `vitest.config.*`, `vite.config.*`, Vitest setup files, `tests/run.sh`, the selector, CI and hook config | **full suite** |
| a source file that no test imports | **full suite** |
| a deleted path, or any path not listed above | **full suite** |

The selector must check each changed file by itself:

```bash
node_modules/.bin/vitest related --run --passWithNoTests=false src/add.ts
```

Without `--passWithNoTests=false`, `vitest related` exits 0 when the file is
deleted or no test imports it, which looks like a pass. The flag does not help
when several files are passed together: a file with no test goes unnoticed if
another one has tests. A failed run can mean a failing test or no test; the
selector may run the full suite in both cases.

Imports do not show three kinds of dependency: a file that a test reads from
disk, an import whose path is computed at run time, and a script that a test
starts as a separate process. If another test imports the changed file, the
selector misses these; the full run after merge covers them. The `tests/run.sh`
above has no selector and runs the full suite, which is always allowed.

## Size-budget override

none — TypeScript and JavaScript use the default budget in
`check-decomposition/thresholds.yml`, which has no key for either under
`per_language`.

## Open decisions

- **Where the Node pin comes from.** It equals `tools/node/index.json`'s
  `default_version` today, but is copied by hand: `bin/baseline-pins.sh` (#623)
  does not write this slice. Owner: the repo-baseline epic (#557).
- **A size budget for TypeScript.** Rust, Go and Swift have a stricter budget
  than the default. Whether TypeScript should too is a change to librarian's
  `thresholds.yml`. Owner: the repo-baseline epic (#557).

## Plain-JavaScript repos

A repo with no TypeScript leaves out type checking, and keeps the rest:

- `tsconfig.json`, and `typescript` and `@types/node` in `package.json`;
- the `lint-types` recipe, and the line that calls it in core's `lint`;
- the pre-push `types` hook, and the `just lint-types` line in both CI jobs.

Its tests are `*.test.js`. A JavaScript repo that wants its JSDoc types checked
keeps all of this instead, and sets `allowJs` and `checkJs` in `tsconfig.json`.

## Differences from containers

containers has no JavaScript project of its own. This compares the slice with
the tools its image installs and the templates in
`lib/features/templates/node/config/`.

| Area          | containers at `ece35a1a`                        | This slice                   | Why |
| ------------- | ----------------------------------------------- | ---------------------------- | --- |
| Lint and format | Biome pinned; eslint, prettier and standard unpinned | Biome only              | see `## Tools & versions` |
| ESLint config | `.eslintrc.js`                                  | none                         | ESLint 10 no longer reads that format |
| Format style  | `.prettierrc`: single quotes, width 100, semicolons, trailing commas | the same, in `biome.json` | the last two are Biome's defaults |
| Tests         | jest template; jest, mocha and vitest unpinned  | Vitest, pinned               | see `## Test framework & runner` |
| Tool versions | installed globally, without versions            | `package.json` and lockfile  | `core.md` § 4: exact pins |
| `tsconfig.json` | compiles `src` to CommonJS in `dist`; leaves out tests | checks only, ES modules, tests included | Node runs the source, and tests need type checks too |
