#!/usr/bin/env bash
# Gate: baseline/languages/typescript.md agrees with itself (#685).
#
# The slice has no templates to be compared with, so nothing else would notice
# one of its copies of a version drifting. This checks that:
#
#   - the Node and npm tool versions are exact and agree everywhere the slice
#     writes them;
#   - Biome is limited to JS and TS, so dprint alone formats JSON, and the other
#     config values are the expected ones;
#   - the hooks are exactly the expected ones, with no skip guard;
#   - both CI platforms run exactly the expected commands, with nothing allowed
#     to fail or be skipped;
#   - the selector command keeps the flag that fails when no test is selected;
#   - the recipes and tests/run.sh call the project's own tools with the right
#     arguments, and fail when the tool fails;
#   - the hooks and recipes pass hook-just-gate.sh when added to a rendered
#     justfile.
#
# Each check is a function that prints one line per problem. The fixtures break
# a scratch copy of the slice in one place and assert that the problem is named.
#
# Needs yq (mikefarah v4) and just.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SLICE="$REPO_ROOT/baseline/languages/typescript.md"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
# shellcheck source=tests/baseline/lib/slice-parsers.sh
source "$SCRIPT_DIR/lib/slice-parsers.sh"

test_suite "TypeScript slice self-consistency"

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

# json_block <label> <slice-file> — the labelled block. Only tsconfig.json may
# hold comments, so only its comment lines are dropped: npm rejects them in
# package.json, and yq then reports the block as unreadable.
json_block() {
    if [ "$1" = tsconfig.json ]; then
        fence_after_label "$1" "$2" | command grep -vE '^[[:space:]]*//' || true
    else
        fence_after_label "$1" "$2"
    fi
}

pin_problems() {
    local slice="$1" node deps name version row job image images
    node="$(fence_after_label .node-version "$slice")"
    [[ "$node" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf '.node-version is not an exact version: "%s"\n' "$node"
    same "node table row" "$node" "$(table_pin node "$slice")"
    same "engines.node" ">=${node%%.*}" "$(json_block package.json "$slice" | yq -p json -r '.engines.node')"
    same "node floor table row" "${node%%.*} (floor)" "$(table_pin 'node floor' "$slice")"
    images="$(slice_ci_images "$slice")"
    [ "$(command printf '%s\n' "$images" | command grep -c .)" -eq 3 ] ||
        command printf 'want 3 GitLab images, got: %s\n' "$images"
    while read -r job image; do
        same "$job image" "node:$node-trixie-slim" "$image"
    done <<<"$images"

    deps="$(json_block package.json "$slice" | yq -p json -r '.devDependencies | to_entries[] | .key + " " + .value')"
    same "devDependencies" "@biomejs/biome @types/node typescript vitest " \
        "$(command printf '%s\n' "$deps" | command cut -d' ' -f1 | command tr '\n' ' ')"
    while read -r name version; do
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
            command printf '%s is not an exact version: "%s"\n' "$name" "$version"
        row="$name"
        [ "$name" != @biomejs/biome ] || row=biome
        same "$row table row" "$version" "$(table_pin "$row" "$slice")"
    done <<<"$deps"
}

# config_problems <slice-file> — the settings, whole. pin_problems compares the
# versions, so package.json is compared without them.
config_problems() {
    local want got
    want="$(
        command cat <<'EOT'
package.json {"name":"example","version":"0.0.0","private":true,"type":"module","engines":["node"]}
biome.json {"$schema":"./node_modules/@biomejs/biome/configuration_schema.json","vcs":{"enabled":true,"clientKind":"git","useIgnoreFile":true},"files":{"includes":["**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}"]},"formatter":{"indentStyle":"space","indentWidth":2,"lineWidth":100},"javascript":{"formatter":{"quoteStyle":"single"}}}
dependabot.yml [{"package-ecosystem":"npm","directory":"/","schedule":{"interval":"weekly"},"groups":{"npm":{"patterns":["*"]}}}]
tsconfig.json {"compilerOptions":{"target":"es2024","lib":["es2024"],"module":"nodenext","types":["node"],"strict":true,"verbatimModuleSyntax":true,"erasableSyntaxOnly":true,"allowImportingTsExtensions":true,"skipLibCheck":true,"noEmit":true},"include":["src","tests"]}
.npmrc engine-strict=true
.npmrc save-exact=true
.npmrc ignore-scripts=true
.gitignore node_modules/
.gitignore coverage/
.gitignore dist/
EOT
    )"
    fence_after_label .npmrc "$1" >"$WORKDIR/npmrc"
    fence_after_label .gitignore "$1" >"$WORKDIR/gitignore"
    got="$(
        json_block package.json "$1" | yq -p json -o yaml 'del(.devDependencies) | .engines |= keys | "package.json " + (. | to_json(0))' 2>&1
        json_block biome.json "$1" | yq -p json -o yaml '"biome.json " + (. | to_json(0))' 2>&1
        fence_after_label .github/dependabot.yml "$1" | yq -r '"dependabot.yml " + (. | to_json(0))' 2>&1
        json_block tsconfig.json "$1" | yq -p json -o yaml '"tsconfig.json " + (. | to_json(0))' 2>&1
        rc_settings "$WORKDIR/npmrc" | command sed 's/^/.npmrc /'
        rc_settings "$WORKDIR/gitignore" | command sed 's/^/.gitignore /'
    )"
    differs config "$want" "$got"
}

# selector_command_problems <slice-file> — the command under ## Test framework &
# runner. Without --passWithNoTests=false it exits 0 when it selects no test.
selector_command_problems() {
    same "selector command" "node_modules/.bin/vitest related --run --passWithNoTests=false src/add.ts" \
        "$(command grep '^node_modules/.bin/vitest related' "$1" || true)"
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
pre-commit.biome {"glob":"*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}","run":"just fmt-js {staged_files} && just lint-js {staged_files}","stage_fixed":true}
pre-push.biome {"glob":"*","run":"just js-check"}
pre-push.types {"glob":"*","run":"just lint-types"}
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

# ci_problems <slice-file> — compares each platform's jobs whole, so a dropped
# recipe, a floating action, or any key that could skip a check or let it fail
# is a problem. pin_problems checks the image tags.
ci_problems() {
    local want got
    want="$(
        command cat <<'EOT'
ts-lint on ubuntu-24.04
ts-lint {"uses":"actions/checkout@<40-char-sha>"}
ts-lint {"uses":"actions/setup-node@<40-char-sha>","with":{"node-version-file":".node-version"}}
ts-lint {"run":"bash bin/install-tools.sh"}
ts-lint {"run":"npm ci"}
ts-lint {"run":"just js-check"}
ts-lint {"run":"just lint-types"}
ts-test on ubuntu-24.04
ts-test {"uses":"actions/checkout@<40-char-sha>"}
ts-test {"uses":"actions/setup-node@<40-char-sha>","with":{"node-version-file":".node-version"}}
ts-test {"run":"bash bin/install-tools.sh"}
ts-test {"run":"npm ci"}
ts-test {"run":"just test"}
ts-security on ubuntu-24.04
ts-security {"uses":"actions/checkout@<40-char-sha>"}
ts-security {"uses":"actions/setup-node@<40-char-sha>","with":{"node-version-file":".node-version"}}
ts-security {"run":"bash bin/install-tools.sh"}
ts-security {"run":"just audit-js"}
EOT
    )"
    section_yaml "CI job" 1 "$1" >"$WORKDIR/ci.yml"
    got="$(yq -r 'to_entries[] | .key as $j | .value | (
        ($j + " on " + .["runs-on"]),
        (.steps[] | $j + " " + (. | to_json(0))),
        (keys | .[] | select(test("^(runs-on|steps)$") | not) | $j + " has an unexpected key: " + .)
      )' "$WORKDIR/ci.yml" 2>&1)" || command printf 'GitHub jobs could not be read\n'
    differs GitHub "$want" "$got"

    want="$(
        command cat <<'EOT'
ts-lint {"stage":"lint","script":["npm ci","just js-check","just lint-types"]}
ts-test {"stage":"test","script":["npm ci","just test"]}
ts-security {"stage":"security","script":["just audit-js"]}
EOT
    )"
    section_yaml "CI job" 2 "$1" >"$WORKDIR/ci.yml"
    got="$(yq -r 'to_entries[] | .key + " " + (.value | del(.image) | to_json(0))' "$WORKDIR/ci.yml" 2>&1)" ||
        command printf 'GitLab jobs could not be read\n'
    differs GitLab "$want" "$got"
}

repo_git() { (cd "$1/repo" && shift && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"); }

# recipe_run <dir> <recipe> [args] — prints the arguments the stubs were given,
# after `just <recipe> failed` if it did. STUB_EXIT is the stubs' exit code;
# STUB_PATH goes in front of PATH. BASH_ENV is unset because a startup file that
# rebuilds PATH would hide the npm stub.
recipe_run() {
    local dir="$1"
    shift
    : >"$dir/log"
    (cd "$dir/repo" && env -u BASH_ENV -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        TMPDIR="$dir/tmp" STUB_LOG="$dir/log" STUB_EXIT="${STUB_EXIT:-0}" \
        PATH="${STUB_PATH:-}$dir/bin:$PATH" just "$@" >/dev/null 2>&1) ||
        command printf 'just %s failed' "$*"
    command cat "$dir/log"
}

# recipe_problems <slice-file> — runs every recipe and tests/run.sh in a scratch
# repo whose tools only record their arguments. The stubs in bin/ stand for
# global copies: a recipe that calls one is logged as `global`.
recipe_problems() {
    local dir="$WORKDIR/recipes" recipe args want tool
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/nogit" "$dir/tmp" "$dir/repo/tests" "$dir/repo/src" "$dir/repo/node_modules/.bin"
    { command printf 'set positional-arguments\n\n' && fence_after_label justfile "$1"; } >"$dir/repo/justfile"
    # Starts run.sh from /, so a run.sh that does not cd is noticed.
    command printf '\ntest *args:\n    cd / && bash "{{ justfile_directory() }}/tests/run.sh" "$@"\n' >>"$dir/repo/justfile"
    fence_after_label tests/run.sh "$1" >"$dir/repo/tests/run.sh"
    command cat >"$dir/bin/npm" <<'EOT'
#!/bin/sh
{
    case "$0" in */node_modules/.bin/* | node_modules/.bin/* | */npm) ;; *) printf 'global ' ;; esac
    printf %s "${0##*/}"
    for a; do printf '[%s]' "$a"; done
} >>"$STUB_LOG"
exit "$STUB_EXIT"
EOT
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command printf '#!/bin/sh\nexec "%s" "$TMPDIR/list.XXXXXX"\n' "$(command -v mktemp)" >"$dir/bin/mktemp"
    # Lists one file before it fails, so a recipe could act on a partial list.
    command printf '#!/bin/sh\nprintf "a b.ts\\\\0"\nexit 1\n' >"$dir/nogit/git"
    command chmod +x "$dir/bin/npm" "$dir/bin/mktemp" "$dir/nogit/git"
    for tool in biome tsc vitest; do
        command cp "$dir/bin/npm" "$dir/bin/$tool"
        command cp "$dir/bin/npm" "$dir/repo/node_modules/.bin/$tool"
    done
    repo_git "$dir" init -q
    for recipe in fmt-js lint-js; do
        want="$(recipe_run "$dir" "$recipe")"
        [ -z "$want" ] || command printf '%s with no JS or TS files ran a tool: %s\n' "$recipe" "$want"
    done

    command touch "$dir/repo/a b.ts" "$dir/repo/src/"{1.js,2.jsx,3.mjs,4.cjs,5.tsx,6.mts,7.cts,x.json} \
        "$dir/repo/untracked.ts" "$dir/repo/é.ts" "$dir/repo/gone.ts"
    command ln -sf nowhere "$dir/repo/link.ts"
    repo_git "$dir" add "a b.ts" src é.ts gone.ts link.ts
    # Deleted but not staged: git still lists it.
    command rm "$dir/repo/gone.ts"
    for recipe in fmt-js lint-js; do
        args="[check][--write][--linter-enabled=false]"
        [ "$recipe" = fmt-js ] || args="[lint][--error-on-warnings]"
        args="biome${args}[--no-errors-on-unmatched][--]"
        same "$recipe with no arguments" \
            "${args}[a b.ts][link.ts][src/1.js][src/2.jsx][src/3.mjs][src/4.cjs][src/5.tsx][src/6.mts][src/7.cts][é.ts]" \
            "$(recipe_run "$dir" "$recipe")"
        same "$recipe with one file" "${args}[a b.ts]" "$(recipe_run "$dir" "$recipe" "a b.ts")"
        # Without the file list, a recipe must fail rather than check nothing.
        same "$recipe when git fails" "just $recipe failed" "$(STUB_PATH="$dir/nogit:" recipe_run "$dir" "$recipe")"
    done
    same js-check "biome[check][--error-on-warnings]" "$(recipe_run "$dir" js-check)"
    same lint-types "tsc[--noEmit][-p][tsconfig.json]" "$(recipe_run "$dir" lint-types)"
    same audit-js "npm[audit][--audit-level=high]" "$(recipe_run "$dir" audit-js)"
    same tests/run.sh "vitest[run]" "$(recipe_run "$dir" test)"
    same "tests/run.sh with an argument" "vitest[run][a b]" "$(recipe_run "$dir" test "a b")"
    for recipe in fmt-js lint-js js-check lint-types audit-js test; do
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

# --- The real slice ----------------------------------------------------------

# clean <check> <message> — <check> reports nothing for the real slice.
clean() {
    have_tools || return 0
    assert_output_empty "$("$1" "$SLICE")" "$2"
}

test_slice_pins() { clean pin_problems "typescript.md's versions agree with each other"; }
test_slice_config() { clean config_problems "The config values are the expected ones"; }
test_slice_selector() { clean selector_command_problems "The selector command fails when it selects no test"; }
test_slice_hooks() { clean hook_problems "The hooks are exactly the expected ones"; }
test_slice_ci() { clean ci_problems "Both platforms run exactly the expected commands"; }
test_slice_recipes() { clean recipe_problems "The recipes call the project's tools with the right arguments"; }
test_slice_layering() { clean layering_problems "The hooks and recipes pass hook-just-gate.sh"; }

# --- Fixtures: every check must fire -----------------------------------------

# broken <check> <old> <new> <expected problem>
# Replaces the first <old> in a scratch copy of the slice and asserts <check>
# reports <expected problem>. A replacement that changes nothing is a test bug.
broken() {
    local text copy="$WORKDIR/broken.md"
    text="$(command cat "$SLICE")"
    case "$text" in
        *"$2"*) ;;
        *)
            _fail "fixture target not found in typescript.md: $2"
            return 0
            ;;
    esac
    command printf '%s\n' "${text%%"$2"*}$3${text#*"$2"}" >"$copy"
    assert_contains "$("$1" "$copy")" "$4" "$1 reports: $4"
}

test_fixture_pins() {
    have_tools || return 0
    broken pin_problems $'```text\n26.13.1' $'```text\n26' '.node-version is not an exact version: "26"'
    broken pin_problems $'```text\n26.13.1' $'```text\n26.14.0' 'node table row: want "26.14.0"'
    broken pin_problems '"node": ">=26"' '"node": ">=24"' 'engines.node: want ">=26", got ">=24"'
    broken pin_problems '| 26 (floor)' '| 24 (floor)' 'node floor table row: want'
    broken pin_problems 'image: node:26.13.1-trixie-slim' 'image: node:26-trixie-slim' 'ts-lint image: want'
    broken pin_problems 'image: node:26.13.1-trixie-slim' 'img: x' 'want 3 GitLab images'
    broken pin_problems '"@biomejs/biome": "2.6.11"' '"@biomejs/biome": "2.6.12"' 'biome table row: want "2.6.12"'
    broken pin_problems '"typescript": "7.1.2"' '"typescript": "^7.1.2"' 'typescript is not an exact version'
    broken pin_problems '"vitest": "5.1.2"' '"vitest": "5.1.3"' 'vitest table row: want'
    broken pin_problems '"@types/node": "26.6.12"' '"@types/node": "26.6.13"' '@types/node table row: want'
    broken pin_problems '    "@types/node": "26.6.12",' '' 'devDependencies: want'
}

test_fixture_config() {
    have_tools || return 0
    broken config_problems 'ts,tsx,mts,cts}"]' 'ts,tsx,mts,cts,json}"]' 'config: -biome.json'
    broken config_problems '"useIgnoreFile": true' '"useIgnoreFile": false' 'config: -biome.json'
    broken config_problems 'package-ecosystem: npm' 'package-ecosystem: pip' 'config: -dependabot.yml'
    broken config_problems '"strict": true' '"strict": false' 'config: -tsconfig.json'
    broken config_problems '"include": ["src", "tests"]' '"include": ["src"]' 'config: -tsconfig.json'
    broken config_problems '  "private": true,' $'  // a comment\n  "private": true,' 'config: -package.json'
    broken config_problems '  "vcs": {' $'  // a comment\n  "vcs": {' 'config: -biome.json'
    broken config_problems $'  "type": "module",\n' '' 'config: -package.json'
    broken config_problems '  "private": true,' $'  "private": true,\n  "scripts": {},' 'config: +package.json'
    broken config_problems 'ignore-scripts=true' 'ignore-scripts=false' 'config: -.npmrc ignore-scripts=true'
    broken config_problems 'engine-strict=true' '' 'config: -.npmrc engine-strict=true'
    broken config_problems $'node_modules/\ncoverage/' 'coverage/' 'config: -.gitignore node_modules/'
}

test_fixture_selector() {
    broken selector_command_problems 'related --run --passWithNoTests=false src' 'related --run src' 'selector command: want'
    broken selector_command_problems 'related --run --pass' 'related --pass' 'selector command: want'
}

test_fixture_hooks() {
    have_tools || return 0
    local guard=$'skip:\n        - run: "! command -v node >/dev/null 2>&1"\n      '
    broken hook_problems 'run: just fmt-js' "${guard}run: just fmt-js" 'hook: +pre-commit.biome'
    broken hook_problems 'run: just test' "${guard}run: just test" 'hook: +pre-push.tests {"glob":"*","skip"'
    broken hook_problems $'      stage_fixed: true\n' '' 'hook: -pre-commit.biome'
    broken hook_problems $'    types:\n      glob: "*"\n      run: just lint-types\n' '' 'hook: -pre-push.types'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'hook: -pre-push keys: commands'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems $'    - run: just lint-types\n' '' 'GitHub: -ts-lint {"run":"just lint-types"}'
    broken ci_problems '    - run: npm ci' '    - run: npm install' 'GitHub: +ts-lint {"run":"npm install"}'
    broken ci_problems '    - run: just test' $'    - run: just test\n      continue-on-error: true' 'GitHub: +ts-test'
    broken ci_problems 'node-version-file: .node-version' 'node-version: 26' 'GitHub: +ts-lint'
    broken ci_problems 'actions/checkout@<40-char-sha>' 'actions/checkout@main' 'GitHub: +ts-lint {"uses":"actions/checkout@main"}'
    broken ci_problems 'runs-on: ubuntu-24.04' 'runs-on: ubuntu-latest' 'GitHub: +ts-lint on ubuntu-latest'
    broken ci_problems $'ts-lint:\n  runs-on' $'x: [\nts-lint:\n  runs-on' 'GitHub jobs could not be read'
    broken ci_problems $'ts-lint:\n  stage' $'x: [\nts-lint:\n  stage' 'GitLab jobs could not be read'
    broken ci_problems $'ts-security:\n' $'ts-security:\n  if: false\n' 'ts-security has an unexpected key: if'
    broken ci_problems $'    - just lint-types\n' '' 'GitLab: -ts-lint'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab: +ts-security'
    broken ci_problems '  stage: security' '  stage: test' 'GitLab: +ts-security {"stage":"test"'
}

test_fixture_recipes() {
    have_tools || return 0
    broken recipe_problems 'unmatched -- "$@"' 'unmatched -- $@' 'fmt-js with one file: want'
    broken recipe_problems '[ "$#" -eq 0 ] || node_modules/.bin/biome check' 'node_modules/.bin/biome check' 'fmt-js with no JS or TS files ran a tool'
    broken recipe_problems '[ "$#" -eq 0 ] || node_modules/.bin/biome lint' 'node_modules/.bin/biome lint' 'lint-js with no JS or TS files ran a tool'
    broken recipe_problems 'node_modules/.bin/biome lint' 'biome lint' 'got "global biome[lint]'
    broken recipe_problems 'node_modules/.bin/tsc' 'tsc' 'got "global tsc'
    broken recipe_problems 'node_modules/.bin/vitest run' 'vitest run' 'got "global vitest'
    broken recipe_problems 'lint --error-on-warnings' 'lint' 'lint-js with no arguments: want'
    broken recipe_problems 'biome check --error-on-warnings' 'biome check' 'js-check: want'
    broken recipe_problems ' --audit-level=high' '' 'audit-js: want'
    broken recipe_problems $'cd "$ROOT"\n' '' 'tests/run.sh: want "vitest[run]", got "just test failed'
    broken recipe_problems 'vitest run "$@"' 'vitest run' 'tests/run.sh with an argument: want'
    broken recipe_problems 'vitest run "$@"' 'vitest run "$@" || true' 'test passes when its tool fails'
    broken recipe_problems 'false --no-errors-on-unmatched -- "$@"' 'false --no-errors-on-unmatched -- "$@" || true' 'fmt-js passes when its tool fails'
    broken recipe_problems 'warnings --no-errors-on-unmatched -- "$@"' 'warnings --no-errors-on-unmatched -- "$@" || true' 'lint-js passes when its tool fails'
    broken recipe_problems '    node_modules/.bin/biome check --error' '    -node_modules/.bin/biome check --error' 'js-check passes when its tool fails'
    broken recipe_problems '    npm audit' '    -npm audit' 'audit-js passes when its tool fails'
    broken recipe_problems '    node_modules/.bin/tsc' '    -node_modules/.bin/tsc' 'lint-types passes when its tool fails'
    # The first file list is fmt-js's; the text after "Warnings fail" reaches lint-js's.
    local recipe text before
    text="$(command cat "$SLICE")"
    for recipe in fmt-js lint-js; do
        before=""
        if [ "$recipe" = lint-js ]; then
            before="# Lint JS and TS.${text#*"# Lint JS and TS."}"
            before="${before%%"git ls-files"*}"
        fi
        broken recipe_problems "${before}git ls-files -z '*.js' '*.jsx'" "${before}git ls-files -z '*.js'" "$recipe with no arguments: want"
        broken recipe_problems "${before}git ls-files -z" "${before}git ls-files" "$recipe with no arguments: want"
        broken recipe_problems "${before}git ls-files" "${before}: || git ls-files" "$recipe when git fails: want"
        broken recipe_problems "${before}git ls-files" "${before}failed=1; trap 'exit 1' EXIT; set +e; git ls-files" \
            "$recipe when git fails: want \"just $recipe failed\", got \"just $recipe failedbiome"
        before="${before%"trap "*}"
        broken recipe_problems "${before}trap 'rm -f \"\$list\"' EXIT" "${before}:" 'a recipe leaves a temporary file'
    done
    broken recipe_problems '|| [ -L "$f" ]' '' 'fmt-js with no arguments: want'
    broken recipe_problems '[ -e "$f" ] || [ -L "$f" ]' '[ -n "$f" ]' 'fmt-js with no arguments: want'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just js-check' 'run: biome check' 'does not call just: biome check'
    broken layering_problems "'*.mts' '*.cts'" "'*.mts'" "!= recipe 'fmt-js'"
    broken layering_problems 'lint-types:' 'types:' "calls recipe 'lint-types', which the justfile does not define"
}

run_test test_slice_pins "Versions agree across the table, config blocks and images"
run_test test_slice_config "Biome leaves JSON alone and the other settings are as expected"
run_test test_slice_selector "The selector command cannot pass with no test selected"
run_test test_slice_hooks "The hooks are unguarded and complete"
run_test test_slice_ci "GitHub and GitLab jobs run every recipe, unguarded"
run_test test_slice_recipes "The recipes call the project's own tools with the right arguments"
run_test test_slice_layering "The hooks and recipes pass the hook-just gate"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_config "Fixture: a changed setting is reported"
run_test test_fixture_selector "Fixture: a selector command without its flags is reported"
run_test test_fixture_hooks "Fixture: a guard, or a missing hook or key, is reported"
run_test test_fixture_ci "Fixture: a missing or skippable CI check is reported"
run_test test_fixture_recipes "Fixture: a recipe with the wrong arguments is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report
