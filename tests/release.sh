#!/bin/sh
#
# Test scripts/release's decisions, with stub git and gh that hold the
# remote's tags and releases in files and log the changes they are asked
# to make. Nothing touches the network.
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
case "$1 $2" in
    "api "*)
        [ "$(cat "$STUB/api_rc")" = 0 ] || { echo "HTTP 401: Bad credentials" >&2; exit 1; }
        cat "$STUB/releases" ;;
    "release create")
        echo "gh $*" >> "$STUB/calls"
        [ "$(cat "$STUB/create_rc")" = 0 ] || exit 1
        jq --arg t "$3" '. + [{tag_name: $t, draft: false, assets: []}]' \
            "$STUB/releases" > "$STUB/r.tmp" && mv "$STUB/r.tmp" "$STUB/releases" ;;
    "release upload")
        echo "gh release upload $3 $(basename "$4")" >> "$STUB/calls"
        [ "$(cat "$STUB/upload_rc")" = 0 ] || exit 1
        jq --arg t "$3" --arg n "$(basename "$4")" \
            'map(if .tag_name == $t then .assets += [{name: $n, state: "uploaded"}] else . end)' \
            "$STUB/releases" > "$STUB/r.tmp" && mv "$STUB/r.tmp" "$STUB/releases" ;;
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
STUB=$work/stub
export PATH GITHUB_REPOSITORY GITHUB_SHA STUB

# reset: no tags, no releases, every call succeeds
reset() {
    rm -rf "$STUB"
    mkdir "$STUB"
    : > "$STUB/tags"
    : > "$STUB/calls"
    echo '[]' > "$STUB/releases"
    for f in tags_rc api_rc push_rc create_rc upload_rc; do echo 0 > "$STUB/$f"; done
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

reset; echo 1 > "$STUB/api_rc"
run publish 0.01 $HEAD $ASSETS
expect_fail "publish with failing lookup" "cannot list the releases"

reset
run publish 0.01 $HEAD "$work/files/missing.zip"
expect_fail "publish a missing file" "not found"
calls "publish a missing file" < /dev/null

# ------------------------------------------------------------------

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
