#!/usr/bin/env bash
#
# Checks the "Back-merge" step of .github/workflows/dependabot-security-merge.yml: after a security
# update was merged into the base branch (main), the branch work is based on (dev) is brought up to
# date - a fast-forward, else a merge commit - and anything that cannot be done only warns.
#
# The step's script is lifted out of the workflow and run as Actions runs a `run:` block (bash -e)
# with `gh` stubbed, so nothing here touches GitHub. The stub answers like gh does: on an HTTP error
# it exits 1 and writes "gh: <message> (HTTP <code>)" to stderr.
#
#   tests/dependabot-security-merge/back-merge.test.sh
#
# Needs bash and python3 with PyYAML.

set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
workflow="$here/../../.github/workflows/dependabot-security-merge.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 - "$workflow" > "$work/back-merge.sh" <<'PY'
import sys
import yaml

steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["merge"]["steps"]
print(next(step for step in steps if step.get("id") == "back-merge")["run"])
PY

mkdir "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Every call is logged to $CALLS. Behaviour from the environment:
#   BASE_SHA               the PR's merge commit; PR_STATE its state (MERGED, or OPEN when only queued)
#   TARGET_SHA             head of dev (empty = the branch does not exist)
#   REF_ERROR              any value: reading the PR or the ref fails with HTTP 500
#   PATCH                  ok | nonff | workflow       (the fast-forward)
#   MERGE                  201 | 204 | 409 | workflow | 500  (POST /merges)
echo "$*" >> "$CALLS"
fail() { echo "{\"message\":\"$1\"}"; echo "gh: $1 (HTTP $2)" >&2; exit 1; }
case "$*" in
    "pr view https://github.com/o/r/pull/1 --json state,mergeCommit --jq select(.state == \"MERGED\") | .mergeCommit.oid")
        [ -z "${REF_ERROR:-}" ] || fail 'Server Error' 500
        [ "${PR_STATE:-MERGED}" != MERGED ] || echo "$BASE_SHA" ;;
    "api repos/o/r/git/ref/heads/dev --jq .object.sha")
        [ -z "${REF_ERROR:-}" ] || fail 'Server Error' 500
        [ -n "$TARGET_SHA" ] || fail 'Not Found' 404
        echo "$TARGET_SHA" ;;
    "api -X PATCH repos/o/r/git/refs/heads/dev -f sha=$BASE_SHA -F force=false")
        case "$PATCH" in
            ok) echo '{}' ;;
            nonff) fail 'Update is not a fast forward' 422 ;;
            workflow) fail 'refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission' 422 ;;
        esac ;;
    "api -i -X POST repos/o/r/merges -f base=dev -f head=$BASE_SHA -f commit_message="*)
        case "$MERGE" in
            201) printf 'HTTP/2.0 201 Created\nContent-Type: application/json\n\n{"sha":"m"}\n' ;;
            204) printf 'HTTP/2.0 204 No Content\n\n' ;;
            409) fail 'Merge conflict' 409 ;;
            workflow) fail 'refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission' 403 ;;
            500) fail 'Server Error' 500 ;;
        esac ;;
    "pr comment https://github.com/o/r/pull/1 --body "*) echo comment >> "$COMMENTS" ;;
    *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$work/bin/gh"

passed=0
failed=0

# expect <name> <outcome> [VAR=value ...]
#   outcome: ff | merged | contains | same | skip | warn  (what the step must have done)
expect() {
    local name=$1 want=$2 rc ok=true
    shift 2
    : > "$work/calls"
    : > "$work/comments"

    env -i PATH="$work/bin:$PATH" GH_TOKEN=x PR_URL=https://github.com/o/r/pull/1 REPO=o/r BASE=main TARGET=dev \
        BASE_SHA=b1 TARGET_SHA=d1 PATCH=nonff MERGE=201 CALLS="$work/calls" COMMENTS="$work/comments" \
        "$@" bash -e "$work/back-merge.sh" > "$work/log" 2>&1
    rc=$?

    [ "$rc" -eq 0 ] || ok=false   # the step never fails the job
    case "$want" in
        ff)       grep -q 'fast-forwarded' "$work/log" && ! grep -q merges "$work/calls" || ok=false ;;
        merged)   grep -q 'merged into dev' "$work/log" || ok=false ;;
        contains) grep -q 'already contains' "$work/log" || ok=false ;;
        same)     grep -q 'already at' "$work/log" && ! grep -q PATCH "$work/calls" || ok=false ;;
        skip)     ! grep -q -e PATCH -e merges "$work/calls" || ok=false ;;
    esac
    if [ "$want" = warn ]; then
        grep -q '^::warning::dev was not brought up to date' "$work/log" && [ -s "$work/comments" ] || ok=false
    else
        ! grep -q '::warning::' "$work/log" && [ ! -s "$work/comments" ] || ok=false
    fi

    if [ "$ok" = true ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL: $name - expected $want (exit $rc)"
        sed 's/^/    | /' "$work/log" "$work/calls"
    fi
}

expect 'dev has nothing of its own: fast-forward'      ff       PATCH=ok
expect 'dev has commits of its own: merge commit'      merged   PATCH=nonff MERGE=201
expect 'dev already contains main'                     contains PATCH=nonff MERGE=204
expect 'dev is already at main'                        same     TARGET_SHA=b1
expect 'merge conflict: warn, do not fail'             warn     PATCH=nonff MERGE=409
grep -q 'conflicts' "$work/log" || { failed=$((failed + 1)); echo 'FAIL: the conflict warning should say so'; }
expect 'workflow files: refused, warn'                 warn     PATCH=workflow MERGE=workflow
grep -q 'workflows' "$work/log" || { failed=$((failed + 1)); echo 'FAIL: the refusal should name .github/workflows'; }
expect 'other refusal: warn'                           warn     PATCH=nonff MERGE=500
expect 'a ref cannot be read: warn'                    warn     REF_ERROR=1
expect 'PR only queued, not merged: warn'              warn     PR_STATE=OPEN
expect 'dev does not exist: skip quietly'              skip     TARGET_SHA=
expect 'back-merge branch is the base branch: skip'    skip     TARGET=main

echo "back-merge.test.sh: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
