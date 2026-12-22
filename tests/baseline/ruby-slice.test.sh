#!/usr/bin/env bash
# Gate: baseline/languages/ruby.md agrees with itself and the catalog (#687).
#
# The Ruby slice has no templates to be compared with, so nothing else would
# notice one of its copies of a version drifting. This checks that:
#
#   - the Ruby, rubocop, minitest and bundler-audit versions agree across the
#     tools table, the config blocks and the CI images (prose is not checked),
#     and Ruby and rubocop equal the catalog's defaults;
#   - .rubocop.yml keeps rubocop's default exclusions and excludes nothing else;
#   - the hooks are exactly the expected ones, with no skip guard;
#   - the recipes and tests/run.sh call bundle with the right arguments;
#   - both CI platforms run exactly the expected commands, with nothing allowed
#     to fail or be skipped;
#   - the hooks and recipes pass hook-just-gate.sh when added to a rendered
#     justfile.
#
# Each check is a function that prints one line per problem. The fixtures break
# a scratch copy of the slice in one place and assert that the problem is named.
#
# Needs yq (mikefarah v4) and just. It does not run Ruby.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SLICE="$REPO_ROOT/baseline/languages/ruby.md"
TOOLS_DIR="$REPO_ROOT/tools"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
# shellcheck source=tests/baseline/lib/slice-parsers.sh
source "$SCRIPT_DIR/lib/slice-parsers.sh"

test_suite "Ruby slice self-consistency"

WORKDIR="$(command mktemp -d)"
trap 'command rm -rf "$WORKDIR"' EXIT
"$REPO_ROOT/baseline/templates/render.sh" --slices shell --ci github --out "$WORKDIR/render" >/dev/null

have_tools() {
    local t
    for t in yq just; do
        command -v "$t" >/dev/null 2>&1 || {
            skip_test "$t not installed"
            return 1
        }
    done
}

# gem_pin <gem> <slice-file> — the exact version the Gemfile block gives <gem>.
gem_pin() {
    fence_after_label Gemfile "$2" | command sed -n "s/^ *gem '$1', '\([0-9][0-9.]*\)'.*\$/\1/p"
}

pin_problems() {
    local slice="$1" ruby gem job image images
    ruby="$(fence_after_label .ruby-version "$slice")"
    [[ "$ruby" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf '.ruby-version is not an exact version: "%s"\n' "$ruby"
    same "ruby table row" "$ruby" "$(table_pin ruby "$slice")"
    same "TargetRubyVersion" "${ruby%.*}" \
        "$(fence_after_label .rubocop.yml "$slice" | yq '.AllCops.TargetRubyVersion')"
    same "ruby catalog default" "$(yq -r .default_version "$TOOLS_DIR/ruby/index.json")" "$ruby"
    fence_after_label Gemfile "$slice" | command grep -qxF "ruby file: '.ruby-version'" ||
        command printf 'the Gemfile does not read .ruby-version\n'
    for gem in rubocop minitest bundler-audit; do
        same "$gem table row" "$(gem_pin "$gem" "$slice")" "$(table_pin "$gem" "$slice")"
    done
    same "rubocop catalog default" "$(yq -r .default_version "$TOOLS_DIR/rubocop/index.json")" \
        "$(gem_pin rubocop "$slice")"
    images="$(slice_ci_images "$slice")"
    [ "$(command printf '%s\n' "$images" | command grep -c .)" -eq 3 ] ||
        command printf 'want 3 GitLab images, got: %s\n' "$images"
    while read -r job image; do
        same "$job image" "ruby:$ruby-trixie" "$image"
    done <<<"$images"
}

# config_problems <slice-file> — .rubocop.yml whole, minus the version that
# pin_problems compares.
config_problems() {
    differs .rubocop.yml \
        '{"inherit_mode":{"merge":["Exclude"]},"AllCops":{"NewCops":"enable","SuggestExtensions":false,"Exclude":[]}}' \
        "$(fence_after_label .rubocop.yml "$1" | yq -o json -I 0 'del(.AllCops.TargetRubyVersion)')"
}

# hook_problems <slice-file> — compares every hook whole, so a key or a glob
# that is added, dropped or changed is a problem.
hook_problems() {
    local hooks="$WORKDIR/hooks.yml" want got
    section_yaml "Hook entries" 0 "$1" >"$hooks"
    want="$(
        command cat <<'EOT'
pre-commit keys: commands
pre-push keys: commands
pre-commit.rubocop {"glob":["*.rb","*.rake","*.gemspec","Gemfile","Rakefile","config.ru"],"run":"just fmt-rb {staged_files} && just lint-rb {staged_files}","stage_fixed":true}
pre-push.rubocop {"glob":"*","run":"just lint-rb-tree"}
pre-push.bundler-audit {"glob":["Gemfile","Gemfile.lock",".bundler-audit.yml"],"run":"just audit-rb"}
pre-push.tests {"glob":"*","run":"just test"}
EOT
    )"
    got="$(
        yq -r 'to_entries[] | .key + " keys: " + (.value | keys | join(" "))' "$hooks"
        yq -r 'to_entries[] | .key as $s | .value.commands | to_entries[]
          | $s + "." + .key + " " + (.value | to_json(0))' "$hooks"
    )"
    differs hook "$want" "$got"
}

# ci_problems <slice-file> — compares every job whole. pin_problems checks the
# image tags, so they are left out here.
ci_problems() {
    local want job recipe setup
    setup='{"uses":"actions/checkout@<40-char-sha>"},{"run":"bash bin/install-tools.sh"},{"uses":"ruby/setup-ruby@<40-char-sha>","with":{"bundler-cache":true}}'
    want=""
    for job in lint:lint-rb-tree test:test security:audit-rb; do
        recipe="${job#*:}"
        want="$want${want:+$'\n'}ruby-${job%%:*} {\"runs-on\":\"ubuntu-24.04\",\"steps\":[$setup,{\"run\":\"just $recipe\"}]}"
    done
    section_yaml "CI job" 1 "$1" >"$WORKDIR/ci.yml"
    differs GitHub "$want" "$(yq -r 'to_entries[] | .key + " " + (.value | to_json(0))' "$WORKDIR/ci.yml")"
    want=""
    for job in lint:lint-rb-tree test:test security:audit-rb; do
        recipe="${job#*:}"
        want="$want${want:+$'\n'}ruby-${job%%:*} {\"stage\":\"${job%%:*}\",\"script\":[\"BUNDLE_FROZEN=true bundle install\",\"just $recipe\"]}"
    done
    section_yaml "CI job" 2 "$1" >"$WORKDIR/ci.yml"
    differs GitLab "$want" "$(yq -r 'del(.[].image) | to_entries[] | .key + " " + (.value | to_json(0))' "$WORKDIR/ci.yml")"
}

# recipe_problems <slice-file> — runs every recipe and tests/run.sh in a scratch
# repo, with a bundle that only records its arguments.
recipe_problems() {
    local dir="$WORKDIR/recipes" recipe flag
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/nogit" "$dir/tmp" "$dir/repo/tests"
    {
        command printf 'set positional-arguments\n\n'
        fence_after_label justfile "$1"
        command printf '\ntest *args:\n    cd / && bash "{{ justfile_directory() }}/tests/run.sh" "$@"\n'
    } >"$dir/repo/justfile"
    fence_after_label tests/run.sh "$1" >"$dir/repo/tests/run.sh"
    command printf '#!/bin/sh\n{ [ . -ef "$STUB_ROOT" ] || printf "outside the repo root: "; for a; do printf "[%%s]" "$a"; done; } >>"$STUB_LOG"\nexit "$STUB_EXIT"\n' >"$dir/bin/bundle"
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command printf '#!/bin/sh\nexec "%s" "$TMPDIR/list.XXXXXX"\n' "$(command -v mktemp)" >"$dir/bin/mktemp"
    command printf '#!/bin/sh\nexit 1\n' >"$dir/nogit/git"
    command chmod +x "$dir/bin/bundle" "$dir/bin/mktemp" "$dir/nogit/git"
    repo_git "$dir" init -q
    # rubocop given no files would lint the whole tree, so it must not run.
    for recipe in fmt-rb lint-rb; do
        same "$recipe with no Ruby files" "(nothing)" "$(recipe_run "$dir" "$recipe")(nothing)"
    done
    command touch "$dir/repo/a b.rb" "$dir/repo/é.rb" "$dir/repo/x.rake" "$dir/repo/x.gemspec" \
        "$dir/repo/Gemfile" "$dir/repo/Rakefile" "$dir/repo/config.ru" "$dir/repo/gone.rb"
    # A link to a missing file still exists, so rubocop must be told about it.
    command ln -s missing "$dir/repo/link.rb"
    repo_git "$dir" add .
    # Deleted but not staged: git still lists it.
    command rm "$dir/repo/gone.rb"
    command touch "$dir/repo/untracked.rb"
    for recipe in fmt-rb lint-rb; do
        flag=""
        [ "$recipe" = lint-rb ] || flag="[--fix-layout]"
        same "$recipe with no arguments" \
            "[exec][rubocop][--force-exclusion]${flag}[--][Gemfile][Rakefile][a b.rb][config.ru][link.rb][x.gemspec][x.rake][é.rb]" \
            "$(recipe_run "$dir" "$recipe")"
        same "$recipe with one file" "[exec][rubocop][--force-exclusion]${flag}[--][a b.rb]" "$(recipe_run "$dir" "$recipe" "a b.rb")"
        # Without the file list, a recipe must fail rather than check nothing.
        case "$(STUB_PATH="$dir/nogit:" recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when git fails\n' "$recipe" ;;
        esac
    done
    same lint-rb-tree "[exec][rubocop]" "$(recipe_run "$dir" lint-rb-tree)"
    same audit-rb "[exec][bundle-audit][check][--update]" "$(recipe_run "$dir" audit-rb)"
    same tests/run.sh "[exec][minitest]" "$(recipe_run "$dir" test)"
    same "tests/run.sh with an argument" "[exec][minitest][a b]" "$(recipe_run "$dir" test "a b")"
    for recipe in fmt-rb lint-rb lint-rb-tree audit-rb test; do
        case "$(STUB_EXIT=1 recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when its tool fails\n' "$recipe" ;;
        esac
    done
    [ -z "$(command ls -A "$dir/tmp")" ] || command printf 'a recipe leaves a temporary file\n'
}

# layering_problems <slice-file> — hook-just-gate.sh over the slice's hooks and
# a rendered justfile with the slice's recipes added. Empty when it passes.
layering_problems() {
    local dir="$WORKDIR/layer" out
    command mkdir -p "$dir"
    section_yaml "Hook entries" 0 "$1" >"$dir/lefthook.yml"
    {
        command cat "$WORKDIR/render/justfile"
        command printf '\n'
        fence_after_label justfile "$1"
    } >"$dir/justfile"
    out="$("$SCRIPT_DIR/hook-just-gate.sh" "$dir/lefthook.yml" "$dir/justfile" 2>&1)" ||
        command printf 'hook-just-gate.sh failed: %s\n' "$out"
}

CHECKS="pin config hook ci recipe layering"

test_slice() {
    have_tools || return 0
    local check
    for check in $CHECKS; do
        assert_output_empty "$("${check}_problems" "$SLICE")" "ruby.md has no $check problems"
    done
}

test_slice_is_provisional() {
    assert_contains "$(command cat "$SLICE")" "**Provisional.** No repo uses this slice yet." \
        "ruby.md says it is provisional"
}

test_fixture_pins() {
    have_tools || return 0
    broken pin_problems $'```text\n4.0.10' $'```text\n4.0.9' 'ruby table row: want "4.0.9", got "4.0.10"'
    broken pin_problems $'```text\n4.0.10' $'```text\n4.0.9' 'ruby catalog default: want'
    broken pin_problems $'```text\n4.0.10' $'```text\n4.0' 'not an exact version: "4.0"'
    broken pin_problems 'TargetRubyVersion: 4.0' 'TargetRubyVersion: 3.0' 'TargetRubyVersion: want "4.0", got "3.0"'
    broken pin_problems "ruby file: '.ruby-version'" "ruby '4.0.10'" 'the Gemfile does not read .ruby-version'
    broken pin_problems "'rubocop', '1.93.0'" "'rubocop', '1.92.0'" 'rubocop table row: want "1.92.0"'
    broken pin_problems "'rubocop', '1.93.0'" "'rubocop', '1.92.0'" 'rubocop catalog default: want'
    broken pin_problems "'minitest', '6.1.0'" "'minitest', '~> 6.1'" 'minitest table row: want ""'
    broken pin_problems "'bundler-audit', '0.9.3'" "'bundler-audit', '0.9.2'" 'bundler-audit table row: want "0.9.2"'
    broken pin_problems 'image: ruby:4.0.10-trixie' 'image: ruby:4.0.10-slim-trixie' 'ruby-lint image: want'
    broken pin_problems 'image: ruby:4.0.10-trixie' 'img: x' 'want 3 GitLab images'
}

test_fixture_config() {
    have_tools || return 0
    broken config_problems $'inherit_mode:\n  merge:\n    - Exclude\n' '' '.rubocop.yml: -'
    broken config_problems '  Exclude: []' $'  Exclude:\n    - "bin/**/*"' '"Exclude":["bin/**/*"]'
}

test_fixture_hooks() {
    have_tools || return 0
    broken hook_problems 'run: just test' $'skip:\n        - run: "! command -v bundle >/dev/null 2>&1"\n      run: just test' 'hook: +pre-push.tests {"glob":"*","skip"'
    broken hook_problems $'      stage_fixed: true\n' '' 'hook: -pre-commit.rubocop'
    broken hook_problems $'        - "*.rake"\n' '' 'hook: -pre-commit.rubocop'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'hook: -pre-push keys: commands'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems '    - run: just audit-rb' '    - run: just audit-rb || true' 'GitHub: +ruby-security'
    broken ci_problems $'        bundler-cache: true\n' $'        bundler-cache: false\n' 'GitHub: +ruby-lint'
    broken ci_problems 'ruby/setup-ruby@<40-char-sha>' 'ruby/setup-ruby@v1' 'GitHub: +ruby-lint'
    broken ci_problems $'    - just lint-rb-tree\n' '' 'GitLab: -ruby-lint'
    broken ci_problems '    - BUNDLE_FROZEN=true bundle install' '    - bundle install' 'GitLab: +ruby-lint'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab: +ruby-security'
}

test_fixture_recipes() {
    have_tools || return 0
    broken recipe_problems '--force-exclusion --fix-layout' '--fix-layout' 'fmt-rb with one file: want'
    broken recipe_problems 'rubocop --force-exclusion -- "$@"' 'rubocop -- "$@"' 'lint-rb with one file: want'
    broken recipe_problems '[ "$#" -eq 0 ] || bundle exec rubocop --force-exclusion -- "$@"' 'bundle exec rubocop --force-exclusion -- "$@"' 'lint-rb with no Ruby files: want'
    broken recipe_problems "'config.ru' >\"\$list\"" "'config.ru' >\"\$list\" || true" 'fmt-rb passes when git fails'
    broken recipe_problems "if [ -e \"\$f\" ] || [ -L \"\$f\" ]" 'if [ -n "$f" ]' 'fmt-rb with no arguments: want'
    broken recipe_problems " || [ -L \"\$f\" ]" '' 'fmt-rb with no arguments: want'
    broken recipe_problems "trap 'rm -f \"\$list\"' EXIT" ':' 'a recipe leaves a temporary file'
    broken recipe_problems $'    bundle exec rubocop\n' $'    -bundle exec rubocop\n' 'lint-rb-tree passes when its tool fails'
    broken recipe_problems 'check --update' 'check' 'audit-rb: want'
    broken recipe_problems 'bundle exec minitest "$@"' 'bundle exec minitest' 'tests/run.sh with an argument: want'
    broken recipe_problems $'cd "$ROOT"\n' '' 'got "outside the repo root: [exec][minitest]'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just audit-rb' 'run: bundle exec bundle-audit' 'does not call just: bundle exec bundle-audit'
    broken layering_problems "'*.rake' '*.gemspec'" "'*.gemspec'" "!= recipe 'fmt-rb'"
}

run_test test_slice "The slice agrees with itself and the catalog"
run_test test_slice_is_provisional "The slice is marked provisional"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_config "Fixture: a bin/ exclusion or lost default exclusions are reported"
run_test test_fixture_hooks "Fixture: a guard, a lost glob or a disabled stage is reported"
run_test test_fixture_ci "Fixture: a weakened or skippable CI job is reported"
run_test test_fixture_recipes "Fixture: a recipe with the wrong arguments is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report
