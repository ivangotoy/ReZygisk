#!/usr/bin/env bash
# Generic KernelSU module release pipeline. Each module repo keeps its own copy and the
# copies differ; this one also writes the change list file (CHANGES_FILE).
#
#   module-ci.sh build <workdir>    no forge token: check upstream is already on main, build the zip
#                                   (the build runs as an unprivileged user)
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json (+ the change list file)
# The release body holds the run, source commit, "versionCode N", "sha256 <hash>  <zip>" and
# "updateJson <url>" lines, then "Changes since <previous tag>:" and a fenced block of "- <subject>"
# lines: the first-parent subjects of main since the previous published release (CI's own
# update.json commits left out, at most CHANGES_MAX). Without an earlier release on this history,
# or when the list cannot be read, one "Changes: not listed (<why>)" line instead.
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. A failure before publish
# deletes the draft once the forge confirms it is still one (a lost reply to the
# draft request is logged instead). The release builds the dispatched commit as it is: upstream
# commits that are not in it stop the build (merge and review them in main first), so no
# upstream code reaches a release unreviewed.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that must already be merged into main ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0)
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#   CHANGES_FILE                    path in main the release writes the change list to ("# <ZIP_PREFIX>
#                                   <version>" and the release body's change lines), committed with
#                                   update.json; its raw/branch/main URL is the update.json "changelog"
#                                   ("" = none: CHANGELOG_PATH below)
#   CHANGELOG_PATH                  without CHANGES_FILE: changelog file in the tree, linked at the
#                                   released commit ("" = none)
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of the upstream check + build: puts an upstream release zip at
#                                   "$OUT/module.zip" and a one-line source note in "$OUT/upstream-desc"
#   release_files()                 optional, release step: writes extra fork-only files for the
#                                   update.json commit (in-app update feeds) and lists them in
#                                   RELEASE_FILES; sees VERSION VC TAG ZIP_NAME ZIP_URL ZIP_SHA ZIP_SIZE
#                                   BUILT_VERSION SRC_SHA BODY CHANGES CHANGELOG_URL UPDATE_URL
set -euo pipefail
# git has no timeout of its own: a fetch/clone/push whose server stops sending fails after
# 60 s below 1 KiB/s instead of holding the runner until the job timeout (values set by the
# caller are kept)
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1024}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGES_FILE="" CHANGELOG_PATH=""
    . "$1"
}

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    if declare -F prebuilt >/dev/null; then prebuilt; else build; fi
    exit 0
fi

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        # nothing is merged here: upstream code is released only after it was merged (and
        # reviewed) in main
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        git merge-base --is-ancestor "$UP_SHA" HEAD \
            || die "upstream $UP_SHA has commits not on main: merge and gate them first"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    # The runner makes its command files with mode 0666 and gives the next step, which has the release
    # token, the variables and PATH entries they hold: they are closed to the build user, and after his
    # end must be what they were. FORGEJO_* names the same files (forgejo-runner 13.3.0,
    # act/runner/step.go)
    CMD_FILES=() CMD_STATE=""
    cmd_state() { stat -c '%n %d:%i %f %u:%g' -- "${CMD_FILES[@]}" && sha256sum -- "${CMD_FILES[@]}"; }
    for v in GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT GITHUB_STATE GITHUB_STEP_SUMMARY; do
        f="${!v:-}"
        if [ -z "$f" ]; then
            case "$v:${GITHUB_ACTIONS:-}:${FORGEJO_ACTIONS:-}:" in
                GITHUB_ENV:*true:*|GITHUB_PATH:*true:*) die "the runner names no $v: its command files cannot be closed to the build user" ;;
            esac
            continue
        fi
        [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || die "$v: $f is not a regular file of this user"
        d="$(dirname -- "$f")"
        [ -O "$d" ] && [ $((0$(stat -L -c %a -- "$d") & 022)) = 0 ] || die "$v: others can write in the folder of $f"
        chmod 0600 -- "$f"
        CMD_FILES+=("$f")
    done
    [ "${#CMD_FILES[@]}" = 0 ] || CMD_STATE="$(cmd_state)"
    log "building $BASE_SHA as uid $BUILD_UID"
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): take
    # the export off every other variable (not unset: the caller may export a name this script uses,
    # such as WORK, OUT or BUILD_UID), export these with the builtin, and let env(1) drop by name
    # whatever bash cannot un-export (names that are not identifiers, exported functions).
    (   keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) export -n "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME HOME="$WORK/.ci-home" LANG=C.UTF-8 \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    # nothing the build user started outlives the build, whether it failed or not
    # With the "--": the kill of procps-ng 4.0.4 (Ubuntu) refuses "-9 -1". A failure stops the step below.
    # It runs as the build user, whose code can read its environment: that holds PATH only, not the
    # forge's automatic token
    kill_rc=0
    env -i PATH="$PATH" setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    [ -z "$CMD_STATE" ] || [ "$(cmd_state 2>&1)" = "$CMD_STATE" ] || die "the runner's command files were changed during the build"
    # OUT belonged to the build user until the kill above: a link left in it (symbolic or hard)
    # would turn the read and the write below into root's read or write of any file. Only a real
    # directory and, for each name, nothing or a regular file with no other link are used.
    [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "$OUT is not a directory"
    for f in module.zip upstream-desc desc; do
        [ ! -L "$OUT/$f" ] && { [ ! -e "$OUT/$f" ] || { [ -f "$OUT/$f" ] && [ "$(stat -c %h -- "$OUT/$f")" = 1 ]; }; } \
            || die "$OUT/$f is not a regular file"
    done
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    declare -F prebuilt >/dev/null && [ -f "$OUT/upstream-desc" ] && DESC="$(head -n1 "$OUT/upstream-desc")"
    printf '%s\n' "$DESC" > "$OUT/desc"
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable: no child process (curl, git, python3, unzip) gets it in its
# environment
# nor does the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment),
# which is not used here at all: every *TOKEN* variable loses its export
for v in $(compgen -e); do case "$v" in *TOKEN*) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made
api() {
    local m="$1" p="$2" r=""; shift 2
    case "$m" in GET|HEAD) r="--retry 3" ;; esac
    curl -sS --connect-timeout 30 --max-time 600 --fail-with-body $r -X "$m" -H "@$AUTH_H" "$@" "$API$p"
}
http_code() { curl -sS --connect-timeout 30 --max-time 600 -o /dev/null -w '%{http_code}' -H "@$AUTH_H" "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use.
# The release is of the dispatched commit itself (the build merges nothing): no sha is read
# from the build
regular() { [ -f "$1" ] && [ ! -L "$1" ] || die "$1 is not a regular file"; }
regular "$OUT/desc"; regular "$OUT/module.zip"
SRC_SHA="$BASE_SHA"
# sed reads to the end: a reader that exits after the first line (head -n1) can kill the writer with
# SIGPIPE, and pipefail would stop the release on it
DESC="$(head -c 200 "$OUT/desc" | sed -n 1p | tr -cd '[:print:]')"
cp "$OUT/module.zip" "$REL/module.zip"

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
# The build user wrote them: a versionCode at the top of the range would end updates on every phone,
# and the version text goes into the release and update.json. Both must be the released commit's
if ! declare -F prebuilt >/dev/null; then
    n="$(git rev-list --count "$SRC_SHA")"
    [ "$BUILT_VC" = "$n" ] || die "built versionCode $BUILT_VC is not the number of commits, $n"
    [[ "$BUILT_VERSION" =~ ^v[0-9][0-9A-Za-z.-]*\ \("$n"-([0-9a-f]{7,40})-release\)$ ]] && [[ "$SRC_SHA" = "${BASH_REMATCH[1]}"* ]] \
        || die "built version '$BUILT_VERSION' is not that of commit $SRC_SHA"
fi
VERSION="$(printf '%s' "$BUILT_VERSION" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
# The manager offers only a versionCode above the one it has: above the update.json on main
# (this clone's tip) and every published release (the "versionCode N" line of its body; drafts
# were never offered). Anything unreadable stops the release before it publishes.
LAST_VC=0
if git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null; then
    LAST_VC="$(git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json,sys
v=json.load(sys.stdin)["versionCode"]
if type(v) is not int or v < 0: sys.exit("versionCode is not a non-negative integer")
print(v)')" || die "the update.json on main has no readable versionCode"
fi
page=1
while :; do
    [ "$page" -le 100 ] || die "release list did not end after 100 pages"
    list="$(api GET "/releases?limit=50&page=$page")" || die "release list unreadable"
    read -r n best < <(printf '%s' "$list" | python3 -I -c 'import json,re,sys
d=json.load(sys.stdin)
if type(d) is not list: sys.exit("not a list")
best=0
for r in d:
    if r["draft"] is not False: continue
    for line in (r.get("body") or "").splitlines():
        m=re.fullmatch(r"versionCode ([0-9]+)", line.strip())
        if m: best=max(best, int(m.group(1)))
print(len(d), best)' || echo fail) || true
    case "${n:-fail}:${best:-x}" in fail:*|*:*[!0-9]*|*:) die "release list unreadable" ;; esac
    [ "$n" -gt 0 ] || break
    [ "$best" -le "$LAST_VC" ] || LAST_VC="$best"
    page=$((page + 1))
done
[ "$VC" -gt "$LAST_VC" ] || VC=$((LAST_VC + 1))
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGES_FILE" ]; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$CHANGES_FILE"
elif [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

RELEASE_ID="" PUBLISHED=0 DRAFT_REQUESTED=0
cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$DRAFT_REQUESTED" = 1 ]; then
        # a rejected request, or one the forge applied with its reply lost: no id to delete by
        log "failure: the draft request for $TAG failed or its reply was lost; the forge may hold that draft: check it by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# The changes since the previous published release (the one with the highest "versionCode N"
# line), up to the released commit. Display only: anything unreadable gives a "not listed" line,
# never a failed release. Every listed line starts with "- " (so none is a "versionCode N" line)
# inside a fenced block (so no subject renders as a mention or an issue link).
CHANGES_MAX=50
change_list() {
    local page=1 list n vc tag prev_vc=0 prev_tag="" prev_sha subjects
    local unread="Changes: not listed (the release list could not be read)"
    while :; do
        [ "$page" -le 100 ] || { echo "$unread"; return 0; }
        list="$(api GET "/releases?limit=50&page=$page")" || { echo "$unread"; return 0; }
        read -r n vc tag < <(printf '%s' "$list" | python3 -I -c 'import json,re,sys
d=json.load(sys.stdin)
if type(d) is not list: sys.exit("not a list")
best, tag = 0, "-"
for r in d:
    if r["draft"] is not False or not re.fullmatch(r"[A-Za-z0-9._-]+", str(r.get("tag_name") or "")): continue
    for line in (r.get("body") or "").splitlines():
        m=re.fullmatch(r"versionCode ([0-9]+)", line.strip())
        if m and int(m.group(1)) > best: best, tag = int(m.group(1)), r["tag_name"]
print(len(d), best, tag)' || echo fail) || true
        case "${n:-fail}:${vc:-x}" in fail:*|*:*[!0-9]*|*:) echo "$unread"; return 0 ;; esac
        [ "$n" -gt 0 ] || break
        if [ "$vc" -gt "$prev_vc" ]; then prev_vc="$vc" prev_tag="$tag"; fi
        page=$((page + 1))
    done
    if [ -z "$prev_tag" ] || ! prev_sha="$(git rev-parse --verify --quiet "refs/tags/$prev_tag^{commit}")" \
        || ! git merge-base --is-ancestor "$prev_sha" "$SRC_SHA"; then
        echo "Changes: not listed (no earlier release on this history)"; return 0
    fi
    subjects="$(git log --first-parent --format=%s "$prev_sha..$SRC_SHA")" \
        || { echo "Changes: not listed (the history could not be read)"; return 0; }
    printf '%s\n' "$subjects" | python3 -I -c 'import re,sys
tag, cap = sys.argv[1], int(sys.argv[2])
ci = re.compile(r"update\.json: .* \(versionCode [0-9]+\)")
subs = ["".join(c for c in s if c.isprintable()) for s in sys.stdin.read().splitlines()]
subs = [s for s in subs if s.strip() and not ci.fullmatch(s)]
if not subs:
    print(f"Changes since {tag}: none")
else:
    print(f"Changes since {tag}:")
    print("```")
    for s in subs[:cap]: print("- " + s)
    if len(subs) > cap: print(f"- ... and {len(subs) - cap} more")
    print("```")' "$prev_tag" "$CHANGES_MAX" || echo "Changes: not listed (the history could not be read)"
}

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
CHANGES="$(change_list)"
BODY="$(printf 'Built by module-release #%s from %s (%s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s\n\n%s' \
    "$RUN_NUMBER" "${SRC_SHA:0:12}" "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL" "$CHANGES")"
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
DRAFT_REQUESTED=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
curl -sSL --connect-timeout 30 --max-time 600 --fail-with-body -H "@$AUTH_H" -o "$REL/back.zip" "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"

# publish at the built commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json (and the fork-owned module.prop) in main. A commit that lands on main between the fetch and
# the push makes the push refused: fetch again and redo the commit on the new tip, up to five times
pushed=0
for attempt in 1 2 3 4 5; do
    [ "$attempt" = 1 ] || sleep 5
    git_auth fetch -q origin main || { log "fetch of main for update.json failed (attempt $attempt of 5)"; continue; }
    git checkout -q -B main FETCH_HEAD
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    if [ -n "$CHANGES_FILE" ]; then
        mkdir -p "$(dirname "$CHANGES_FILE")"
        printf '# %s %s\n\n%s\n' "$ZIP_PREFIX" "$VERSION" "$CHANGES" > "$CHANGES_FILE"
        git add -- "$CHANGES_FILE"
    fi
    if declare -F release_files >/dev/null; then
        RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
        release_files
        for f in $RELEASE_FILES; do git add -- "$f"; done
    fi
    if [ -n "$SYNC_ROOT_PROP" ]; then
        sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
        git add -- "$SYNC_ROOT_PROP"
    fi
    # an earlier push whose reply was lost may have landed: main then holds these files already
    if git diff --cached --quiet; then pushed=1; break; fi
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json refused (attempt $attempt of 5)"
done
[ "$pushed" = 1 ] || die "push of update.json failed"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
