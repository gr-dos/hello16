#!/bin/sh
#
# Test scripts/release's decisions, with stub git and gh that hold the
# remote's tags and releases in files and log the changes they are asked
# to make, and the Plan step of .github/workflows/release.yml run as
# Actions runs it. Nothing touches the network.
#
# Usage: tests/release.sh
# Needs jq.

set -u

top=$(cd "$(dirname "$0")/.." && pwd)
release=$top/scripts/release
work=$(mktemp -d "${TMPDIR:-/tmp}/hellorel.XXXXXX")
pass=0
fail=0
LC_ALL=C
export LC_ALL
trap 'rm -rf "$work"' EXIT

HEAD=1111111111111111111111111111111111111111
TAGGED=2222222222222222222222222222222222222222
TAGOBJ=3333333333333333333333333333333333333333

# ------------------------------------------------------------------
# stubs

mkdir "$work/bin"
cat > "$work/bin/git" <<'EOS'
#!/bin/sh
case $1 in
    ls-remote)
        [ "$(cat "$STUB/tags_rc")" = 0 ] || { echo "fatal: unable to access" >&2; exit 128; }
        cat "$STUB/tags" ;;
    push)
        echo "git $*" >> "$STUB/calls"
        [ "$(cat "$STUB/push_rc")" = 0 ] || exit 1
        sha=${3%%:*}
        ref=${3#*:}
        printf '%s\t%s\n' "$sha" "$ref" >> "$STUB/tags" ;;
    *)  echo "unexpected git $*" >&2; exit 99 ;;
esac
EOS
cat > "$work/bin/gh" <<'EOS'
#!/bin/sh
# lagged: after a create or upload, the next $(cat $STUB/lag) listings
# still show the releases as they were before it, as GitHub's can.
lagged() {
    cp "$STUB/releases" "$STUB/before"
    cp "$STUB/lag" "$STUB/lagleft"
}
# after CMD: apply the jq filter in $STUB/after_CMD, if any, to the
# releases: something else changing them behind the script's back.
after() {
    [ -f "$STUB/after_$1" ] || return 0
    jq "$(cat "$STUB/after_$1")" "$STUB/releases" > "$STUB/r.tmp" &&
        mv "$STUB/r.tmp" "$STUB/releases"
}
case "$1 $2" in
    "api "*)
        [ "$(cat "$STUB/api_rc")" = 0 ] || { echo "HTTP 401: Bad credentials" >&2; exit 1; }
        n=$(cat "$STUB/lagleft")
        if [ "$n" -gt 0 ]; then
            echo $((n - 1)) > "$STUB/lagleft"
            cat "$STUB/before"
        else
            cat "$STUB/releases"
        fi ;;
    "release create")
        echo "gh $*" >> "$STUB/calls"
        [ "$(cat "$STUB/create_rc")" = 0 ] || exit 1
        lagged
        jq --arg t "$3" '. + [{tag_name: $t, draft: false, assets: []}]' \
            "$STUB/releases" > "$STUB/r.tmp" && mv "$STUB/r.tmp" "$STUB/releases"
        # retag: someone moves the tag as the release is created
        [ ! -f "$STUB/retag" ] || cp "$STUB/retag" "$STUB/tags"
        after create ;;
    "release upload")
        n=$(basename "$4")
        echo "gh release upload $3 $n" >> "$STUB/calls"
        [ "$(cat "$STUB/upload_rc")" = 0 ] || exit 1
        [ "$(cat "$STUB/upload_fail")" != "$n" ] || exit 1
        lagged
        jq --arg t "$3" --arg n "$n" \
            'map(if .tag_name == $t then .assets += [{name: $n, state: "uploaded"}] else . end)' \
            "$STUB/releases" > "$STUB/r.tmp" && mv "$STUB/r.tmp" "$STUB/releases"
        after upload ;;
    *)  echo "unexpected gh $*" >&2; exit 99 ;;
esac
EOS
chmod +x "$work/bin/git" "$work/bin/gh"

mkdir "$work/files" "$work/files/asm"
: > "$work/files/hello.exe"
: > "$work/files/asm/hello.com"
ASSETS="$work/files/hello.exe $work/files/asm/hello.com"

PATH=$work/bin:$PATH
GITHUB_REPOSITORY=gr-dos/hello16
GITHUB_SHA=$HEAD
GITHUB_REF=refs/heads/main
STUB=$work/stub
RELEASE_WAIT=0
export PATH GITHUB_REPOSITORY GITHUB_SHA GITHUB_REF STUB RELEASE_WAIT

# reset: no tags, no releases, every call succeeds
reset() {
    rm -rf "$STUB"
    mkdir "$STUB"
    : > "$STUB/tags"
    : > "$STUB/calls"
    echo '[]' > "$STUB/releases"
    for f in tags_rc api_rc push_rc create_rc upload_rc; do echo 0 > "$STUB/$f"; done
    : > "$STUB/upload_fail"
    echo 0 > "$STUB/lag"
    echo 0 > "$STUB/lagleft"
}

tag()     { printf '%s\trefs/tags/%s\n' "$2" "$1" >> "$STUB/tags"; }
atag()    { printf '%s\trefs/tags/%s\n%s\trefs/tags/%s^{}\n' "$TAGOBJ" "$1" "$2" "$1" >> "$STUB/tags"; }
# rel TAG DRAFT ASSET:STATE...
rel() {
    t=$1 d=$2
    shift 2
    a='[]'
    for x; do
        a=$(echo "$a" | jq --arg n "${x%%:*}" --arg s "${x#*:}" '. + [{name: $n, state: $s}]')
    done
    jq --arg t "$t" --argjson d "$d" --argjson a "$a" \
        '. + [{tag_name: $t, draft: $d, assets: $a}]' "$STUB/releases" > "$STUB/r.tmp"
    mv "$STUB/r.tmp" "$STUB/releases"
}

# Split the releases into pages, as gh api --paginate prints them:
# newpage ends a page and starts the next; paged ends the last one.
newpage() { cat "$STUB/releases" >> "$STUB/pages"; echo '[]' > "$STUB/releases"; }
paged()   { cat "$STUB/releases" >> "$STUB/pages"; mv "$STUB/pages" "$STUB/releases"; }

# assets TAG: the names of TAG's assets, in upload order
assets() { jq -r -s --arg t "$1" '(add // [])[] | select(.tag_name == $t) | .assets[].name' "$STUB/releases"; }

ok()     { pass=$((pass + 1)); }
not_ok() { echo "FAIL: $*"; fail=$((fail + 1)); }

# run plan|publish ARGS...: sets rc and out
run() {
    out=$(sh "$release" "$@" 2> "$work/err")
    rc=$?
}

# expect_ok NAME WANT-OUTPUT / expect_fail NAME PATTERN
expect_ok() {
    if [ "$rc" = 0 ] && [ "$out" = "$2" ]; then
        ok
    else
        not_ok "$1: rc $rc, output '$out'"
        sed 's/^/    /' "$work/err"
    fi
}
expect_fail() {
    if [ "$rc" != 0 ] && grep -q "$2" "$work/err"; then
        ok
    else
        not_ok "$1: rc $rc, expected failure matching '$2'"
        sed 's/^/    /' "$work/err"
    fi
}
# calls NAME < expected-calls (changes made, in order)
calls() {
    cat > "$work/want"
    if cmp -s "$work/want" "$STUB/calls"; then
        ok
    else
        not_ok "$1: calls differ"
        diff "$work/want" "$STUB/calls" | sed 's/^/    /'
    fi
}

# ------------------------------------------------------------------
# plan

reset
run plan 0.01 $ASSETS
expect_ok "new version" "action=publish
commit=$HEAD"

reset; tag v0.01 $TAGGED
run plan 0.01 $ASSETS
expect_ok "tag without release builds the tagged commit" "action=publish
commit=$TAGGED"

reset; atag v0.01 $TAGGED
run plan 0.01 $ASSETS
expect_ok "annotated tag is peeled" "action=publish
commit=$TAGGED"

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded
run plan 0.01 $ASSETS
expect_ok "release missing an asset" "action=publish
commit=$TAGGED"

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded hello.com:uploaded
run plan 0.01 $ASSETS
expect_ok "complete release is skipped" "action=skip"

reset; tag v0.0 $TAGGED; tag v0.011 $TAGGED; rel v0.02 false
run plan 0.01 $ASSETS
expect_ok "other tags and releases are ignored" "action=publish
commit=$HEAD"

reset; echo 1 > "$STUB/tags_rc"
run plan 0.01 $ASSETS
expect_fail "tag lookup failure is not absence" "cannot list the tags"

reset; echo 1 > "$STUB/api_rc"
run plan 0.01 $ASSETS
expect_fail "release lookup failure is not absence" "cannot list the releases"

reset; rel v0.01 true
run plan 0.01 $ASSETS
expect_fail "draft release" "draft release"

reset; tag v0.01 $TAGGED; rel v0.01 false; rel v0.01 false
run plan 0.01 $ASSETS
expect_fail "two releases" "more than one release"

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:starter
run plan 0.01 $ASSETS
expect_fail "half-uploaded asset" "not uploaded"

reset; rel v0.01 false hello.exe:uploaded hello.com:uploaded
run plan 0.01 $ASSETS
expect_fail "published release without a tag" "release but no tag"

reset; tag v0.01 $TAGGED; rel v0.02 false; newpage; rel v0.03 false; newpage
rel v0.01 false hello.exe:uploaded hello.com:uploaded; paged
run plan 0.01 $ASSETS
expect_ok "release on a later page is found" "action=skip"

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded; newpage
rel v0.01 false hello.exe:uploaded; paged
run plan 0.01 $ASSETS
expect_fail "releases on two pages are two releases" "more than one release"

reset; GITHUB_REF=refs/heads/graham/x
run plan 0.01 $ASSETS
GITHUB_REF=refs/heads/main
expect_fail "plan off main" "only from main"

# ------------------------------------------------------------------
# publish

reset
run publish 0.01 $HEAD $ASSETS
expect_ok "publish new" ""
calls "publish new" <<EOS
git push origin $HEAD:refs/tags/v0.01
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS

reset; tag v0.01 $TAGGED
run publish 0.01 $TAGGED $ASSETS
expect_ok "publish after tag only" ""
calls "publish after tag only" <<EOS
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded
run publish 0.01 $TAGGED $ASSETS
expect_ok "publish uploads only the missing asset" ""
calls "publish uploads only the missing asset" <<EOS
gh release upload v0.01 hello.com
EOS

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded hello.com:uploaded
run publish 0.01 $TAGGED $ASSETS
expect_ok "publish of a complete release changes nothing" ""
calls "publish of a complete release changes nothing" < /dev/null

reset; tag v0.01 $TAGGED
run publish 0.01 $HEAD $ASSETS
expect_fail "tag at another commit is not moved" "not moving it"
calls "tag at another commit is not moved" < /dev/null

reset; echo 1 > "$STUB/push_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "failed tag push stops" "cannot create tag"
calls "failed tag push stops" <<EOS
git push origin $HEAD:refs/tags/v0.01
EOS

reset; echo 1 > "$STUB/upload_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "failed upload fails" "cannot upload hello.exe"

# ...and the next run picks up where that one stopped
echo 0 > "$STUB/upload_rc"
: > "$STUB/calls"
run plan 0.01 $ASSETS
expect_ok "retry after failed upload is planned" "action=publish
commit=$HEAD"
run publish 0.01 $HEAD $ASSETS
expect_ok "retry after failed upload" ""
calls "retry after failed upload" <<EOS
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS
run plan 0.01 $ASSETS
expect_ok "then the release is complete" "action=skip"

# Refused states change nothing, the tag included.

reset; echo 1 > "$STUB/api_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with failing release lookup" "cannot list the releases"
calls "publish with failing release lookup" < /dev/null

reset; echo 1 > "$STUB/tags_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with failing tag lookup" "cannot list the tags"
calls "publish with failing tag lookup" < /dev/null

reset; rel v0.01 true
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with a draft and no tag" "draft release"
calls "publish with a draft and no tag" < /dev/null

reset; tag v0.01 $TAGGED; rel v0.01 true
run publish 0.01 $TAGGED $ASSETS
expect_fail "publish with a draft" "draft release"
calls "publish with a draft" < /dev/null

reset; tag v0.01 $TAGGED; rel v0.01 false; rel v0.01 false
run publish 0.01 $TAGGED $ASSETS
expect_fail "publish with two releases" "more than one release"
calls "publish with two releases" < /dev/null

reset; rel v0.01 false; newpage; rel v0.01 false; paged
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with two releases on two pages and no tag" "more than one release"
calls "publish with two releases on two pages and no tag" < /dev/null

reset; tag v0.01 $TAGGED; rel v0.01 false hello.exe:uploaded hello.com:open
run publish 0.01 $TAGGED $ASSETS
expect_fail "publish with an unfinished asset" "hello.com of v0.01 is 'open'"
calls "publish with an unfinished asset" < /dev/null

reset; rel v0.01 false hello.exe:uploaded
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with a release but no tag" "release but no tag"
calls "publish with a release but no tag" < /dev/null

reset; GITHUB_REF=refs/heads/graham/x
run publish 0.01 $HEAD $ASSETS
GITHUB_REF=refs/heads/main
expect_fail "publish off main" "only from main"
calls "publish off main" < /dev/null

# Failed release creation, then recovery from the tag it left.

reset; echo 1 > "$STUB/create_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "failed release creation fails" "cannot create release"
calls "failed release creation fails" <<EOS
git push origin $HEAD:refs/tags/v0.01
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
EOS
echo 0 > "$STUB/create_rc"
: > "$STUB/calls"
GITHUB_SHA=$TAGGED
run plan 0.01 $ASSETS
GITHUB_SHA=$HEAD
expect_ok "retry after failed creation builds the tagged commit" "action=publish
commit=$HEAD"
run publish 0.01 $HEAD $ASSETS
expect_ok "retry after failed creation" ""
calls "retry after failed creation" <<EOS
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS
run plan 0.01 $ASSETS
expect_ok "then that release is complete" "action=skip"

# Failed upload of the second asset, then recovery that keeps the first.

reset; echo hello.com > "$STUB/upload_fail"
run publish 0.01 $HEAD $ASSETS
expect_fail "failed second upload fails" "cannot upload hello.com"
: > "$STUB/upload_fail"
: > "$STUB/calls"
run publish 0.01 $HEAD $ASSETS
expect_ok "retry after failed second upload" ""
calls "retry after failed second upload" <<EOS
gh release upload v0.01 hello.com
EOS
if [ "$(assets v0.01)" = "hello.exe
hello.com" ]; then ok; else not_ok "retry keeps the first asset: $(assets v0.01)"; fi

# A release on a later page gets only its missing asset.

reset; tag v0.01 $TAGGED; rel v0.02 false; newpage; rel v0.01 false hello.exe:uploaded; paged
run publish 0.01 $TAGGED $ASSETS
expect_ok "publish to a release on a later page" ""
calls "publish to a release on a later page" <<EOS
gh release upload v0.01 hello.com
EOS
run plan 0.01 $ASSETS
expect_ok "then the paged release is complete" "action=skip"

# The state found at the end is checked as a whole.

reset; echo 'map(.draft = true)' > "$STUB/after_upload"
run publish 0.01 $HEAD $ASSETS
expect_fail "release turned draft by the end" "draft release"

reset; echo '[]' > "$STUB/after_upload"
run publish 0.01 $HEAD $ASSETS
expect_fail "release gone by the end" "no release after publishing"

reset; echo '. + .' > "$STUB/after_upload"
run publish 0.01 $HEAD $ASSETS
expect_fail "release duplicated by the end" "more than one release"

reset; echo 'map(.assets = [])' > "$STUB/after_upload"
run publish 0.01 $HEAD $ASSETS
expect_fail "assets gone by the end" "still missing after upload"

reset; echo '[]' > "$STUB/after_create"
run publish 0.01 $HEAD $ASSETS
expect_fail "release not there after creating it" "was not created"

# GitHub's list of releases lagging a create or an upload. publish looks
# six times in all (waiting 1, 2, 4, 8, 16 s between looks; no time
# here), so a lag of five listings is waited out and one of six is not.

reset; echo 5 > "$STUB/lag"
run publish 0.01 $HEAD $ASSETS
expect_ok "publish waits out a lagging release list" ""
calls "publish waits out a lagging release list" <<EOS
git push origin $HEAD:refs/tags/v0.01
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS
if grep -q 'not listed yet' "$work/err"; then ok; else not_ok "lag: no 'not listed yet' message"; fi
run plan 0.01 $ASSETS
expect_ok "then the lagged release is complete" "action=skip"

reset; echo 6 > "$STUB/lag"
run publish 0.01 $HEAD $ASSETS
expect_fail "a release list that lags too long fails" "was not created"
calls "a release list that lags too long fails" <<EOS
git push origin $HEAD:refs/tags/v0.01
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
EOS

# What such a failure leaves (as crttest16's v0.01 run did): tag and
# release made, nothing uploaded. The next run uploads the assets and
# nothing else.
echo 0 > "$STUB/lag"; echo 0 > "$STUB/lagleft"; : > "$STUB/calls"
run plan 0.01 $ASSETS
expect_ok "after a lagged creation, the retry is planned" "action=publish
commit=$HEAD"
run publish 0.01 $HEAD $ASSETS
expect_ok "after a lagged creation, the retry uploads" ""
calls "after a lagged creation, the retry uploads" <<EOS
gh release upload v0.01 hello.exe
gh release upload v0.01 hello.com
EOS

# The tag moving to another commit while publish waits for the release
# to be listed, with and without a lag: nothing is uploaded.
for lag in 0 3; do
    reset; echo $lag > "$STUB/lag"
    printf '%s\trefs/tags/v0.01\n' $TAGGED > "$STUB/retag"
    run publish 0.01 $HEAD $ASSETS
    expect_fail "tag moved after creating the release (lag $lag)" "v0.01 is at '$TAGGED', not $HEAD"
    calls "tag moved after creating the release (lag $lag)" <<EOS
git push origin $HEAD:refs/tags/v0.01
gh release create v0.01 --verify-tag --title v0.01 --generate-notes
EOS
done

reset; tag v0.01 $TAGGED; rel v0.01 false; echo 5 > "$STUB/lag"
run publish 0.01 $TAGGED $ASSETS
expect_ok "publish waits out a list lagging an upload" ""

reset; tag v0.01 $TAGGED; rel v0.01 false; echo 6 > "$STUB/lag"
run publish 0.01 $TAGGED $ASSETS
expect_fail "a list lagging an upload too long fails" "still missing after upload"

reset
run publish 0.01 $HEAD "$work/files/missing.zip"
expect_fail "publish a missing file" "not found"
calls "publish a missing file" < /dev/null

# ------------------------------------------------------------------
# the workflow's Plan step, run as Actions runs it

workflow=$top/.github/workflows/release.yml

# step_run STEP-NAME: the run: script of that step of $workflow
step_run() {
    awk -v name="$1" '
        $0 ~ "^ *- name: " name "$" { step = 1; next }
        step && /^ *- / && !run  { exit }
        step && /^ *run: [|]$/   { run = 1; match($0, /^ */); ind = RLENGTH; next }
        run && /^ *$/            { print ""; next }
        run { match($0, /^ */); if (RLENGTH <= ind) exit; print substr($0, ind + 3) }
    ' "$workflow"
}

step_run Plan > "$work/plan-step"
if grep -q 'scripts/release' "$work/plan-step"; then ok; else not_ok "Plan step not found in $workflow"; fi

# The job runs every step with bash -eo pipefail.
if grep -q '^        shell: bash$' "$workflow"; then ok; else not_ok "release job does not use shell: bash"; fi

mkdir -p "$work/wf/scripts" "$work/wf/tmp"
cp "$release" "$work/wf/scripts/release"
echo 0.01 > "$work/wf/VERSION"

# step SHELL...: run the Plan step in $work/wf; sets rc and output
step() {
    : > "$work/wf/out"
    (cd "$work/wf" && RUNNER_TEMP=$work/wf/tmp GITHUB_OUTPUT=$work/wf/out \
        "$@" "$work/plan-step") > /dev/null 2> "$work/err"
    rc=$?
    output=$(cat "$work/wf/out")
}

# Both the shell the job asks for and Actions' default bash, in case
# the defaults are ever dropped.
for sh in "bash --noprofile --norc -eo pipefail" "bash -e"; do
    reset
    step $sh
    if [ "$rc" = 0 ] && [ "$output" = "version=0.01
action=publish
commit=$HEAD" ]; then ok; else not_ok "Plan step ($sh): rc $rc, output '$output'"; fi

    reset; echo 1 > "$STUB/api_rc"
    step $sh
    if [ "$rc" != 0 ] && ! grep -q '^action=' "$work/wf/out" &&
        grep -q 'cannot list the releases' "$work/err"
    then ok; else not_ok "Plan step ($sh) with failing lookup: rc $rc, output '$output'"; fi

    reset; rel v0.01 true
    step $sh
    if [ "$rc" != 0 ] && ! grep -q '^action=' "$work/wf/out"
    then ok; else not_ok "Plan step ($sh) with a draft: rc $rc, output '$output'"; fi

    reset; GITHUB_REF=refs/heads/graham/x
    step $sh
    GITHUB_REF=refs/heads/main
    if [ "$rc" != 0 ] && ! grep -q '^action=' "$work/wf/out" &&
        grep -q 'only from main' "$work/err"
    then ok; else not_ok "Plan step ($sh) off main: rc $rc, output '$output'"; fi
done

# ------------------------------------------------------------------

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
