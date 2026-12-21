#!/bin/sh
set -eu

# Offline entrypoint regression test. Requires git and jq; no Docker daemon.
repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' 0
trap 'exit 1' HUP INT TERM

# Relocate the production entrypoint's absolute paths into a disposable tree.
sed -e "s|/usr/local/apache2|$tmp/apache|g" -e "s|/root/.cache/git|$tmp/git-cache|g" \
    "${INIT_SCRIPT:-$repo_root/init.sh}" > "$tmp/init.sh"
export HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/bin" "$tmp/upstream/js" "$tmp/upstream/homebrew"
printf '%s\n' '{"version":"2.0.0"}' > "$tmp/upstream/package.json"
printf '%s\n' 'globalThis.IS_DEPLOYED = undefined;' > "$tmp/upstream/js/utils.js"
printf '%s\n' '{"toImport":[]}' > "$tmp/upstream/homebrew/index.json"
touch "$tmp/upstream/.new-dotfile"
git -C "$tmp/upstream" init -q
git -C "$tmp/upstream" add .
git -C "$tmp/upstream" -c user.email=test@example.invalid -c user.name=Test commit -qm fixture

cat > "$tmp/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' '{"tag_name":"v2.0.0"}'
EOF
cat > "$tmp/bin/npm" <<'EOF'
#!/bin/sh
set -eu
case "$1" in
    -v) echo mock-npm ;;
    ci)
        mkdir node_modules
        test -n "${npm_config_cache:-}"
        mkdir -p "$npm_config_cache"
        touch "$npm_config_cache/mock-download"
        ;;
    audit) : ;;
    run)
        [ "${FAIL_BUILD:-0}" = 0 ] || exit 17
        printf '%s\n' built > sw.js
        ;;
    *) exit 2 ;;
esac
EOF
cat > "$tmp/bin/httpd-foreground" <<'EOF'
#!/bin/sh
touch "$STARTED"
[ "${STOP_AT_HTTPD:-0}" = 0 ] || exit 99
EOF
for name in adduser addgroup chown node; do
    printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$name"
done
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
export DL_LINK="file://$tmp/upstream" OFFLINE_MODE=FALSE IMG=FALSE SEO_OPTION=FALSE NPM_AUDIT_FORCE_FIX=FALSE
export STARTED="$tmp/apache-started"
apache="$tmp/apache"
htdocs="$apache/htdocs"

reset_fixture() {
    rm -rf -- "$apache" "$STARTED"
    mkdir -p "$htdocs" "$apache/conf" "$apache/logs"
    printf 'User daemon\nGroup daemon\n' > "$apache/conf/httpd.conf"
}

add_custom_homebrew() {
    mkdir -p "$htdocs/homebrew"
    printf '%s\n' '{"toImport":["Custom Brew.json"]}' > "$tmp/custom-index"
    printf '%s\n' '{"sentinel":true}' > "$tmp/custom-brew"
    cp "$tmp/custom-index" "$htdocs/homebrew/index.json"
    cp "$tmp/custom-brew" "$htdocs/homebrew/Custom Brew.json"
    touch "$htdocs/homebrew/.keep"
}

assert_homebrew() {
    cmp "$tmp/custom-index" "$htdocs/homebrew/index.json"
    cmp "$tmp/custom-brew" "$htdocs/homebrew/Custom Brew.json"
    test -f "$htdocs/homebrew/.keep"
}

run_ok() {
    rm -f -- "$STARTED"
    sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1 || { cat "$tmp/startup.log" >&2; exit 1; }
    test -f "$STARTED"
    test -z "$(find "$apache" -maxdepth 1 -name '.5etools-build.*' -print)"
    test ! -e "$htdocs/npm-cache"
    test ! -e "$HOME/.npm"
}

reset_fixture
add_custom_homebrew
printf '%s\n' '{"version":"1.0.0"}' > "$htdocs/package.json"
touch "$htdocs/stale file" "$htdocs/.stale"
ln -s missing "$htdocs/..stale-link"
run_ok
assert_homebrew
test "$(jq -r .version "$htdocs/package.json")" = 2.0.0
test -f "$htdocs/.new-dotfile"
test -f "$htdocs/sw.js"
test ! -e "$htdocs/stale file"
test ! -e "$htdocs/.stale"
test ! -L "$htdocs/..stale-link"
test ! -e "$htdocs/.git"
test ! -e "$htdocs/node_modules"
printf '%s\n' 'PASS: version update preserves local homebrew and replaces stale files'

# A same-version restart must not call npm, even if a build would fail.
FAIL_BUILD=1 run_ok
assert_homebrew
printf '%s\n' 'PASS: same-version restart skips rebuild'

reset_fixture
add_custom_homebrew
run_ok
assert_homebrew
printf '%s\n' 'PASS: rebuild with no package.json preserves local homebrew'

reset_fixture
run_ok
cmp "$tmp/upstream/homebrew/index.json" "$htdocs/homebrew/index.json"
printf '%s\n' 'PASS: clean install uses upstream homebrew when present'

reset_fixture
add_custom_homebrew
printf '%s\n' '{"version":"1.0.0"}' > "$htdocs/package.json"
touch "$htdocs/old-build"
if FAIL_BUILD=1 sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1; then
    echo 'Expected simulated build failure' >&2
    exit 1
fi
assert_homebrew
test -f "$htdocs/old-build"
test ! -e "$STARTED"
test "$(jq -r .version "$htdocs/package.json")" = 1.0.0
test -z "$(find "$apache" -maxdepth 1 -name '.5etools-build.*' -print)"
printf '%s\n' 'PASS: failed build keeps old build and local homebrew'
run_ok
assert_homebrew
test "$(jq -r .version "$htdocs/package.json")" = 2.0.0
printf '%s\n' 'PASS: restart retries after failed build'
reset_fixture
add_custom_homebrew
if DL_LINK="file://$tmp/missing-upstream" sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1; then
    echo 'Expected simulated clone failure' >&2
    exit 1
fi
assert_homebrew
test ! -e "$htdocs/package.json"
test ! -e "$STARTED"
test -z "$(find "$apache" -maxdepth 1 -name '.5etools-build.*' -print)"
printf '%s\n' 'PASS: failed clone leaves local homebrew and no published build'

# Exercise the image path with real Git and a tiny local image repository.
img_upstream="$tmp/img-upstream"
git_cache="$tmp/git-cache/.git"
mkdir -p "$img_upstream"
git -C "$img_upstream" init -q -b main
printf '%s\n' image-v1 > "$img_upstream/first.png"
printf '%s\n' license > "$img_upstream/LICENSE"
git -C "$img_upstream" add .
git -C "$img_upstream" -c user.email=test@example.invalid -c user.name=Test commit -qm images-v1

export IMG=TRUE IMG_LINK="file://$img_upstream"
reset_fixture
add_custom_homebrew
run_ok
assert_homebrew
test -f "$htdocs/img/first.png"
test ! -e "$htdocs/img/LICENSE"
test ! -e "$htdocs/img/.git"
test -d "$git_cache/objects"
printf '%s\n' 'PASS: fresh image cache stays outside document root'

# The existing index must remove tracked files that disappeared upstream.
git -C "$img_upstream" rm -q first.png
printf '%s\n' image-v2 > "$img_upstream/second.png"
git -C "$img_upstream" add .
git -C "$img_upstream" -c user.email=test@example.invalid -c user.name=Test commit -qm images-v2
run_ok
assert_homebrew
test ! -e "$htdocs/img/first.png"
test -f "$htdocs/img/second.png"
test ! -e "$htdocs/img/.git"
printf '%s\n' 'PASS: image update removes obsolete tracked files'

# The source rebuild deletes img, so Git must restore it from the cache.
printf '%s\n' '{"version":"1.0.0"}' > "$htdocs/package.json"
run_ok
assert_homebrew
test -f "$htdocs/img/second.png"
test ! -e "$htdocs/img/.git"
printf '%s\n' 'PASS: source rebuild restores unchanged images'

# Simulate a fetch failure without relocating the multi-GB cache.
mv "$img_upstream" "$img_upstream-away"
rm -f -- "$STARTED"
if sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1; then
    echo 'Expected simulated image fetch failure' >&2
    exit 1
fi
assert_homebrew
test ! -e "$STARTED"
test -d "$git_cache/objects"
test ! -e "$htdocs/img/.git"
mv "$img_upstream-away" "$img_upstream"
run_ok
printf '%s\n' 'PASS: failed image fetch keeps metadata outside webroot and retries'

# An existing cache produced by the old clone-and-move workflow is reusable.
reset_fixture
add_custom_homebrew
printf '%s\n' '{"version":"2.0.0"}' > "$htdocs/package.json"
rm -rf -- "$git_cache"
git clone -q --depth=1 "$IMG_LINK" "$htdocs/img"
mv "$htdocs/img/.git" "$git_cache"
run_ok
assert_homebrew
test -f "$htdocs/img/second.png"
test ! -e "$htdocs/img/.git"
test "$(git --git-dir="$git_cache" config --get core.bare)" = false
printf '%s\n' 'PASS: legacy non-bare cache is reused without migration'

rm -f -- "$STARTED"
if IMG_LINK="file://$tmp/other-images" sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1; then
    echo 'Expected mismatched image repository to be rejected' >&2
    exit 1
fi
test ! -e "$STARTED"
test "$(git --git-dir="$git_cache" config --get remote.origin.url)" = "$IMG_LINK"
test ! -e "$htdocs/img/.git"
assert_homebrew
printf '%s\n' 'PASS: alternate image origin is rejected without changing cache'

# Offline startup must reach Apache without building or fetching images.
rm -f -- "$STARTED"
status=0
OFFLINE_MODE=TRUE STOP_AT_HTTPD=1 FAIL_BUILD=1 IMG_LINK="file://$tmp/missing-img" \
    sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1 || status=$?
test "$status" = 99
test -f "$STARTED"
assert_homebrew
test ! -e "$htdocs/img/.git"
printf '%s\n' 'PASS: offline mode reaches Apache without updating'

# An interrupted legacy update may have left metadata in the webroot.
rm -f -- "$STARTED"
mkdir "$htdocs/img/.git"
if sh "$tmp/init.sh" > "$tmp/startup.log" 2>&1; then
    echo 'Expected unexpected image .git to be rejected' >&2
    exit 1
fi
test ! -e "$STARTED"
test -d "$htdocs/img/.git"
test -d "$git_cache/objects"
assert_homebrew
printf '%s\n' 'PASS: unexpected webroot image metadata is not deleted or nested'

# A custom image repository whose HEAD points to master must work on both
# a fresh cache and subsequent updates.
reset_fixture
add_custom_homebrew
rm -rf -- "$git_cache"
git -C "$img_upstream" branch -m main master
run_ok
assert_homebrew
test -f "$htdocs/img/second.png"
test "$(git --git-dir="$git_cache" rev-parse refs/remotes/origin/master)" = "$(git -C "$img_upstream" rev-parse HEAD)"
printf '%s\n' master-update > "$img_upstream/second.png"
git -C "$img_upstream" add second.png
git -C "$img_upstream" -c user.email=test@example.invalid -c user.name=Test commit -qm master-update
run_ok
cmp "$img_upstream/second.png" "$htdocs/img/second.png"
test ! -e "$htdocs/img/.git"
assert_homebrew
printf '%s\n' 'PASS: fresh and existing image caches follow custom default branch'
