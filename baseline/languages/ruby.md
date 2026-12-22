# Repo Baseline — Ruby Slice

Language slice for Ruby. Conforms to `../slice-contract.md`; adds to
`../core.md`, never relaxes it. It covers a scripts repo (`bin/*.rb` plus
`lib/`) and a plain library. A gem changes a few files; see `## Config files`.

**Provisional.** No repo uses this slice yet. Its config, recipes and commands
were run in a throwaway project on Ruby 4.0.10, which shows that they work
together, not that they suit a real codebase. `## Open decisions` says what
removes this label.

No Ruby templates exist yet, so the `just` recipes are written out here under
`## Hook entries`.

## Tools & versions

| Tool          | Purpose                          | Pinned version | Single source / accessor                              | Class    |
| ------------- | -------------------------------- | -------------- | ----------------------------------------------------- | -------- |
| ruby          | runtime                          | 4.0.10         | `.ruby-version` / read by the `Gemfile` and version managers | required |
| bundler       | installs and runs the gems below | 4.0.20         | `Gemfile.lock` `BUNDLED WITH` / read by bundler itself | required |
| rubocop       | lint + format (auto-fix)         | 1.93.0         | `Gemfile` / `bundle exec rubocop -V`                  | required |
| minitest      | test framework                   | 6.1.0          | `Gemfile` / `bundle info minitest`                    | required |
| bundler-audit | known vulnerabilities in gems    | 0.9.3          | `Gemfile` / `bundle info bundler-audit`               | required |

**Pins live in the `Gemfile`, not in `tools.versions`.** Each tool above is a
gem, so Bundler already does what `core.md` § 4 asks for. The `Gemfile` pins each
tool exactly, and `Gemfile.lock` pins the gems they depend on, with a sha256 for
each. `bundle exec` fails when the installed gems, or the running Ruby, do not
match.

**Every tool is required, so no hook has a skip guard** (`core.md` § 1). One
`bundle install` installs all of them, and without it the code cannot run
either.

**rubocop, not standardrb.** standard is a fixed rule set on top of rubocop, and
each release accepts only one rubocop minor: standard 1.57.0 needs rubocop
`~> 1.91.0`, so it cannot run the version pinned above. The catalog also records
which rubocop setting follows the Ruby version (`language_target` in
`tools/rubocop/index.json`).

## Config files

`.ruby-version` — required.

```text
4.0.10
```

`Gemfile` — required.

```ruby
# frozen_string_literal: true

source 'https://rubygems.org'

ruby file: '.ruby-version'

# per-repo: the gems the code itself needs.

group :development, :test do
  gem 'bundler-audit', '0.9.3', require: false
  gem 'minitest', '6.1.0'
  gem 'rubocop', '1.93.0', require: false
end
```

`Gemfile.lock` — required, committed, and written by `bundle lock`, never by
hand. Bundler 4 adds the `CHECKSUMS` section by default; keep it. For a lockfile
from an older Bundler, run `bundle lock --add-checksums`.

`.rubocop.yml` — required.

```yaml
# Keep rubocop's default exclusions (vendor/, node_modules/, tmp/). Without
# this, any Exclude list below replaces them.
inherit_mode:
  merge:
    - Exclude

AllCops:
  # per-repo: the major.minor of .ruby-version. In a gem, delete this line.
  TargetRubyVersion: 4.0
  # rubocop is pinned exactly, so new cops arrive only with a version bump.
  NewCops: enable
  SuggestExtensions: false
  # per-repo: generated Ruby files. Never exclude bin/: it holds real code.
  Exclude: []
```

The rules are rubocop's defaults. A repo changes one only with a reason in a
comment beside it.

`tests/run.sh` — required: the single entry point (`core.md` § 6).

```bash
#!/usr/bin/env bash
# Single test entry point: the pre-push hook and CI both call this.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

bundle exec minitest "$@"
```

This is the single-slice runner. It has no `77` skip: Ruby and its gems are
required, so a missing one is a failure. In a repo with several slices, the
`bundle exec` line becomes one stage of the composed runner.

**Gem variant.** The gemspec's `required_ruby_version` is the oldest Ruby the
gem supports, while `.ruby-version` is the one contributors run. Add `gemspec`
to the `Gemfile`, and delete `TargetRubyVersion`: rubocop then reads the gemspec,
so it does not suggest syntax the oldest Ruby lacks. If the two versions differ,
add a CI job that runs the tests on the oldest one.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    rubocop:
      glob:
        - "*.rb"
        - "*.rake"
        - "*.gemspec"
        - "Gemfile"
        - "Rakefile"
        - "config.ru"
      run: just fmt-rb {staged_files} && just lint-rb {staged_files}
      stage_fixed: true
```

`lefthook.yml` — pre-push:

```yaml
pre-push:
  commands:
    rubocop:
      glob: "*"
      run: just lint-rb-tree

    bundler-audit:
      glob:
        - "Gemfile"
        - "Gemfile.lock"
        - ".bundler-audit.yml"
      run: just audit-rb

    tests:
      glob: "*"
      run: just test
```

`justfile` — the slice's recipes, added to core's justfile (which sets
`positional-arguments` and defines `test` as `bash tests/run.sh`):

```just
# Fix the layout of Ruby files in place. No arguments: every tracked Ruby file.
fmt-rb *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.rb' '*.rake' '*.gemspec' 'Gemfile' 'Rakefile' 'config.ru' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || bundle exec rubocop --force-exclusion --fix-layout -- "$@"

# Lint Ruby files. No arguments: every tracked Ruby file.
lint-rb *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.rb' '*.rake' '*.gemspec' 'Gemfile' 'Rakefile' 'config.ru' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || bundle exec rubocop --force-exclusion -- "$@"

# Lint the whole tree, layout included. rubocop finds the files itself, so this
# also covers Ruby scripts that have no .rb extension.
lint-rb-tree:
    bundle exec rubocop

# Check Gemfile.lock against the current advisory database.
audit-rb:
    bundle exec bundle-audit check --update
```

Core's `lint` recipe also runs `just lint-rb-tree`.

- **Pre-commit is one hook, not two.** Core runs the hooks of a stage in
  parallel, so a separate lint hook could read a file before the formatter fixed
  it. `fmt-rb` applies only layout fixes. Other corrections can change what the
  code does, so the contributor applies them with `bundle exec rubocop -a`.
- **`--force-exclusion` is needed.** rubocop ignores its own `Exclude` list for
  a file named on the command line, which is how the hook passes them.
- **An extensionless script is linted at pre-push and in CI, not at
  pre-commit.** The hook's glob cannot see its `#!` line. Name scripts
  `bin/<name>.rb` to lint them at both stages.
- **`audit-rb` needs the network and git**, because it updates its advisory
  database first. It therefore runs only when the gems or its own config change.
  To accept an advisory, list it under `ignore:` in `.bundler-audit.yml`, with
  the reason in a comment.

## CI job

These are the **single-slice** jobs. They slot into core's `lint`, `test` and
`security` stages, and call the recipes the hooks call. On GitHub, add every job
you use to `merge-gate`'s `needs:`.

A repo rendered from `templates/` already has core's own `lint` and `test` jobs,
and those reach Ruby through `just lint` and `just test`. There, add only
`ruby-security`, and give core's two jobs Ruby and the gems:

- **GitHub:** add the `ruby/setup-ruby` step before the `just` step.
- **GitLab:** set each job's `image:` to the one `ruby-lint` uses, and put the
  `bundle install` line first in its `script:`.

GitHub Actions — `lint`, `test` and `security` stages:

```yaml
ruby-lint:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - uses: ruby/setup-ruby@<40-char-sha> # vX.Y.Z
      with:
        bundler-cache: true
    - run: just lint-rb-tree

ruby-test:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - uses: ruby/setup-ruby@<40-char-sha> # vX.Y.Z
      with:
        bundler-cache: true
    - run: just test

ruby-security:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - uses: ruby/setup-ruby@<40-char-sha> # vX.Y.Z
      with:
        bundler-cache: true
    - run: just audit-rb
```

`setup-ruby` reads `.ruby-version`, so no job repeats the Ruby version. With
`bundler-cache: true` it also runs `bundle install`, and fails when
`Gemfile.lock` does not match the `Gemfile`.

GitLab CI — `lint`, `test` and `security` stages:

```yaml
ruby-lint:
  stage: lint
  image: ruby:4.0.10-trixie # pinned tag, never :latest
  script:
    - BUNDLE_FROZEN=true bundle install
    - just lint-rb-tree

ruby-test:
  stage: test
  image: ruby:4.0.10-trixie
  script:
    - BUNDLE_FROZEN=true bundle install
    - just test

ruby-security:
  stage: security
  image: ruby:4.0.10-trixie
  script:
    - BUNDLE_FROZEN=true bundle install
    - just audit-rb
```

- The GitLab jobs inherit core's `default: before_script`, which runs
  `bin/install-tools.sh` and so provides `just`.
- `BUNDLE_FROZEN` makes the install fail when `Gemfile.lock` is out of date,
  instead of quietly resolving new versions.
- Do not use the `-slim` image. It has no git, which `audit-rb` needs, and no
  compiler, which gems with C extensions need.
- The image tag is a second copy of the Ruby pin. Bump it with `.ruby-version`.
  Bundler catches a mismatch: the `Gemfile` reads `.ruby-version`, so
  `bundle install` fails on any other Ruby. containers-db's
  `tests/baseline/ruby-slice.test.sh` compares only the copies in this document.
- An advisory can appear without any change to the repo, and none of these jobs
  runs on a schedule. Add one. On GitHub, put the `ruby-security` steps in a
  second workflow with an `on: schedule` cron trigger, and give it the same
  top-level `permissions: contents: read` as the main one (`core.md` § 3). On
  GitLab, create a pipeline schedule in the project's settings.
- On GitHub, add a `bundler` entry to `.github/dependabot.yml` (`core.md` § 8). It
  does not update `.ruby-version`, and Dependabot has no ecosystem that does. Bump
  that file by hand, at least for every Ruby security release.
- On GitLab, core's `renovate.json` needs no addition: Renovate finds the `Gemfile`,
  `.ruby-version` and the image tags in `.gitlab-ci.yml` by itself. It normally
  updates the last two in one merge request.
- After any change to `.ruby-version`, run `bundle lock` with the new Ruby and commit
  `Gemfile.lock`, which records the Ruby version. Until then the frozen install
  fails. Renovate does not do this for you, so add it to its merge request.

## Test framework & runner

[minitest](https://github.com/minitest/minitest), run as `bundle exec minitest`
**from** the single entry point `tests/run.sh` (`core.md` § 6), never as a second
CI job or hook beside it. Ruby ships with it, its tests are ordinary classes and
methods, and its command takes test files as arguments, which the selector
needs. The command puts `lib/` and `test/` on the load path.

Tests are `test/<path>_test.rb`, mirroring `lib/<path>.rb`, with shared setup in
`test/test_helper.rb`. The test for `bin/<name>.rb` is `test/bin/<name>_test.rb`.
The `tests/` directory holds only the entry point.

minitest exits 0 when it finds no tests, so an empty `test/` passes. Check the
`runs` count when you set a repo up.

**Selector.** The selector passes the chosen test files to `tests/run.sh`. This
mapping is provisional, like the slice, and no script implements it yet; until
one does, `tests/run.sh` runs the full suite, which is always allowed.

| Changed path | Tests selected |
| ------------ | -------------- |
| `lib/<dir>/<path>.rb` | `test/<dir>/<path>_test.rb` |
| `bin/<name>.rb` | `test/bin/<name>_test.rb` |
| `test/**/*_test.rb` | itself |
| `lib/<name>.rb` (top level: usually loads the rest of the library) | **full suite** |
| `Gemfile`, `Gemfile.lock`, `.ruby-version`, `*.gemspec`, `Rakefile`, `test/test_helper.rb` and any other support file under `test/`, `tests/run.sh`, CI and hook config | **full suite** |
| a deleted path, a path whose test file does not exist, or any path not listed above | **full suite** |

The mapping misses the tests of every *other* file that uses the changed one. No
text match finds those reliably, because Ruby code can use a constant without a
`require` that names its file. The full run after merge covers them
(`test-tiers.md` § The selector contract).

The selector must check that a mapped test file exists, and print the full-suite
fallback when it does not. minitest will not report the mistake: given a path
that does not exist, it runs the whole suite and says nothing about it.

In a repo that uses rspec, the same table applies with `spec/<path>_spec.rb` for
the tests, and `.rspec` and `spec/spec_helper.rb` join the full-suite row.

## Size-budget override

none — Ruby uses the default budget in `check-decomposition/thresholds.yml`
(there is no Ruby key under `per_language`).

## Open decisions

- **Validating the slice.** It stays provisional until a real Ruby repo runs
  these hooks and both CI stages green, and any change that repo needed is made
  here. Owner: the repo-baseline epic (#557).
- **rspec.** A new repo uses minitest. Whether an existing rspec repo conforms as
  it is, or this slice needs a full rspec variant with its own config, waits for
  a repo that has one. Owner: the repo-baseline epic (#557).
- **Where the pins come from.** Baseline pins derive from the catalog, but
  `bin/baseline-pins.sh` (#623) does not write this slice. The Ruby and rubocop
  pins equal the catalog's `default_version` today, and
  `tests/baseline/ruby-slice.test.sh` fails when they stop doing so. minitest and
  bundler-audit have no catalog entry, so they are set by hand. Owner: the
  repo-baseline epic (#557).
- **rubocop extensions.** rubocop-minitest, rubocop-performance and
  rubocop-rails add rules for specific code. None is included, because no repo
  has shown which rules earn their place. Owner: the repo-baseline epic (#557).

## Differences from containers

containers installs Ruby tools into its image and ships starter templates
(`lib/features/ruby-dev.sh` and `lib/features/templates/ruby/config/`, read at
commit `ece35a1a`). This slice does not copy them:

| Area                | containers                                  | This slice                  | Why |
| ------------------- | ------------------------------------------- | --------------------------- | --- |
| Tool versions       | newest gem at image build                   | exact, in the `Gemfile`     | `core.md` § 4: exact pins |
| `TargetRubyVersion` | 3.0, with Ruby 4.0.10 installed             | follows `.ruby-version`     | joshjhall/containers#2039 |
| rubocop `Exclude`   | `bin/`, `config/`, `db/`, `script/`, `vendor/` | rubocop's defaults       | the first four hold real code; exclude generated files by name |
| Relaxed cops        | `Style/Documentation` off; `Metrics` limits raised | rubocop's defaults   | a repo relaxes a rule when it has a reason |
| Test framework      | both; only rspec has a config template      | minitest                    | one default; see `## Test framework & runner` |
| Other tools         | reek, brakeman, yard, solargraph and others | omitted                     | not part of the baseline; brakeman is for Rails apps |
