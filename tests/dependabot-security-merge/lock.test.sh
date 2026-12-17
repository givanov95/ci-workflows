#!/usr/bin/env bash
#
# Checks the "Check lock file" and "Comment" steps of .github/workflows/dependabot-security-merge.yml:
# a security update is merged only when every other package in the lock file moves by a patch at
# most, none is added or removed, and the updated package is a production dependency; otherwise the
# PR gets one comment (updated, never repeated) saying why and whether the base branch has a
# high/critical advisory.
#
# The steps' scripts are lifted out of the workflow and run as Actions runs a `run:` block (bash -e)
# with `gh`, `composer` and `npm` stubbed, so nothing here touches GitHub or a registry.
# fixtures/framework-minor.*.composer.lock are a trimmed real case: a "laravel/framework 13.40.0 ->
# 13.44.1" security update that also moved Symfony 8.1 -> 8.2 and swapped a polyfill;
# fixtures/dev-minimatch.*.package-lock.json one of a development-only dependency (minimatch) that
# also moved another package by a minor.
#
#   tests/dependabot-security-merge/lock.test.sh
#
# Needs bash, jq and python3 with PyYAML.

set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
workflow="$here/../../.github/workflows/dependabot-security-merge.yml"
fixtures="$here/fixtures"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 - "$workflow" "$work" <<'PY'
import sys
import yaml

steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["merge"]["steps"]
for step_id in ("lock", "comment"):
    with open(f"{sys.argv[2]}/{step_id}.sh", "w") as f:
        f.write(next(step for step in steps if step.get("id") == step_id)["run"])
PY

mkdir "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Calls are logged to $CALLS. Files by ref: F1 = before the update ($FROM_FILE), H1 = the PR
# ($HEAD_FILE), B1 = the base branch ("{}", or $BASE_DIR/<file> when given). COMPARE_FAIL / FILE_FAIL
# make those calls fail; EXISTING_COMMENT is the id of an earlier comment of ours. The advisories
# that affect a version are $ADVISORIES/<pkg>@<version> (/ as _; no file = none, no dir = the call fails).
echo "$*" >> "$CALLS"
fail() { echo "gh: $1 (HTTP $2)" >&2; exit 1; }
last="${*: -1}"
case "$*" in
    "api repos/o/r/compare/B1...H1 --jq .merge_base_commit.sha")
        [ -z "${COMPARE_FAIL:-}" ] || fail 'Server Error' 500
        echo F1 ;;
    "api -H Accept: application/vnd.github.raw+json repos/o/r/contents/"*)
        [ -z "${FILE_FAIL:-}" ] || fail 'Not Found' 404
        case "$last" in
            *"?ref=F1") cat "$FROM_FILE" ;;
            *"?ref=H1") cat "$HEAD_FILE" ;;
            *"?ref=B1")
                file="${last##*/}"
                file="${BASE_DIR:-/none}/${file%%\?*}"
                if [ -f "$file" ]; then cat "$file"; else echo '{}'; fi ;;
            *) fail 'Not Found' 404 ;;
        esac ;;
    "api -X GET /advisories -f ecosystem=npm -f affects="*" -f per_page=100")
        [ -n "${ADVISORIES:-}" ] || fail 'Server Error' 500
        affects="${8#affects=}"
        if [ -f "$ADVISORIES/${affects//\//_}" ]; then cat "$ADVISORIES/${affects//\//_}"; else echo '[]'; fi ;;
    "api repos/o/r/issues/1/comments --paginate --jq "*)
        [ -z "${EXISTING_COMMENT:-}" ] || echo "$EXISTING_COMMENT" ;;
    "api -X PATCH repos/o/r/issues/comments/"*) cat "${last#body=@}" > "$BODY"; echo patched >> "$COMMENTS" ;;
    "pr comment https://github.com/o/r/pull/1 --body-file "*) cat "$last" > "$BODY"; echo new >> "$COMMENTS" ;;
    *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
# The audit of the base branch: AUDIT = number of high/critical advisories, or "fail".
cat > "$work/bin/composer" <<'STUB'
#!/usr/bin/env bash
echo "composer $*" >> "$CALLS"
[ "${AUDIT:-0}" != fail ] || exit 1
jq -n --argjson n "${AUDIT:-0}" '{advisories: (if $n == 0 then [] else {"a/b": [range($n) | {advisoryId: "X"}]} end)}'
[ "${AUDIT:-0}" = 0 ]
STUB
cat > "$work/bin/npm" <<'STUB'
#!/usr/bin/env bash
echo "npm $*" >> "$CALLS"
[ "${AUDIT:-0}" != fail ] || exit 1
jq -n --argjson n "${AUDIT:-0}" '{metadata: {vulnerabilities: {high: $n, critical: 0}}}'
STUB
chmod +x "$work/bin/"*

# Lock files made for a case: composer <file> [section:name:version ...] / npm <file> [path:version[:dev] ...]
composer_lock() {
    local file=$1
    shift
    python3 - "$file" "$@" <<'PY'
import json, sys
lock = {"packages": [], "packages-dev": []}
for spec in sys.argv[2:]:
    section, name, version = spec.split(":")
    lock["packages-dev" if section == "dev" else "packages"].append({"name": name, "version": version})
json.dump(lock, open(sys.argv[1], "w"))
PY
}
npm_lock() {
    local file=$1
    shift
    python3 - "$file" "$@" <<'PY'
import json, sys
packages = {"": {"name": "app"}}
for spec in sys.argv[2:]:
    path, version, *dev = spec.split(":")
    packages[path] = {"version": version} | ({"dev": True} if dev else {})
json.dump({"lockfileVersion": 3, "packages": packages}, open(sys.argv[1], "w"))
PY
}

passed=0
failed=0
check() { # check <name> <condition result 0/1> <what was expected>
    if [ "$2" -eq 0 ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL: $1 - $3"
        sed 's/^/    | /' "$work/log" "$work/out" "$work/calls" 2>/dev/null
    fi
}

# lock <name> <true|false> [VAR=value ...] - runs Check lock file and compares its merge= output.
lock() {
    local name=$1 want=$2 got rc
    shift 2
    : > "$work/out"
    : > "$work/calls"
    env -i PATH="$work/bin:$PATH" GH_TOKEN=x REPO=o/r ECOSYSTEM=composer DIRECTORY=/ \
        BASE_SHA=B1 HEAD_SHA=H1 MERGE_DEV=false ALLOWED=patch,minor CALLS="$work/calls" GITHUB_OUTPUT="$work/out" \
        "$@" bash -e "$work/lock.sh" > "$work/log" 2>&1
    rc=$?
    got=$(sed -n 's/^merge=//p' "$work/out")
    [ "$rc" -eq 0 ] && [ "$got" = "$want" ]
    check "$name" $? "expected merge=$want, got merge=${got:-<none>} (exit $rc)"
}
reason_has() { # reason_has <name> <text>
    grep -qF -- "$2" "$work/out"
    check "$1" $? "the reason should mention: $2"
}

# ── the real PRs ──────────────────────────────────────────────────────────────────────────────
lock 'framework minor, but Symfony 8.1 -> 8.2'  false \
    DEPENDENCY_NAMES=laravel/framework ALLOWED=patch,minor FROM_FILE="$fixtures/framework-minor.before.composer.lock" HEAD_FILE="$fixtures/framework-minor.after.composer.lock"
reason_has 'names the Symfony minor'      'symfony/console v8.1.12 -> v8.2.0 is more than a patch update'
reason_has 'names the added package'      'symfony/polyfill-deepclone is added'
reason_has 'names the removed package'    'symfony/polyfill-uuid is removed'
! grep -q -e 'laravel/framework' -e 'monolog' -e 'symfony/routing' "$work/out"; check 'the allowed minor and the patches are not reasons' $? 'only symfony/console and the polyfills'
grep -q '^production=true$' "$work/out"; check 'framework is a production dependency' $? 'production=true'

lock 'minimatch is development-only'  false \
    ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=minimatch FROM_FILE="$fixtures/dev-minimatch.before.package-lock.json" HEAD_FILE="$fixtures/dev-minimatch.after.package-lock.json"
reason_has 'says why' 'minimatch is a development-only dependency'
grep -q '^production=false$' "$work/out"; check 'minimatch is not a production dependency' $? 'production=false'
lock 'minimatch with merge-dev-dependencies: still a minor elsewhere'  false \
    MERGE_DEV=true ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=minimatch FROM_FILE="$fixtures/dev-minimatch.before.package-lock.json" HEAD_FILE="$fixtures/dev-minimatch.after.package-lock.json"
reason_has 'the other minor is named' '@isaacs/nonrecursive-glob-match 1.0.3 -> 1.1.0 is more than a patch update'

# ── composer ──────────────────────────────────────────────────────────────────────────────────
composer_lock "$work/c-from" prod:a/pkg:1.2.0 prod:b/dep:v2.3.1 dev:c/tool:1.0.0
composer_lock "$work/c-patch" prod:a/pkg:1.4.0 prod:b/dep:v2.3.4 dev:c/tool:1.0.0
composer_lock "$work/c-minor" prod:a/pkg:1.2.1 prod:b/dep:v2.4.0 dev:c/tool:1.0.0
composer_lock "$work/c-added" prod:a/pkg:1.2.1 prod:b/dep:v2.3.1 prod:d/new:1.0.0 dev:c/tool:1.0.0
composer_lock "$work/c-removed" prod:a/pkg:1.2.1 dev:c/tool:1.0.0
composer_lock "$work/c-down" prod:a/pkg:1.2.1 prod:b/dep:v2.3.0 dev:c/tool:1.0.0
composer_lock "$work/c-dev" prod:a/pkg:1.2.0 prod:b/dep:v2.3.1 dev:c/tool:1.0.1
composer_lock "$work/c-from-branch" prod:a/pkg:1.2.0 prod:b/dep:dev-main dev:c/tool:1.0.0
composer_lock "$work/c-branch" prod:a/pkg:1.2.1 prod:b/dep:dev-next dev:c/tool:1.0.0
lock 'named minor, others patch'           true  DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-patch"
lock 'another package moves by a minor'    false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-minor"
lock 'a package is added'                  false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-added"
lock 'a package is removed'                false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-removed"
lock 'another package is downgraded'       false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-down"
lock 'a version that cannot be read'       false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from-branch" HEAD_FILE="$work/c-branch"
reason_has 'says it cannot be compared' 'b/dep dev-main -> dev-next cannot be compared'
lock 'development-only (packages-dev)'     false DEPENDENCY_NAMES=c/tool FROM_FILE="$work/c-from" HEAD_FILE="$work/c-dev"
lock 'development-only, merge allowed'     true  MERGE_DEV=true DEPENDENCY_NAMES=c/tool FROM_FILE="$work/c-from" HEAD_FILE="$work/c-dev"
lock 'production and development together' true  DEPENDENCY_NAMES='a/pkg, c/tool' FROM_FILE="$work/c-from" HEAD_FILE="$work/c-dev"
lock 'the named package is not in the lock' false DEPENDENCY_NAMES=x/none FROM_FILE="$work/c-from" HEAD_FILE="$work/c-patch"
lock 'no package named'                    false DEPENDENCY_NAMES= FROM_FILE="$work/c-from" HEAD_FILE="$work/c-patch"
grep -q 'repos/o/r/contents/composer.lock?ref=F1' "$work/calls"; check 'reads composer.lock at the merge base' $? 'composer.lock?ref=F1'
lock 'a lock file in a subdirectory'       true  DIRECTORY=/app/ DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-patch"
grep -q 'repos/o/r/contents/app/composer.lock?ref=H1' "$work/calls"; check 'reads app/composer.lock' $? 'app/composer.lock?ref=H1'

# ── npm ───────────────────────────────────────────────────────────────────────────────────────
npm_lock "$work/n-from" node_modules/lib:2.1.0 node_modules/dep:1.0.3 node_modules/x/node_modules/dep:0.9.1 node_modules/tool:3.0.0:dev
npm_lock "$work/n-patch" node_modules/lib:2.1.5 node_modules/dep:1.0.4 node_modules/x/node_modules/dep:0.9.1 node_modules/tool:3.0.0:dev
npm_lock "$work/n-from2" node_modules/lib:2.1.0 node_modules/dep:1.0.3 node_modules/x/node_modules/dep:1.0.1 node_modules/tool:3.0.0:dev
npm_lock "$work/n-dedupe" node_modules/lib:2.1.5 node_modules/dep:1.0.3 node_modules/tool:3.0.0:dev
npm_lock "$work/n-from3" node_modules/lib:2.1.0 node_modules/dep:1.0.3 node_modules/x/node_modules/dep:2.0.1 node_modules/tool:3.0.0:dev
npm_lock "$work/n-hoist" node_modules/lib:2.1.5 node_modules/dep:2.0.5 node_modules/tool:3.0.0:dev
npm_lock "$work/n-minor" node_modules/lib:2.1.5 node_modules/dep:1.1.0 node_modules/x/node_modules/dep:0.9.1 node_modules/tool:3.0.0:dev
npm_lock "$work/n-dev" node_modules/lib:2.1.0 node_modules/dep:1.0.3 node_modules/x/node_modules/dep:0.9.1 node_modules/tool:3.0.1:dev
lock 'npm: others patch'                    true  ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-from" HEAD_FILE="$work/n-patch"
lock 'npm: a nested copy of the same minor goes away (dedupe)' true ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-from2" HEAD_FILE="$work/n-dedupe"
lock 'npm: a nested copy of another minor goes away' false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-from" HEAD_FILE="$work/n-dedupe"
lock 'npm: 1.x replaced by a hoisted 2.x patch' false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-from3" HEAD_FILE="$work/n-hoist"
reason_has 'npm: the major jump is named' 'dep 1.0.3 is gone, with nothing within a patch update of it left (2.0.5)'
npm_lock "$work/n-named-from" node_modules/lib:2.1.0 node_modules/x/node_modules/lib:1.0.0
npm_lock "$work/n-named-major" node_modules/lib:2.1.5 node_modules/x/node_modules/lib:3.0.0
npm_lock "$work/n-named-minor" node_modules/lib:2.1.5 node_modules/x/node_modules/lib:1.2.0
lock 'npm: another copy of the updated package by a major' false ECOSYSTEM=npm_and_yarn ALLOWED=patch,minor DEPENDENCY_NAMES=lib FROM_FILE="$work/n-named-from" HEAD_FILE="$work/n-named-major"
reason_has 'npm: the copy is named' 'lib 1.0.0 / 2.1.0 -> 3.0.0 is more than a minor update'
lock 'npm: another copy of the updated package by a minor' true ECOSYSTEM=npm_and_yarn ALLOWED=patch,minor DEPENDENCY_NAMES=lib FROM_FILE="$work/n-named-from" HEAD_FILE="$work/n-named-minor"
lock 'npm: ... but only patches allowed'                   false ECOSYSTEM=npm_and_yarn ALLOWED=patch DEPENDENCY_NAMES=lib FROM_FILE="$work/n-named-from" HEAD_FILE="$work/n-named-minor"
python3 - "$work" <<'PY'
import json, sys
w = sys.argv[1]
def lock(file, git_ref, branch_ref):
    json.dump({"lockfileVersion": 3, "packages": {
        "node_modules/lib": {"version": "2.1.5"},
        "node_modules/g": {"version": "1.0.0", "resolved": f"git+ssh://git@github.com/o/g.git#{git_ref}"},
        "node_modules/r": {"version": "1.0.0", "resolved": "https://registry.npmjs.org/r/-/r-1.0.0.tgz"}}}, open(f"{w}/{file}.npm", "w"))
    json.dump({"packages": [{"name": "a/pkg", "version": "1.2.1"},
                            {"name": "b/dep", "version": "dev-main", "source": {"reference": branch_ref}}],
               "packages-dev": []}, open(f"{w}/{file}.composer", "w"))
lock("ref1", "aaa", "abc")
lock("ref2", "bbb", "def")
PY
lock 'composer: a branch dependency moves to another commit' false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/ref1.composer" HEAD_FILE="$work/ref2.composer"
lock 'composer: a branch dependency stays on its commit'     true  DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/ref1.composer" HEAD_FILE="$work/ref1.composer"
lock 'npm: a git dependency moves to another commit'          false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/ref1.npm" HEAD_FILE="$work/ref2.npm"
lock 'npm: another package by a minor'      false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-from" HEAD_FILE="$work/n-minor"
lock 'npm: development-only'                false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=tool FROM_FILE="$work/n-from" HEAD_FILE="$work/n-dev"
echo '{"lockfileVersion": 1, "dependencies": {}}' > "$work/n-v1"
lock 'npm: lockfile v1 is not supported'    false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES=lib FROM_FILE="$work/n-v1" HEAD_FILE="$work/n-v1"

# ── no lock file to check, or it cannot be read ───────────────────────────────────────────────
lock 'github_actions: nothing to check'     true  ECOSYSTEM=github_actions DEPENDENCY_NAMES=actions/checkout
[ ! -s "$work/calls" ]; check 'github_actions makes no call' $? 'no gh call'
lock 'another ecosystem: left for a human'  false ECOSYSTEM=pip DEPENDENCY_NAMES=requests
lock 'no package-lock.json (yarn/pnpm)'     false ECOSYSTEM=npm_and_yarn FILE_FAIL=1 DEPENDENCY_NAMES=lib
lock 'the PR cannot be compared'            false COMPARE_FAIL=1 DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/c-from" HEAD_FILE="$work/c-patch"
echo 'not json' > "$work/garbage"
lock 'a lock file that is not JSON'         false DEPENDENCY_NAMES=a/pkg FROM_FILE="$work/garbage" HEAD_FILE="$work/c-patch"

# ── Comment ───────────────────────────────────────────────────────────────────────────────────
# comment <name> [VAR=value ...] - runs Comment; the body lands in $work/body.
comment() {
    local name=$1 rc
    shift
    : > "$work/calls"
    : > "$work/comments"
    rm -f "$work/body"
    env -i PATH="$work/bin:$PATH" GH_TOKEN=x REPO=o/r PR_URL=https://github.com/o/r/pull/1 PR_NUMBER=1 \
        ECOSYSTEM=composer DIRECTORY=/ DEPENDENCY_NAMES='laravel/framework' BASE=main BASE_SHA=B1 WORK_BRANCH=dev \
        REASON=$'symfony/console v8.1.12 -> v8.2.0 is more than a patch update\nsymfony/polyfill-deepclone is added (v1.43.2)' \
        PRODUCTION=true CALLS="$work/calls" COMMENTS="$work/comments" BODY="$work/body" \
        "$@" bash -e "$work/comment.sh" > "$work/log" 2>&1
    rc=$?
    check "$name: exits 0" "$rc" "exit $rc"
}
body_has() { grep -qF -- "$2" "$work/body"; check "$1" $? "the comment should contain: $2"; }
body_lacks() { ! grep -qF -- "$2" "$work/body"; check "$1" $? "the comment should not contain: $2"; }

comment 'high/critical in main' AUDIT=2
grep -qx new "$work/comments"; check 'a new comment is posted' $? 'gh pr comment'
body_has 'the comment carries the marker'     '<!-- dependabot-security-merge -->'
body_has 'the comment says not to merge it'    'Do not merge this PR as it is'
body_has 'the comment lists every reason'     '- symfony/polyfill-deepclone is added (v1.43.2)'
body_has 'the comment gives the command'      '`composer update laravel/framework -W --patch-only`'
body_has 'the comment names the work branch'  'in a branch from `dev`'
body_has 'high/critical: hotfix candidate'    'A hotfix candidate.'
grep -q 'composer audit --locked --no-dev' "$work/calls"; check 'the audit runs on the lock file of main' $? 'composer audit'
comment 'nothing high/critical in main' AUDIT=0
body_lacks 'no hotfix note without high/critical' 'hotfix'
body_lacks 'no "could not be checked" when it was' 'could not be checked'
comment 'the audit fails' AUDIT=fail
body_has 'a failed audit says so' 'could not be checked'
comment 'an earlier comment is updated' AUDIT=0 EXISTING_COMMENT=77
grep -qx patched "$work/comments"; check 'the earlier comment is edited, not repeated' $? 'PATCH issues/comments/77'
comment 'development-only: no audit' PRODUCTION=false ECOSYSTEM=npm_and_yarn DEPENDENCY_NAMES='minimatch' REASON='minimatch is a development-only dependency'
! grep -q -e 'audit' "$work/calls"; check 'no audit for a development-only dependency' $? 'no audit call'
body_has 'npm command' '`npm update minimatch`'
body_has 'npm update is not patch only' 'takes the newest version the ranges allow, not only a patch'

# npm: the command names the lowest version without an advisory. `lib` 2.1.0 is fixed in 2.1.5 by one
# advisory and in 2.1.6 by another, and 2.1.6 has one of its own, fixed in 2.2.0; `@s/tool` in 3.0.2.
base="$work/base"
adv="$work/advisories"
mkdir "$base" "$adv"
echo '{"dependencies": {"lib": "^2.0.0", "twice": "^1.0.0", "nofix": "^1.0.0"}, "devDependencies": {"@s/tool": "^3.0.0"}}' > "$base/package.json"
npm_lock "$base/package-lock.json" node_modules/lib:2.1.0 node_modules/@s/tool:3.0.0:dev node_modules/deep:1.0.0 node_modules/nofix:1.0.0 \
    node_modules/twice:1.0.0 node_modules/x/node_modules/twice:0.9.0 node_modules/x/node_modules/other-lib:1.0.0
advisory() { # advisory <pkg@version> [<pkg> <range> <fix|null> ...] - one advisory per triple, on top of earlier ones
    local file="$adv/${1//\//_}"
    shift
    [ -f "$file" ] || echo '[]' > "$file"
    while [ $# -gt 0 ]; do
        jq --arg p "$1" --arg r "$2" --arg f "$3" '. + [{vulnerabilities: [
            {package: {name: "\($p)-fork"}, vulnerable_version_range: "< 99.0.0", first_patched_version: "99.0.0"},
            {package: {name: $p}, vulnerable_version_range: ">= 9.0.0-beta.1, < 9.0.4", first_patched_version: "9.0.4"},
            {package: {name: $p}, vulnerable_version_range: $r, first_patched_version: (if $f == "null" then null else $f end)}]}]' "$file" > "$file.new"
        mv "$file.new" "$file"
        shift 3
    done
}
advisory lib@2.1.0 lib '>= 2.0.0, < 2.1.5' 2.1.5 lib '< 2.1.6' 2.1.6
advisory lib@2.1.6 lib '= 2.1.6' 2.2.0
advisory @s/tool@3.0.0 @s/tool '>= 3.0.0, < 3.0.2' 3.0.2
advisory deep@1.0.0 deep '< 1.0.1' 1.0.1
advisory twice@1.0.0 twice '< 1.0.1' 1.0.1
advisory nofix@1.0.0 nofix '< 1.0.1' 1.0.1 nofix '<= 1.0.0' null
npm=(ECOSYSTEM=npm_and_yarn BASE_DIR="$base" ADVISORIES="$adv" AUDIT=0)

comment 'npm: the lowest fixed version' "${npm[@]}" DEPENDENCY_NAMES=lib
body_has 'npm: over all advisories, and the next ones' '`npm install lib@2.2.0` (the lowest version without a known advisory; if that is a newer minor or major, decide whether to take it), run'
body_lacks 'npm: no npm update then' 'npm update'
comment 'npm: a scoped development-only package' "${npm[@]}" PRODUCTION=false DEPENDENCY_NAMES=@s/tool
body_has 'npm: scoped name' '`npm install @s/tool@3.0.2`'
comment 'npm: a direct and a transitive package' "${npm[@]}" DEPENDENCY_NAMES='lib, deep'
body_has 'npm: both commands' '`npm install lib@2.2.0 && npm update deep`'
body_has 'npm: both hints' 'decide whether to take it; `npm update` takes'
comment 'npm: two copies of the package' "${npm[@]}" DEPENDENCY_NAMES=twice
body_has 'npm: two copies stay with npm update' '`npm update twice`'
comment 'npm: an advisory without a fix' "${npm[@]}" DEPENDENCY_NAMES=nofix
body_has 'npm: no fix stays with npm update' '`npm update nofix`'
comment 'npm: no advisory found' "${npm[@]}" ADVISORIES="$base" DEPENDENCY_NAMES=lib
body_has 'npm: nothing known stays with npm update' '`npm update lib`'
comment 'npm: the advisories cannot be read' "${npm[@]}" ADVISORIES= DEPENDENCY_NAMES=lib
body_has 'npm: no answer stays with npm update' '`npm update lib`'
comment 'npm: the files cannot be read' "${npm[@]}" FILE_FAIL=1 DEPENDENCY_NAMES=lib
body_has 'npm: no files stays with npm update' '`npm update lib`'
comment 'composer keeps its command' AUDIT=0 ADVISORIES="$adv"
body_has 'composer: patch releases' '(patch releases where possible;'
! grep -q '/advisories' "$work/calls"; check 'composer asks for no advisories' $? 'no /advisories call'
comment 'left by Decide (a major)' AUDIT=0 REASON='a major update, and only [patch,minor] are merged automatically'
body_has 'a Decide reason is commented too' '- a major update, and only [patch,minor] are merged automatically'

echo "lock.test.sh: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
