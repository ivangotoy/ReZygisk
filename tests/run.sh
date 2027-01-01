#!/bin/sh
# Dependency-free checks for the module scripts and helpers.
#   sh tests/run.sh
# Runs the real module scripts against PATH stubs inside a scratch dir under
# $TMPDIR. Checks whose tool is missing print SKIP. With REZYGISK_REQUIRE_CC=1
# a skipped C case (no compiler, tool or submodule for it) fails the run, with
# REZYGISK_REQUIRE_NODE=1 a skipped WebUI case.

R=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/rezygisk-tests.XXXXXX") || exit 1
# the status the run ends with is kept (mksh ends with the trap's last command otherwise)
trap 'rc=$?; rm -rf "$W"; exit "$rc"' EXIT
# an interrupted run ends (through the EXIT trap), it does not go on without $W
trap 'exit 130' INT TERM
ORIG_PATH=$PATH
# the git calls below act on repositories under $W only, never on one named by the caller
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR
# and never find one above $W when a case dir is not a repository (a failed git init)
export GIT_CEILING_DIRECTORIES="$W"
PASSED=0 FAILED=0 SKIPPED=0 CC_SKIPPED=0

ok() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
bad() { FAILED=$((FAILED + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     /'; }
skip() { SKIPPED=$((SKIPPED + 1)); echo "SKIP $1 ($2)"; }
check() { name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
have() { command -v "$1" >/dev/null 2>&1; }

# expect_eq <name> <expected> <actual>
expect_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: $2
actual:   $3"; fi
}

# wait_file <file>: background children of the scripts write their marker late
wait_file() {
  n=0
  while [ ! -s "$1" ] && [ "$n" -lt 50 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
  [ -s "$1" ]
}

# new_case <name>: fresh case dir $C with a stub dir $S and call log $L
new_case() {
  C="$W/$1"; S="$C/stubs"; L="$C/calls"
  mkdir -p "$C" "$S"; : > "$L"
}

# stub <name> [exit code]: records "<name> <args>" in $L
stub() {
  cat > "$S/$1" <<EOF
#!/bin/sh
echo "$1 \$*" >> "$L"
exit ${2:-0}
EOF
  chmod +x "$S/$1"
}

# getprop stub answering the two abilist properties from the environment
stub_getprop() {
  cat > "$S/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  ro.system.product.cpu.abilist) printf '%s\n' "${TEST_ABILIST_SYSTEM:-}" ;;
  ro.product.cpu.abilist) printf '%s\n' "${TEST_ABILIST:-}" ;;
esac
EOF
  chmod +x "$S/getprop"
}

# shell for the module scripts: they use [[ ]] (busybox ash and mksh run them
# on the device); a host sh without it (dash) would take the 32-bit paths
MODSH=sh
for s in sh mksh bash; do
  if have "$s" && "$s" -c '[[ ab == *b* ]]' 2>/dev/null; then MODSH=$s; break; fi
done

# which stub: finds magisk only when TEST_MAGISK=1
stub_which() {
  cat > "$S/which" <<'EOF'
#!/bin/sh
[ "$1" = magisk ] && [ "${TEST_MAGISK:-}" = 1 ] && { echo /sbin/magisk; exit 0; }
exit 1
EOF
  chmod +x "$S/which"
}

echo "== syntax"
for f in "$R"/module/src/*.sh "$R"/module/src/META-INF/com/google/android/update-binary "$R"/tests/*.sh; do
  rel=${f#"$R"/}
  if out=$(sh -n "$f" 2>&1); then ok "sh -n $rel"; else bad "sh -n $rel" "$out"; fi
done
if have bash; then
  if out=$(bash -n "$R/.forgejo/module-ci.sh" 2>&1); then ok "bash -n .forgejo/module-ci.sh"; else bad "bash -n .forgejo/module-ci.sh" "$out"; fi
else
  skip "bash -n .forgejo/module-ci.sh" "no bash"
fi

if have python3; then
  if out=$(python3 -I -c 'import py_compile,sys;py_compile.compile(sys.argv[1],cfile=sys.argv[2],doraise=True)' "$R/scripts/sign.py" "$W/sign.pyc" 2>&1); then ok "py_compile scripts/sign.py"; else bad "py_compile scripts/sign.py" "$out"; fi
  for f in "$R"/.forgejo/update.json "$R"/webroot/lang/*.json; do
    rel=${f#"$R"/}
    if out=$(python3 -I -m json.tool "$f" 2>&1 >/dev/null); then ok "json $rel"; else bad "json $rel" "$out"; fi
  done
  if python3 -I -c 'import yaml' 2>/dev/null; then
    for f in "$R"/.forgejo/workflows/*.yml "$R"/.github/workflows/*.yml; do
      rel=${f#"$R"/}
      if out=$(python3 -I -c 'import sys,yaml;yaml.safe_load(open(sys.argv[1]))' "$f" 2>&1); then ok "yaml $rel"; else bad "yaml $rel" "$out"; fi
    done
  else
    skip "yaml workflows" "no python3 yaml module"
  fi
  # two arguments, neither --no-sign: the usage text, not a traceback (sign.py imports cryptography first)
  if python3 -I -c 'import cryptography' 2>/dev/null; then
    mkdir -p "$W/sign-usage"
    out=$(python3 -I "$R/scripts/sign.py" "$W/sign-usage" "$W/sign-usage/key" 2>&1); rc=$?
    if [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^Usage: sign.py <module_dir> <private_key> <public_key>$' && ! printf '%s\n' "$out" | grep -q Traceback; then
      ok "sign.py: a missing public key path prints the usage"
    else
      bad "sign.py: a missing public key path prints the usage" "rc=$rc; $out"
    fi
  else
    skip "sign.py: a missing public key path prints the usage" "no python3 cryptography"
  fi
  # the generator writes jni_hooks.h into its cwd: what it writes now is the committed header
  mkdir -p "$W/gen-jni-hooks"
  if out=$(cd "$W/gen-jni-hooks" && python3 -I "$R/loader/src/injector/gen_jni_hooks.py" 2>&1) &&
     out=$(cmp "$W/gen-jni-hooks/jni_hooks.h" "$R/loader/src/injector/jni_hooks.h" 2>&1); then
    ok "gen_jni_hooks.py regenerates the committed jni_hooks.h"
  else
    bad "gen_jni_hooks.py regenerates the committed jni_hooks.h" "$out
$(diff "$R/loader/src/injector/jni_hooks.h" "$W/gen-jni-hooks/jni_hooks.h" 2>&1 | head -n 20)"
  fi
else
  skip "py_compile scripts/sign.py" "no python3"
  skip "sign.py: a missing public key path prints the usage" "no python3"
  skip "json parse" "no python3"
  skip "yaml workflows" "no python3"
  skip "gen_jni_hooks.py regenerates the committed jni_hooks.h" "no python3"
fi

echo "== release workflow"
# The build step runs upstream-merged build code: it gets no signing secrets.
WF="$R/.forgejo/workflows/module-release.yml"
S="SIGN""_"
if grep -q "$S" "$WF"; then bad "workflow has no $S entries" "$(grep -n "$S" "$WF")"; else ok "workflow has no $S entries"; fi
if (cd "$R" && find . \( -path ./.git -o -path ./tests \) -prune -o -type f -exec grep -l "$S" {} + | grep -v '^./.forgejo/module-ci.sh$' | grep -q .); then
  bad "only module-ci.sh mentions $S outside tests/" "$(cd "$R" && find . \( -path ./.git -o -path ./tests \) -prune -o -type f -exec grep -l "$S" {} +)"
else
  ok "only module-ci.sh mentions $S outside tests/"
fi

# one release run at a time: a top-level concurrency group that does not cancel the running one
# (read without PyYAML, so the check never skips where sed runs)
wf_conc=$(sed -n '/^concurrency:$/,/^[^ #]/p' "$WF")
if printf '%s\n' "$wf_conc" | grep -qx '  group: module-release' && printf '%s\n' "$wf_conc" | grep -qx '  cancel-in-progress: false'; then
  ok "workflow: release runs share one concurrency group, none cancelled"
else
  bad "workflow: release runs share one concurrency group, none cancelled" "$wf_conc"
fi

# the release floor sits above the versionCode already published (736); a fixed number, as CI
# rewrites update.json after every release
conf_floor=$(sed -n 's/^VERSION_CODE_FLOOR=//p' "$R/.forgejo/module-ci.conf")
expect_eq "module-ci.conf: VERSION_CODE_FLOOR is above the published 736" 737 "$conf_floor"

# a zip from plain make all keeps the source updateJson (only the release step rewrites it)
expect_eq "module.prop: updateJson is the update.json a release of this repository writes" \
  "https://git.digtvbg.com/ivangotoy/ReZygisk/raw/branch/main/.forgejo/update.json" "$(sed -n 's/^updateJson=//p' "$R/module/src/module.prop")"

echo "== README dependencies"
# The build tools the Makefile runs and the third-party modules sign.py
# imports must be listed in README.md's Dependencies section.
deps=$(sed -n '/^## Dependencies/,/^## Installation/p' "$R/README.md")
for tool in python3 zip; do
  grep -qE "(^|[[:space:]])$tool " "$R/Makefile" || { bad "Makefile still runs $tool"; continue; }
  if printf '%s\n' "$deps" | grep -q "\`$tool\`"; then ok "README lists $tool (used by the Makefile)"; else bad "README lists $tool (used by the Makefile)"; fi
done
for mod in $(sed -n 's/^from \([A-Za-z0-9_]*\).*/\1/p; s/^import \([A-Za-z0-9_]*\).*/\1/p' "$R/scripts/sign.py" | sort -u); do
  case "$mod" in sys|os|struct|hashlib|pathlib) continue ;; esac
  if printf '%s\n' "$deps" | grep -q "\`$mod\`"; then ok "README lists $mod (imported by sign.py)"; else bad "README lists $mod (imported by sign.py)"; fi
done

echo "== README links"
# every relative link of the READMEs points at a file of the repo (a leading / is the repo
# root), and each README links the repo's LICENSE
for f in "$R"/README.md "$R"/READMEs/*.md; do
  rel=${f#"$R"/}; dir=${f%/*}; missing="" license=no
  for t in $(grep -o '](\([^)]*\))' "$f" | sed 's/^](//; s/)$//; s/#.*//'); do
    case "$t" in http://*|https://*|mailto:*|"") continue ;; /*) p="$R$t" ;; *) p="$dir/$t" ;; esac
    [ -e "$p" ] || missing="$missing $t"
    [ "$p" -ef "$R/LICENSE" ] && license=yes
  done
  if [ -z "$missing" ] && [ "$license" = yes ]; then ok "$rel: links resolve, LICENSE linked"; else bad "$rel: links resolve, LICENSE linked" "missing:$missing; LICENSE linked: $license"; fi
done

echo "== post-fs-data.sh"
# pfd_case <name>: module tree $C/modules/rezygisk with fake ptracer binaries
pfd_case() {
  new_case "$1"
  M="$C/modules/rezygisk"
  mkdir -p "$M/bin"
  cp "$R/module/src/post-fs-data.sh" "$M/"
  printf 'id=rezygisk\ndescription=Standalone implementation of Zygisk.\n' > "$M/module.prop.bak"
  printf 'id=rezygisk\ndescription=[old status] Standalone implementation of Zygisk.\n' > "$M/module.prop"
  for b in zygisk-ptrace64 zygisk-ptrace32; do
    printf '#!/bin/sh\necho "%s $*" > "%s/launched"\n' "$b" "$C" > "$M/bin/$b"
    chmod +x "$M/bin/$b"
  done
  for c in rm mkdir chmod chcon log; do stub "$c"; done
  stub_getprop; stub_which
}

# run_* <VAR=value>...: the assignments are exported to that run only
run_pfd() { (cd "$C" && for a in "$@"; do export "$a"; done && PATH="$S:$ORIG_PATH" "$MODSH" "$M/post-fs-data.sh") > "$C/out" 2>&1; }

pfd_case pfd64
run_pfd TEST_ABILIST_SYSTEM=arm64-v8a,armeabi-v7a,armeabi TEST_ABILIST=arm64-v8a
expect_eq "post-fs-data: exit code" 0 "$?"
wait_file "$C/launched"
expect_eq "post-fs-data: 64-bit abilist starts the 64-bit monitor" "zygisk-ptrace64 monitor" "$(cat "$C/launched" 2>/dev/null)"
expect_eq "post-fs-data: recreates the runtime dir" "rm -rf /data/adb/rezygisk
mkdir -p /data/adb/rezygisk
chmod 555 /data/adb/rezygisk
chcon u:object_r:system_file:s0 /data/adb/rezygisk" "$(cat "$L")"
check "post-fs-data: module.prop restored from module.prop.bak" cmp -s "$M/module.prop.bak" "$M/module.prop"

pfd_case pfd32
run_pfd TEST_ABILIST_SYSTEM=armeabi-v7a,armeabi TEST_ABILIST=armeabi-v7a
wait_file "$C/launched"
expect_eq "post-fs-data: 32-bit only abilist starts the 32-bit monitor" "zygisk-ptrace32 monitor" "$(cat "$C/launched" 2>/dev/null)"

pfd_case pfdlonger
run_pfd TEST_ABILIST_SYSTEM=armeabi-v7a TEST_ABILIST=x86_64,x86,armeabi-v7a
wait_file "$C/launched"
expect_eq "post-fs-data: the longer abilist property wins" "zygisk-ptrace64 monitor" "$(cat "$C/launched" 2>/dev/null)"

pfd_case pfdzygisk
run_pfd ZYGISK_ENABLED=1 TEST_ABILIST=arm64-v8a
expect_eq "post-fs-data: Magisk Zygisk enabled exits 0" 0 "$?"
expect_eq "post-fs-data: Magisk Zygisk enabled only removes the state.json of an earlier boot" "rm -f /data/adb/rezygisk/state.json" "$(cat "$L")"
# a monitor started in the background writes its marker late: give it the time wait_file gives
n=0; while [ ! -e "$C/launched" ] && [ "$n" -lt 10 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
check "post-fs-data: Magisk Zygisk enabled starts no monitor" test ! -e "$C/launched"

# the status an earlier boot wrote is not left next to the note service.sh adds; without the
# copy the branch still exits 0
pfd_case pfdzygiskprop
run_pfd ZYGISK_ENABLED=1 TEST_ABILIST=arm64-v8a
check "post-fs-data: Magisk Zygisk enabled restores module.prop from module.prop.bak" cmp -s "$M/module.prop.bak" "$M/module.prop"
pfd_case pfdzygisknobak
rm -f "$M/module.prop.bak"
run_pfd ZYGISK_ENABLED=1 TEST_ABILIST=arm64-v8a
expect_eq "post-fs-data: Magisk Zygisk enabled without module.prop.bak exits 0" 0 "$?"

pfd_case pfdmagisk
for m in enabled disabled nozygisk; do
  mkdir -p "$C/modules/$m"
  printf '#!/bin/sh\necho ran > "%s/%s.ran"\n' "$C" "$m" > "$C/modules/$m/post-fs-data.sh"
done
mkdir -p "$C/modules/enabled/zygisk" "$C/modules/disabled/zygisk"
: > "$C/modules/disabled/disable"
run_pfd TEST_MAGISK=1 TEST_ABILIST=arm64-v8a
expect_eq "post-fs-data: Magisk exit code" 0 "$?"
check "post-fs-data: Magisk runs post-fs-data.sh of enabled zygisk modules" test -s "$C/enabled.ran"
check "post-fs-data: Magisk skips disabled and non-zygisk modules" test ! -e "$C/disabled.ran" -a ! -e "$C/nozygisk.ran"

# under Magisk the monitor is started before the other Zygisk modules' scripts run: the
# module's script waits up to 2 s for the monitor's marker and records what it saw
pfd_case pfdorder
mkdir -p "$C/modules/other/zygisk"
printf '#!/bin/sh\nn=0; while [ ! -e "%s/launched" ] && [ "$n" -lt 20 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done\nif [ -e "%s/launched" ]; then echo after-monitor; else echo before-monitor; fi > "%s/other.ran"\n' "$C" "$C" "$C" > "$C/modules/other/post-fs-data.sh"
run_pfd TEST_MAGISK=1 TEST_ABILIST=arm64-v8a
wait_file "$C/other.ran"
expect_eq "post-fs-data: Magisk starts the monitor before the other modules' scripts" after-monitor "$(cat "$C/other.ran" 2>/dev/null)"

# a module script still running at the limit is left running in the
# background and the next module and the monitor are not held up
pfd_case pfdslow
for m in aslow bfast; do mkdir -p "$C/modules/$m/zygisk"; done
printf '#!/bin/sh\nsleep 3\necho ran > "%s/aslow.ran"\n' "$C" > "$C/modules/aslow/post-fs-data.sh"
printf '#!/bin/sh\necho ran > "%s/bfast.ran"\n' "$C" > "$C/modules/bfast/post-fs-data.sh"
run_pfd TEST_MAGISK=1 TEST_ABILIST=arm64-v8a REZYGISK_TEST_SCRIPT_LIMIT=1
expect_eq "post-fs-data: slow module script exit code" 0 "$?"
check "post-fs-data: a slow module script does not hold up the next module" test -s "$C/bfast.ran"
check "post-fs-data: a slow module script is left running, not waited for" test ! -e "$C/aslow.ran"
wait_file "$C/launched"
check "post-fs-data: the monitor starts while a slow module script runs" test -s "$C/launched"
n=0; while [ ! -s "$C/aslow.ran" ] && [ "$n" -lt 50 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
check "post-fs-data: the slow module script is never killed and completes" test -s "$C/aslow.ran"

echo "== service.sh"
svc_case() {
  new_case "$1"
  M="$C/modules/rezygisk"
  mkdir -p "$M"
  cp "$R/module/src/service.sh" "$M/"
  printf 'id=rezygisk\ndescription=Standalone implementation of Zygisk.\n' > "$M/module.prop.bak"
  cp "$M/module.prop.bak" "$M/module.prop"
  stub log; stub_which
}
run_svc() { (cd "$C" && for a in "$@"; do export "$a"; done && PATH="$S:$ORIG_PATH" sh "$M/service.sh") > "$C/out" 2>&1; }

svc_case svczygisk
run_svc ZYGISK_ENABLED=1
expect_eq "service: Magisk Zygisk enabled exits 0" 0 "$?"
expect_eq "service: Magisk Zygisk enabled marks the description" "description=[❌ Disable Magisk's built-in Zygisk] Standalone implementation of Zygisk." "$(grep '^description=' "$M/module.prop")"
run_svc ZYGISK_ENABLED=1
expect_eq "service: Magisk Zygisk enabled marks the description once, also when service.sh runs again in the same boot" "description=[❌ Disable Magisk's built-in Zygisk] Standalone implementation of Zygisk." "$(grep '^description=' "$M/module.prop")"

svc_case svcmagisk
for m in enabled disabled; do
  mkdir -p "$C/modules/$m/zygisk"
  printf '#!/bin/sh\necho ran > "%s/%s.ran"\n' "$C" "$m" > "$C/modules/$m/service.sh"
done
: > "$C/modules/disabled/disable"
run_svc TEST_MAGISK=1
expect_eq "service: Magisk exit code" 0 "$?"
wait_file "$C/enabled.ran"
check "service: Magisk runs service.sh of enabled zygisk modules" test -s "$C/enabled.ran"
check "service: Magisk skips disabled modules" test ! -e "$C/disabled.ran"

echo "== uninstall.sh"
new_case uninstall
stub rm; stub rmdir
(PATH="$S:$ORIG_PATH" sh "$R/module/src/uninstall.sh") > "$C/out" 2>&1
expect_eq "uninstall: exit code" 0 "$?"
expect_eq "uninstall: removes runtime dir and service.d hook" "rm -rf /data/adb/rezygisk
rm -f /data/adb/service.d/rezygisk.sh
rmdir /data/adb/service.d" "$(cat "$L")"

new_case uninstallbusy
stub rm; stub rmdir 1
(PATH="$S:$ORIG_PATH" sh "$R/module/src/uninstall.sh") > "$C/out" 2>&1
expect_eq "uninstall: service.d still holding other scripts exits 0" 0 "$?"

echo "== rezygisk.sh"
# enabled module: rezygisk.sh with its MODDIR line pointed at a case dir (never the host's
# /data/adb), cp and rm stubbed: neither module.prop nor the running boot's state.json is touched
new_case servicedhook
M="$C/modules/rezygisk"; mkdir -p "$M"
stub cp; stub rm
sed "s|^MODDIR=/data/adb/modules/rezygisk\$|MODDIR=$M|" "$R/module/src/rezygisk.sh" > "$C/rezygisk.sh"
if grep -qx "MODDIR=$M" "$C/rezygisk.sh"; then
  (PATH="$S:$ORIG_PATH" sh "$C/rezygisk.sh") > "$C/out" 2>&1
  expect_eq "rezygisk.sh: enabled module exits 0" 0 "$?"
  expect_eq "rezygisk.sh: enabled module leaves module.prop and state.json alone" "" "$(cat "$L")"
else
  bad "rezygisk.sh: enabled module" "MODDIR line not found in rezygisk.sh"
fi
# disabled module: rezygisk.sh with its MODDIR line pointed at a case dir
new_case servicedhookdisabled
M="$C/modules/rezygisk"; mkdir -p "$M"
printf 'id=rezygisk\ndescription=Standalone implementation of Zygisk.\n' > "$M/module.prop.bak"
printf 'id=rezygisk\ndescription=[old status] Standalone implementation of Zygisk.\n' > "$M/module.prop"
: > "$M/disable"
stub rm
sed "s|^MODDIR=/data/adb/modules/rezygisk\$|MODDIR=$M|" "$R/module/src/rezygisk.sh" > "$C/rezygisk.sh"
if grep -qx "MODDIR=$M" "$C/rezygisk.sh"; then
  (PATH="$S:$ORIG_PATH" sh "$C/rezygisk.sh") > "$C/out" 2>&1
  expect_eq "rezygisk.sh: disabled module exits 0" 0 "$?"
  check "rezygisk.sh: disabled module restores module.prop from module.prop.bak" cmp -s "$M/module.prop.bak" "$M/module.prop"
  expect_eq "rezygisk.sh: disabled module removes the state.json of its last boot" "rm -f /data/adb/rezygisk/state.json" "$(cat "$L")"
else
  bad "rezygisk.sh: disabled module" "MODDIR line not found in rezygisk.sh"
fi

echo "== verify.sh"
# A directory stands in for the zip; the unzip stub copies matching entries out
# of it (-j junks paths, -x excludes) like unzip does.
make_unzip_stub() {
  cat > "$S/unzip" <<'EOF'
#!/bin/sh
junk=false dir=. zip= pats= excl=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) ;;
    -oj|-jo) junk=true ;;
    -d) dir=$2; shift ;;
    -x) excl=$2; shift ;;
    *) if [ -z "$zip" ]; then zip=$1; else pats="$pats
$1"; fi ;;
  esac
  shift
done
cd "$zip" || exit 9
find . -type f | sed 's|^\./||' | while read -r f; do
  printf '%s\n' "$pats" | while read -r p; do
    [ -n "$p" ] || continue
    case "$f" in $p) ;; *) continue ;; esac
    if [ -n "$excl" ]; then case "$f" in $excl) continue ;; esac; fi
    if [ "$junk" = true ]; then t="$dir/${f##*/}"; else t="$dir/$f"; fi
    mkdir -p "${t%/*}" && cp "$f" "$t"
  done
done
exit 0
EOF
  chmod +x "$S/unzip"
}

# busybox sha256sum takes -s, coreutils spells it --status
make_sha256sum_stub() {
  real=$(PATH=$ORIG_PATH command -v sha256sum)
  cat > "$S/sha256sum" <<EOF
#!/bin/sh
if "$real" --version 2>/dev/null | grep -q coreutils; then
  for a in "\$@"; do shift; [ "\$a" = -s ] && a=--status; set -- "\$@" "\$a"; done
fi
exec "$real" "\$@"
EOF
  chmod +x "$S/sha256sum"
}

# zip_tree <dir>: module zip stand-in with a .sha256 sidecar per file
zip_tree() {
  Z=$1
  mkdir -p "$Z/META-INF/com/google/android" "$Z/bin/arm64-v8a"
  cp "$R/module/src/verify.sh" "$R/module/src/post-fs-data.sh" "$R/module/src/sepolicy.rule" "$Z/"
  cp "$R/module/src/META-INF/com/google/android/update-binary" "$Z/META-INF/com/google/android/"
  printf 'fake zygiskd\n' > "$Z/bin/arm64-v8a/zygiskd"
  (cd "$Z" && find . -type f | while read -r f; do printf '%s' "$(sha256sum "$f" | cut -d' ' -f1)" > "$f.sha256"; done)
}

verify_case() {
  new_case "$1"
  make_unzip_stub; make_sha256sum_stub
  zip_tree "$C/zip"
  mkdir -p "$C/tmp" "$C/mod/bin"
}

# run_extract <args for extract>: sources verify.sh like customize.sh does
run_extract() {
  (
    PATH="$S:$ORIG_PATH" TMPDIR="$C/tmp" ZIPFILE="$C/zip"
    ui_print() { echo "$1"; }
    abort() { echo "ABORT $1"; exit 1; }
    . "$C/zip/verify.sh"
    extract "$@"
  ) > "$C/out" 2>&1
}

verify_case vgood
run_extract "$C/zip" post-fs-data.sh "$C/mod"
expect_eq "verify: intact file exits 0" 0 "$?"
check "verify: intact file is extracted" cmp -s "$C/zip/post-fs-data.sh" "$C/mod/post-fs-data.sh"
check "verify: intact file is reported verified" grep -q '^- Verified post-fs-data.sh$' "$C/out"
check "verify: update-binary checked" grep -q '^- Verified META-INF/com/google/android/update-binary$' "$C/out"

verify_case vjunk
run_extract "$C/zip" bin/arm64-v8a/zygiskd "$C/mod/bin" true
expect_eq "verify: junk-path extract exits 0" 0 "$?"
check "verify: junk-path extract lands in the target dir" test -f "$C/mod/bin/zygiskd"

verify_case vtamper
echo 'tampered' >> "$C/zip/post-fs-data.sh"
run_extract "$C/zip" post-fs-data.sh "$C/mod"
expect_eq "verify: tampered file aborts" 1 "$?"
check "verify: tampered file abort message" grep -q '^! Failed to verify post-fs-data.sh$' "$C/out"

verify_case vnosidecar
rm "$C/zip/sepolicy.rule.sha256"
run_extract "$C/zip" sepolicy.rule "$C/mod"
expect_eq "verify: missing sidecar aborts" 1 "$?"
check "verify: missing sidecar abort message" grep -q '^! sepolicy.rule.sha256 not exists$' "$C/out"

echo "== customize.sh version gates"
# The early checks of customize.sh run before it touches any file; placeholders
# get the values of common.mk like the Makefile does.
cust_case() {
  new_case "$1"
  sed -e 's/@DEBUG@/false/g' -e 's/@MIN_APATCH_VERSION@/10655/g' -e 's/@MIN_KSU_VERSION@/10940/g' \
      -e 's/@MIN_KSUD_VERSION@/11425/g' -e 's/@MIN_MAGISK_VERSION@/26402/g' \
      "$R/module/src/customize.sh" > "$C/customize.sh"
  stub_which
  mkdir -p "$C/tmp"
  printf 'version=v0.0.0-test\n' > "$C/tmp/module.prop"
}
run_cust() {
  (
    for a in "$@"; do export "$a"; done
    PATH="$S:$ORIG_PATH" TMPDIR="$C/tmp"
    ui_print() { echo "$1"; }
    abort() { echo "ABORT $1"; exit 1; }
    grep_prop() { sed -n "s/^$1=//p" "${2:-/dev/null}" | head -n 1; }
    unzip() { echo "UNZIP $*"; exit 3; }
    . "$C/customize.sh"
  ) > "$C/out" 2>&1
}
# expect_abort <name> <message line>
expect_abort() {
  rc=$?
  if [ "$rc" = 1 ] && grep -qF -- "$2" "$C/out"; then ok "$1"; else bad "$1" "rc=$rc; $(cat "$C/out")"; fi
}

cust_case crecovery
run_cust
expect_abort "customize: recovery install refused" "! Install from recovery is not supported"

# Magisk's installer in recovery sets BOOTMODE=false (update-binary runs $BOOTMODE as a command)
cust_case crecoveryfalse
run_cust BOOTMODE=false MAGISK_VER_CODE=26402
expect_abort "customize: recovery install with BOOTMODE=false refused" "! Install from recovery is not supported"

cust_case cksuold
run_cust BOOTMODE=true KSU=true KSU_KERNEL_VER_CODE=10939 KSU_VER_CODE=11425
expect_abort "customize: old KernelSU refused" "! KernelSU version is too old!"

cust_case cksudold
run_cust BOOTMODE=true KSU=true KSU_KERNEL_VER_CODE=10940 KSU_VER_CODE=11424
expect_abort "customize: old ksud refused" "! ksud version is too old!"

cust_case cksumagisk
run_cust BOOTMODE=true KSU=true KSU_KERNEL_VER_CODE=10940 KSU_VER_CODE=11425 TEST_MAGISK=1
expect_abort "customize: KernelSU plus Magisk refused" "! Multiple root implementation is NOT supported!"

cust_case capatchold
run_cust BOOTMODE=true APATCH=true APATCH_VER_CODE=10654
expect_abort "customize: old APatch refused" "! APatch version is too old!"

cust_case cmagiskold
run_cust BOOTMODE=true MAGISK_VER_CODE=26401
expect_abort "customize: old Magisk refused" "! Magisk version is too old!"

cust_case capi
run_cust BOOTMODE=true MAGISK_VER_CODE=26402 API=24 ARCH=arm64
expect_abort "customize: SDK 24 refused" "! Minimal supported sdk is 25 (Android 7.1)"

cust_case carch
run_cust BOOTMODE=true MAGISK_VER_CODE=26402 API=34 ARCH=riscv64
expect_abort "customize: unsupported arch refused" "! Unsupported platform: riscv64"

cust_case cpass
run_cust BOOTMODE=true MAGISK_VER_CODE=26402 API=34 ARCH=arm64
rc=$?
if [ "$rc" = 3 ] && grep -q '^- Device platform: arm64$' "$C/out" && grep -q '^UNZIP -o .* verify.sh' "$C/out"; then
  ok "customize: supported Magisk device passes the gates"
else
  bad "customize: supported Magisk device passes the gates" "rc=$rc; $(cat "$C/out")"
fi

# ABI support: the real statements of customize.sh (SUPPORTS_32BIT=false .. the 64-bit fi)
# run on abilists; a 64-bit-only x86_64 list (also with an arm64 bridge) has no 32-bit ABI
sed -n '/^SUPPORTS_32BIT=false$/,/^  ui_print "- Device supports 64-bit"$/p' "$R/module/src/customize.sh" > "$W/abi.sh"
printf 'fi\necho "32=$SUPPORTS_32BIT 64=$SUPPORTS_64BIT"\n' >> "$W/abi.sh"
abi_case() {
  got=$(CPU_ABIS=$1 "$MODSH" -c 'ui_print() { :; }; . "$0"' "$W/abi.sh" 2>&1)
  expect_eq "customize: abilist $1 gives $2" "$2" "$got"
}
if grep -q 'SUPPORTS_64BIT=true' "$W/abi.sh"; then
  abi_case x86_64,arm64-v8a "32=false 64=true"
  abi_case x86_64 "32=false 64=true"
  abi_case x86_64,x86,arm64-v8a,armeabi-v7a "32=true 64=true"
  abi_case x86 "32=true 64=false"
  abi_case arm64-v8a "32=false 64=true"
  abi_case arm64-v8a,armeabi-v7a,armeabi "32=true 64=true"
else
  bad "customize: ABI statements not found in customize.sh"
fi

echo "== C (host compiler)"
# Each tests/c/*_test.c includes the source it tests; device-only calls are
# redirected there. c_build compiles once, c_test runs one named case.
CC_BIN=${CC:-cc}
c_build() {
  bin="$W/$1"; shift
  if ! have "$CC_BIN"; then return 1; fi
  if ! out=$("$CC_BIN" -std=gnu2x -D_GNU_SOURCE -w -I"$R/tests/c/include" -I"$R/zygiskd/src" -I"$R/zygiskd/src/root_impl" \
       -I"$R/loader/src/include" -o "$bin" "$@" -lpthread 2>&1); then
    printf '%s\n' "$out" > "$bin.err"
  fi
  return 0
}
# c_test <binary> <case> <description>
c_test() {
  if ! have "$CC_BIN"; then
    CC_SKIPPED=$((CC_SKIPPED + 1)); skip "$3" "no C compiler $CC_BIN"; return
  fi
  if [ ! -x "$W/$1" ]; then bad "$3" "compile failed: $(head -n 20 "$W/$1.err" 2>/dev/null)"; return; fi
  if out=$(cd "$W" && TEST_DIR="$W/$1.d" "$W/$1" "$2" 2>&1); then ok "$3"; else bad "$3" "$(printf '%s\n' "$out" | tail -n 5)"; fi
}

c_build zygiskd_utils "$R/tests/c/zygiskd_utils_test.c"
c_test zygiskd_utils read_string_value "zygiskd read_string: reads a string"
c_test zygiskd_utils read_string_empty "zygiskd read_string: empty string is NUL-terminated"
c_test zygiskd_utils current_attr_bounds "zygiskd get_current_attr: stays inside the buffer"
c_test zygiskd_utils sockcreate_no_leak "zygiskd set_socket_create_context: failed write closes the file"
c_test zygiskd_utils sockcreate_rejected_at_close "zygiskd set_socket_create_context: a context rejected when the write reaches the kernel (at fclose) is logged and the per-tid file is tried"
c_test zygiskd_utils clean_ns_unshare_fails "zygiskd save_mns_fd: failed unshare unmounts nothing"
c_test zygiskd_utils umount_escaped_target "zygiskd umount_root: a module mount whose path has a space or backslash is unmounted at its real path"
c_test zygiskd_utils execv_stdout_writable "zygiskd: a companion's writes to its stdout succeed after the process that started it is gone"
c_test zygiskd_utils blocking_wait_survives_signal "zygiskd: a companion waiting for its next client keeps waiting when a signal handler runs"
c_test zygiskd_utils clean_ns_failure_reaps_child "zygiskd save_mns_fd: failure reaps the helper child"
c_test zygiskd_utils mns_unknown_state_refused "zygiskd save_mns_fd: an unknown namespace state is refused (no fd left open)"
c_test zygiskd_utils saved_ns_fd_cloexec "zygiskd save_mns_fd: the saved namespace fd is closed on exec"
c_test zygiskd_utils mounted_ns_logs_no_error "zygiskd save_mns_fd: success logs no error"

# module companion code is loaded into the zygiskd executable: a libc function that utils.c
# defines again would be exported and replace libc's for that code
_libc_def="zygiskd utils.c: defines no global libc function (strndup) that module code would call instead of libc's"
if ! have "$CC_BIN" || ! have nm; then
  CC_SKIPPED=$((CC_SKIPPED + 1)); skip "$_libc_def" "no C compiler $CC_BIN or nm"
elif ! out=$("$CC_BIN" -std=gnu2x -D_GNU_SOURCE -w -I"$R/tests/c/include" -I"$R/zygiskd/src" -I"$R/zygiskd/src/root_impl" -c "$R/zygiskd/src/utils.c" -o "$W/zygiskd_utils.o" 2>&1); then
  bad "$_libc_def" "compile failed: $out"
else
  _defs=$(nm -g --defined-only "$W/zygiskd_utils.o" | awk '{ print $NF }')
  if ! printf '%s\n' "$_defs" | grep -qx parse_mountinfo; then bad "$_libc_def" "nm lists no parse_mountinfo: $_defs"
  else expect_eq "$_libc_def" "" "$(printf '%s\n' "$_defs" | grep -x 'strn\{0,1\}dup')"; fi
fi

# helpers with a 200 ms ZYGISKD_PEER_TIMEOUT_MS
c_build zygiskd_utils_timeout "$R/tests/c/zygiskd_utils_test.c" -DZYGISKD_PEER_TIMEOUT_MS=200
c_test zygiskd_utils_timeout exec_output "zygiskd exec_command: returns the output"
c_test zygiskd_utils_timeout exec_split_output "zygiskd exec_command: output written in parts is read whole"
c_test zygiskd_utils_timeout exec_child_hangs "zygiskd exec_command: a hanging command is killed and fails after the time limit"
c_test zygiskd_utils_timeout exec_child_hangs_after_closing "zygiskd exec_command: a command hanging after closing its output is killed too"
c_test zygiskd_utils_timeout clean_ns_helper_hangs "zygiskd save_mns_fd: a namespace helper stuck in umount is killed and fails in time"
c_test zygiskd_utils_timeout datagram_queue_full "zygiskd: a full monitor queue does not block sending it a datagram"

c_build zygiskd_common "$R/tests/c/zygiskd_common_test.c"
c_test zygiskd_common uid_from_pkg_found "zygiskd uid_from_pkg: installed package gives its app id"
c_test zygiskd_common uid_from_pkg_missing "zygiskd uid_from_pkg: missing package gives 0"

c_build zygiskd_daemon "$R/tests/c/zygiskd_daemon_test.c" "$R/zygiskd/src/utils.c"
c_test zygiskd_daemon survives_empty_client "zygiskd: a client leaving without a request does not stop the daemon"
c_test zygiskd_daemon spawn_writes_pending_output_once "zygiskd: a line still in zygiskd's stdout buffer when a companion is spawned is written once, not again by the forked child"
c_test zygiskd_daemon start_daemon_fork_fails "test harness: a daemon that could not be forked is never signalled (no kill of pid -1)"
c_test zygiskd_daemon accept_econnaborted "zygiskd: accept() ECONNABORTED does not stop the daemon"
c_test zygiskd_daemon accept_eintr "zygiskd: accept() EINTR does not stop the daemon"
c_test zygiskd_daemon accept_emfile_exits "zygiskd: accept() EMFILE still ends the daemon (no fd is freed while it retries)"
c_test zygiskd_daemon accept_enfile_exits "zygiskd: accept() ENFILE still ends the daemon (no busy retry loop)"
c_test zygiskd_daemon accept_einval_exits "zygiskd: other accept() errors still end the daemon"
c_test zygiskd_daemon accept_econnaborted_log_fails "zygiskd: accept() errno is judged before logging can change it"
c_test zygiskd_daemon remove_module_updates_monitor "zygiskd: a module removed after it failed to load is dropped from the list sent to the monitor"
c_test zygiskd_daemon remove_module_answer_first "zygiskd: the RemoveModule answer does not wait for the module list sent to a slow monitor"
c_test zygiskd_daemon remove_module_answer_lost "zygiskd: the module list goes to the monitor also when the RemoveModule answer cannot be delivered"

# same daemon with a 300 ms peer timeout (ZYGISKD_PEER_TIMEOUT_MS)
c_build zygiskd_daemon_timeout "$R/tests/c/zygiskd_daemon_test.c" "$R/zygiskd/src/utils.c" -DZYGISKD_PEER_TIMEOUT_MS=300
c_test zygiskd_daemon_timeout stalled_client_before_request "zygiskd: a client stuck before its request is dropped after the timeout"
c_test zygiskd_daemon_timeout stalled_client_mid_request "zygiskd: a client stuck in the middle of a request is dropped after the timeout"
c_test zygiskd_daemon_timeout companion_channel_untimed "zygiskd: the client fd handed to a companion carries no timeout"
c_test zygiskd_daemon_timeout companion_spawn_hangs "zygiskd: a companion spawn that never finishes fails the request in time"
c_test zygiskd_daemon_timeout companion_handshake_stalls "zygiskd: a companion that never answers its handshake fails the request in time"
c_test zygiskd_daemon_timeout companion_handshake_stalls_ends "zygiskd: a companion that stalls its handshake ends once zygiskd gives up on it and closes its channel, while zygiskd keeps running"
c_test zygiskd_daemon_timeout companion_inherits_no_fds "zygiskd: a module companion inherits no zygiskd fd but its own channel"
c_test zygiskd_daemon_timeout gone_client_remove_module "zygiskd: a RemoveModule whose client already left is not carried out"
c_test zygiskd_daemon_timeout gone_client_process_flags "zygiskd: a flags request whose client already left does not use up the first-process flag"

c_build zygiskd_companion "$R/tests/c/zygiskd_companion_test.c" "$R/zygiskd/src/utils.c"
c_test zygiskd_companion survives_gone_client "zygiskd companion: a client gone before its ack does not end the companion"
c_test zygiskd_companion channel_cloexec "zygiskd companion: programs a module companion starts do not inherit its channel to zygiskd"
c_test zygiskd_companion unchanged_fd_closed "zygiskd companion: a client fd the module left alone is reported as closed and closed"
c_test zygiskd_companion idle_fork_fails "test harness: a companion that could not be forked is never signalled (no kill of pid -1)"
c_build zygiskd_companion_timeout "$R/tests/c/zygiskd_companion_test.c" "$R/zygiskd/src/utils.c" -DZYGISKD_PEER_TIMEOUT_MS=200
c_test zygiskd_companion_timeout handshake_never_comes "zygiskd companion: a handshake that never comes ends the companion in time"
c_test zygiskd_companion_timeout idle_longer_than_limit "zygiskd companion: idling longer than the limit still serves the next client"

c_build zygiskd_rootimpl "$R/tests/c/zygiskd_rootimpl_test.c"
c_test zygiskd_rootimpl apatch_version "zygiskd APatch: version parsed from apd -V"
c_test zygiskd_rootimpl apatch_empty_output "zygiskd APatch: empty apd -V output is abnormal"
c_test zygiskd_rootimpl apatch_isolated_prefix "zygiskd APatch: an isolated service or app zygote takes the umount choice of its own package only, not of a package its name merely starts with"
c_test zygiskd_rootimpl apatch_other_user "zygiskd APatch: an app of a work profile takes its own row first, the umount choice of user 0 without one, and never user 0's root"
c_test zygiskd_rootimpl magisk_requester "zygiskd Magisk: manager package from the requester string"
c_test zygiskd_rootimpl magisk_short_output "zygiskd Magisk: output without value= keeps the default manager"
c_test zygiskd_rootimpl magisk_sql_plain "zygiskd Magisk: denylist query for a plain process name"
c_test zygiskd_rootimpl magisk_sql_quotes "zygiskd Magisk: quotes in the process name stay inside the SQL literal"
c_test zygiskd_rootimpl magisk_sql_max_quotes "zygiskd Magisk: longest all-quote process name gives a complete query"
# the Magisk denylist query, run by SQLite against a made-up denylist: an entry matches its own
# process, "<entry>:<suffix>" and "<entry>_zygote", never a longer name (only entries of the "isolated"
# package match by prefix, as in Magisk), and % or _ match only themselves
deny_case() {
  if ! have "$CC_BIN"; then CC_SKIPPED=$((CC_SKIPPED + 1)); skip "zygiskd Magisk: denylist $1 -> $2" "no C compiler $CC_BIN"; return; fi
  if ! python3 -I -c 'import sqlite3' 2>/dev/null; then CC_SKIPPED=$((CC_SKIPPED + 1)); skip "zygiskd Magisk: denylist $1 -> $2" "no python3 sqlite3"; return; fi
  # no query (helper missing, failed or silent) is a failure: SQLite would answer 0 to it
  if ! sql=$(cd "$W" && TEST_PROCESS=$1 "$W/zygiskd_rootimpl" magisk_sql_print 2>/dev/null) || [ -z "$sql" ]; then
    bad "zygiskd Magisk: denylist $1 -> $2" "magisk_sql_print gave no query"; return
  fi
  got=$(python3 -I -c 'import sqlite3,sys
db = sqlite3.connect(":memory:")
db.execute("CREATE TABLE denylist (package_name TEXT, process TEXT)")
for k, p in (("x", "com.example.app"), ("x", "com.ex%"), ("x", "com.e_ample.other"), ("x", "com.example.svc:remote"), ("isolated", "com.example.web:sandboxed_process")): db.execute("INSERT INTO denylist VALUES (?, ?)", (k, p))
print(1 if db.execute(sys.argv[1]).fetchall() else 0)' "$sql" 2>&1)
  expect_eq "zygiskd Magisk: denylist $1 -> $2" "$2" "$got"
}
deny_case com.example.app 1
deny_case com.example.app:remote 1
deny_case com.example.app_zygote 1
deny_case com.example.app2 0
deny_case com.example.appx:remote 0
deny_case com.exZZZ 0
deny_case com.ex% 1
deny_case com.eXample.other 0
deny_case com.e_ample.other 1
deny_case "com.example.app'x" 0
deny_case com.example.web:sandboxed_process0:org.example.Sandbox0 1
deny_case com.example.web:sandboxed 0
deny_case com.example.svc:remote0 0

# the Magisk granted-root query, run by SQLite against a policies table made like Magisk's own
# (uid, policy, until, logging, notification): an allow (2) counts while its until is 0 (no end)
# or still ahead, never once it has passed, and a deny (1) never counts
grant_case() {
  if ! have "$CC_BIN"; then CC_SKIPPED=$((CC_SKIPPED + 1)); skip "zygiskd Magisk: granted root $1" "no C compiler $CC_BIN"; return; fi
  if ! python3 -I -c 'import sqlite3' 2>/dev/null; then CC_SKIPPED=$((CC_SKIPPED + 1)); skip "zygiskd Magisk: granted root $1" "no python3 sqlite3"; return; fi
  if ! sql=$(cd "$W" && TEST_UID=$2 "$W/zygiskd_rootimpl" magisk_grant_sql_print 2>/dev/null) || [ -z "$sql" ]; then
    bad "zygiskd Magisk: granted root $1" "magisk_grant_sql_print gave no query"; return
  fi
  got=$(python3 -I -c 'import sqlite3,sys,time
db = sqlite3.connect(":memory:")
db.execute("CREATE TABLE IF NOT EXISTS policies (uid INT, policy INT, until INT, logging INT, notification INT, PRIMARY KEY(uid))")
now = int(time.time())
for uid, policy, until in ((10001, 2, 0), (10002, 2, now - 60), (10003, 2, now + 3600), (10004, 1, 0)): db.execute("INSERT INTO policies VALUES (?, ?, ?, 0, 0)", (uid, policy, until))
print(1 if db.execute(sys.argv[1]).fetchall() else 0)' "$sql" 2>&1)
  expect_eq "zygiskd Magisk: granted root $1" "$3" "$got"
}
grant_case "for a permanent grant" 10001 1
grant_case "not for a timed grant that has ended" 10002 0
grant_case "for a timed grant still running" 10003 1
grant_case "not for a denied uid" 10004 0
grant_case "not for a uid without a policy" 10005 0

c_build monitor "$R/tests/c/monitor_test.c"
c_test monitor state_json_stop_reason "monitor: state.json with a stop reason is valid JSON"
c_test monitor listener_stale_path "monitor: stale init_monitor socket path does not block the bind"
c_test monitor listener_bind_fail_closes "monitor: failed bind closes the socket"
c_test monitor sections_bounded "monitor: oversized module.prop stays inside the section buffers"
c_test monitor sections_exact_fit "monitor: lines after the description filling the buffer are never cut"
c_test monitor pre_section_keeps_key "monitor: lines before the description never push out the description= key"
c_test monitor prop_rewrite_exact "monitor: status rewrite changes only the description, keeps updateJson and mode"
c_test monitor restart_one_status "monitor: a monitor started again without a reboot writes one status, not one more in front of the old"
c_test monitor prop_write_failure_keeps_old "monitor: failed module.prop write leaves the old file intact"
c_test monitor status_text_bounded "monitor: long daemon error text stays inside the status text"
c_test monitor epoll_fd_cloexec "monitor: the epoll fd is closed on exec (not inherited by ReZygiskd and the tracers)"
c_test monitor status_text_utf8_whole "monitor: a status text cut at its limit never splits a UTF-8 character"
c_test monitor description_utf8_whole "monitor: a description shortened for the lines after it never splits a UTF-8 character"
c_test monitor state_json_escapes "monitor: strings in state.json are JSON-escaped"
c_test monitor state_json_write_failure_keeps_old "monitor: failed state.json write leaves the old file intact"
c_test monitor sigchld_echild_tracing "monitor: SIGCHLD with no child left does not spin on waitpid"
c_test monitor daemon_exit_updates_status "monitor: ReZygiskd exit is shown in module.prop at once"
c_test monitor dead_daemon_pid_reused "monitor: an init child that gets the pid of the exited ReZygiskd is resumed and tracked, not taken for the daemon"
c_test monitor exit_first_untracked "monitor: a process whose first status is its exit takes no tracking slot"
c_test monitor detach_hands_back_signal "monitor: a tracked process stopped by a signal before its exec is detached with that signal (none for a stop signal, SIGTRAP or an event stop)"
c_test monitor new_process_hands_back_signal "monitor: a new process first seen in a signal stop is resumed with that signal (none for a stop signal, SIGTRAP or an event stop)"
c_test monitor auto_stop_updates_status "monitor: an automatic stop is shown in module.prop once init is released"
c_test monitor status_no_line_injection "monitor: line breaks in the daemon error text add no module.prop lines"
c_test monitor info_module_count_bounded "monitor: module count larger than the datagram allocates nothing for it"
c_test monitor info_replaces_modules "monitor: a later daemon info replaces the module list in state.json"
c_test monitor ctl_start_seizes "monitor: ctl start seizes init and traces"
c_test monitor ctl_start_seize_fails "monitor: ctl start stays stopped when init cannot be seized"
c_test monitor exec_stop_unknown_program "monitor: a process at its exec stop whose program cannot be read is detached, not left stopped"
c_test monitor sigchld_before_seize "monitor: a fork of init right after it is seized reaches the monitor, init is not left stopped"
c_test monitor exec_stop_other_signal "monitor: an app_process stopped by another signal before the SIGSTOP is detached with that signal, not left stopped"
c_test monitor daemon_exec_fails_output_once "monitor: a ReZygiskd child whose exec fails does not write the monitor's pending output again"
c_test monitor tracer_exec_fails_output_once "monitor: a tracer child whose exec fails does not write the monitor's pending output again"
c_test monitor epoll_error_logged "monitor: a failing event fd is logged with the epoll flags it reported, its callback not run"

# monitor waits with a short REZYGISK_TRACE_TIMEOUT_MS
c_build monitor_timeout "$R/tests/c/monitor_test.c" -DREZYGISK_TRACE_TIMEOUT_MS=200
c_test monitor_timeout stop_wait_times_out "monitor: an app_process that never reports its stop is resumed, not killed or left stopped"
c_test monitor_timeout ctl_queue_full "zygisk-ptrace ctl: a monitor whose queue is full fails the command in time"

c_build ptracer_main "$R/tests/c/ptracer_main_test.c"
c_test ptracer_main trace_valid_pid "zygisk-ptrace trace: a valid pid is traced"
c_test ptracer_main trace_non_numeric_pid "zygisk-ptrace trace: non-numeric pid rejected before anything runs"
c_test ptracer_main trace_trailing_garbage_pid "zygisk-ptrace trace: pid with trailing garbage rejected"
c_test ptracer_main trace_zero_pid "zygisk-ptrace trace: pid 0 rejected"
c_test ptracer_main trace_negative_pid "zygisk-ptrace trace: negative pid rejected"
c_test ptracer_main ctl_without_command "zygisk-ptrace ctl: missing command prints usage and exits 1"

c_build ptracer_utils "$R/tests/c/ptracer_utils_test.c"
c_test ptracer_utils fork_ok "zygisk-ptrace fork_dont_care: grandchild gets 0, caller a pid"
c_test ptracer_utils made_up_write_stays_local "test harness: writes into the made-up tracee never reach a real process"
c_test ptracer_utils fork_ok_sigchld_ignored "zygisk-ptrace fork_dont_care: SIGCHLD ignored still gives the caller a pid"
c_test ptracer_utils second_fork_fails "zygisk-ptrace fork_dont_care: failed second fork returns -1 to the caller only"
c_test ptracer_utils fork_writes_pending_output_once "zygisk-ptrace fork_dont_care: output the caller has not written yet is written once, not again by the intermediate child"

# tracer waits with short REZYGISK_TRACE_TIMEOUT_MS / REZYGISK_REMOTE_CALL_TIMEOUT_MS
c_build ptracer_utils_timeout "$R/tests/c/ptracer_utils_test.c" -DREZYGISK_TRACE_TIMEOUT_MS=200 -DREZYGISK_REMOTE_CALL_TIMEOUT_MS=400
c_test ptracer_utils_timeout trace_wait_times_out "zygisk-ptrace wait_for_trace: a tracee that never stops ends the wait like a failed wait"
c_test ptracer_utils_timeout syscall_stop_times_out "zygisk-ptrace wait_for_ptrace_syscall_stop: a tracee that never stops fails the wait"
c_test ptracer_utils_timeout remote_call_times_out "zygisk-ptrace remote_call: a remote function that never returns fails the call"
c_test ptracer_utils_timeout linker_never_ready "zygisk-ptrace wait_linker_ready: a linker that never resolves gives up in time"
c_test ptracer_utils_timeout fork_reap_times_out "zygisk-ptrace fork_dont_care: an intermediate child never reported still gives the caller a pid"

c_build loader_misc "$R/tests/c/loader_misc_test.c"
c_test loader_misc maps_parsed "loader parse_maps: entries parsed and freed"
c_test loader_misc empty_maps_no_leak "loader parse_maps: no mapping found leaves nothing allocated"
c_test loader_misc last_line_without_newline "loader parse_maps: last line without a newline keeps its path"

c_build injector_entry "$R/tests/c/injector_entry_test.c" -I"$R/loader/src/injector"
c_test injector_entry stale_message_cleared "loader entry: a stale ptrace message the tracer reports is cleared with the seccomp event"
c_test injector_entry no_message_no_clear "loader entry: with no stale ptrace message no seccomp filter is installed"

c_build ptracer_trace "$R/tests/c/ptracer_trace_test.c"
c_test ptracer_trace sigcont_detaches "zygisk-ptrace trace_zygote: SIGCONT after injection detaches and succeeds"
c_test ptracer_trace unexpected_stop_detaches "zygisk-ptrace trace_zygote: another stop after injection detaches and keeps the injected zygote"
c_test ptracer_trace seize_wait_times_out "zygisk-ptrace trace_zygote: a timed-out wait after seize fails at once"
c_test ptracer_trace group_stop_wait_times_out "zygisk-ptrace trace_zygote: a timed-out wait after injection fails"
c_test ptracer_trace sigcont_wait_times_out "zygisk-ptrace trace_zygote: a timed-out wait for SIGCONT fails instead of claiming a detach"
c_test ptracer_trace final_wait_times_out "zygisk-ptrace trace_zygote: a timed-out last wait fails instead of claiming a detach"
c_test ptracer_trace eventmsg_reaches_entry "zygisk-ptrace trace_zygote: the injector entry is told whether zygote holds a stale ptrace message"
c_test ptracer_trace eventmsg_unreadable "zygisk-ptrace trace_zygote: a ptrace message that cannot be read stops the injection before the injector entry"

c_build remote_csoloader "$R/tests/c/remote_csoloader_test.c" "$R/loader/src/common/socket_utils.c"
c_test remote_csoloader short_phdr_read "remote_csoloader: program headers cut by the end of the file are refused"
c_test remote_csoloader reserve_mmap_errno "remote_csoloader: a remote mmap reserve returning -errno stops the load"
c_test remote_csoloader segment_mmap_errno "remote_csoloader: a remote segment mmap returning -errno stops the load"

# hook.c builds against the test-only tests/c/include/jni.h and the
# headers of the csoloader and plti submodules
if [ -f "$R/loader/src/external/csoloader/include/csoloader.h" ] && [ -f "$R/loader/src/external/plti/src/plti.h" ]; then
  c_build hook "$R/tests/c/hook_test.c" -I"$R/loader/src/injector" -I"$R/loader/src/external/csoloader/include" -I"$R/loader/src/external/plti/src"
  c_test hook remove_failed_modules "loader: modules that fail to load are removed from zygiskd by their current index"
  c_test hook companion_index_after_failed_removal "loader: after a removal zygiskd refused, a module asks for its own companion and module dir, not another module's"
  c_test hook unregistered_module_skipped "loader: a module that never registers has no specialize hooks called (no stale table memory)"
  c_test hook isolated_without_data_dir "loader: an isolated service without an app data dir is specialized without reading a null string"
  c_test hook fork_parent_releases_name "loader: zygote releases the process name of every app it forks"
  c_test hook top_app_before_fifo_ui "loader: on the Android 16 QPR2 and 17 forkAndSpecialize forms a module reads isTopApp as is_top_app, not useFifoUi"
  c_test hook app_fork_fails "loader: a failed app fork leaves zygote as zygote and hands the failure to the native fork"
  c_test hook server_fork_fails "loader: a failed system_server fork runs no module and hands the failure to the native fork"
  c_test hook specialize_in_place "loader: specializing in place (no fork) is still handled as the child"
  c_test hook jni_table_full "loader: a JNI method beyond the 32-entry hook table is reported as not hooked"
  c_test hook jni_hook_page_restored "loader: a hooked JNI method's ArtMethod page is the clean shared page again after cleanup, not a private copy"
  c_test hook jni_unstashed_zygote_restored "loader: a hooked JNI method whose ArtMethod page could not be stashed gets its original entry back at cleanup (libzygisk.so is unmapped after it)"
  c_test hook jni_unstashed_later_stashed_restored "loader: a hooked JNI method whose page a later method stashed with the hook in it gets its original entry back at cleanup"
  c_test hook jni_unstashed_module_kept "loader: a module's JNI hook on an ArtMethod page that could not be stashed stays after cleanup"
  c_test hook jni_unstashed_untracked_mapped "loader: a hooked JNI method on an unstashed page that could not be recorded keeps libzygisk.so mapped"
  c_test hook art_page_stashed_once "loader: an ArtMethod page holding two hooked methods is stashed once, and cleanup maps the clean shared page back"
  c_test hook art_page_foreign_word_kept "loader: a word another writer changed on a stashed ArtMethod page is still there after cleanup"
  c_test hook art_page_synced_before_fork "loader: our fork syncs a stashed ArtMethod page into its backup first, so the child inherits other writers' words"
  c_test hook art_page_move_fails "loader: an ArtMethod page that cannot be moved to its backup is not stashed, and the hook in it gets its original entry back at cleanup"
  c_test hook art_page_anon_map_fails "loader: an ArtMethod page whose copy cannot be mapped in its place is moved back, and the hook in it gets its original entry back at cleanup"
  c_test hook art_page_move_back_fails "loader: a stashed ArtMethod page that cannot be moved back at cleanup keeps libzygisk.so mapped"
  c_test hook art_page_reserved_elsewhere "loader: a backup reservation the kernel placed away from its hint is not used for the stash"
  c_test hook jni_missing_class_keeps_names "loader: hooking the JNI methods of a missing class reports each as not hooked and keeps its name and signature"
  c_test hook register_table_race "loader: plt hook registration cannot overflow its table between check and lock"
  c_test hook exclude_table_race "loader: plt hook exclusion cannot overflow its table between check and lock"
  c_test hook module_map_uses_loaded_base "loader: a module loaded by CSOLoader is listed at its loaded image, not at the mapped copy of its file"
  c_test hook plt_commit_registers_library "loader: an API v1-v3 PLT hook commit hands each matching library to PLTI at its ELF header before hooking it"
  c_test hook plt_commit_nothing_registered "loader: an API v1-v3 PLT hook commit with nothing registered succeeds, like the v4 commit"
  c_test hook exempt_fd_without_fds_to_ignore "loader: an fd exempted on a fork variant without fds_to_ignore does not crash the app"
  c_test hook exempt_fd_result "loader: exemptFd (API v4) returns whether the fd stays open"
  c_test hook leaked_fd_closed_as_owner "loader: the child gets zygote's fdsan level back, and a leaked fd a FILE owns is closed without an fdsan abort"
  c_test hook leaked_fd_closed_without_fdsan "loader: a leaked fd is closed where bionic has no fdsan (before Android 10)"
  c_test hook reopen_or_detach_gone_file "loader: an owned fd whose file is gone becomes /dev/null in ReopenOrDetach without an fdsan abort, and its owner can still close it"
  c_test hook reopen_file_gone_file "loader: an owned fd whose file is gone becomes /dev/null in ReopenFile (Android 18) without an fdsan abort, and its owner can still close it"
  c_test hook reopen_present_file "loader: an fd whose file is still there goes untouched to the native ReopenOrDetach or ReopenFile"
  c_test hook failed_unhook_frees_names_once "loader: a PLT unhook that fails after PLTI freed earlier slots' names leaves no freed name to read or free again"
  c_test hook unmatched_unhook_keeps_unhooking "loader: an unhook of a symbol that was never hooked still lets the later hooks be removed"
  c_test hook property_get_unhook_fails "loader: a property_get unhook that fails in zygote neither loads the modules again nor lets a child unmap libzygisk.so under that hook"
  c_test hook property_get_unhooked_once "loader: a property_get unhooked in zygote leaves the child unloader to remove the other hooks and unmap libzygisk.so"
  c_test hook reopen_file_unhooked "loader: where only ReopenFile exists (Android 18) zygote hooks it and the child unloader removes it before unmapping libzygisk.so"
  c_test hook no_reopen_hook_keeps_zygisk "loader: with neither ReopenOrDetach nor ReopenFile hooked the child unloader removes the other hooks and keeps libzygisk.so mapped"
  c_test hook unmap_leaves_no_hook "loader: when the child unloader unmaps libzygisk.so no hook into it is left, with both ReopenOrDetach and ReopenFile present or only ReopenFile"
else
  CC_SKIPPED=$((CC_SKIPPED + 42))
  skip "loader: modules that fail to load are removed from zygiskd by their current index" "submodules not checked out (git submodule update --init)"
  skip "loader: after a removal zygiskd refused, a module asks for its own companion and module dir, not another module's" "submodules not checked out (git submodule update --init)"
  skip "loader: a module that never registers has no specialize hooks called (no stale table memory)" "submodules not checked out (git submodule update --init)"
  skip "loader: an isolated service without an app data dir is specialized without reading a null string" "submodules not checked out (git submodule update --init)"
  skip "loader: zygote releases the process name of every app it forks" "submodules not checked out (git submodule update --init)"
  skip "loader: on the Android 16 QPR2 and 17 forkAndSpecialize forms a module reads isTopApp as is_top_app, not useFifoUi" "submodules not checked out (git submodule update --init)"
  skip "loader: a failed app fork leaves zygote as zygote and hands the failure to the native fork" "submodules not checked out (git submodule update --init)"
  skip "loader: a failed system_server fork runs no module and hands the failure to the native fork" "submodules not checked out (git submodule update --init)"
  skip "loader: specializing in place (no fork) is still handled as the child" "submodules not checked out (git submodule update --init)"
  skip "loader: a JNI method beyond the 32-entry hook table is reported as not hooked" "submodules not checked out (git submodule update --init)"
  skip "loader: a hooked JNI method's ArtMethod page is the clean shared page again after cleanup, not a private copy" "submodules not checked out (git submodule update --init)"
  skip "loader: a hooked JNI method whose ArtMethod page could not be stashed gets its original entry back at cleanup (libzygisk.so is unmapped after it)" "submodules not checked out (git submodule update --init)"
  skip "loader: a hooked JNI method whose page a later method stashed with the hook in it gets its original entry back at cleanup" "submodules not checked out (git submodule update --init)"
  skip "loader: a module's JNI hook on an ArtMethod page that could not be stashed stays after cleanup" "submodules not checked out (git submodule update --init)"
  skip "loader: a hooked JNI method on an unstashed page that could not be recorded keeps libzygisk.so mapped" "submodules not checked out (git submodule update --init)"
  skip "loader: an ArtMethod page holding two hooked methods is stashed once, and cleanup maps the clean shared page back" "submodules not checked out (git submodule update --init)"
  skip "loader: a word another writer changed on a stashed ArtMethod page is still there after cleanup" "submodules not checked out (git submodule update --init)"
  skip "loader: our fork syncs a stashed ArtMethod page into its backup first, so the child inherits other writers' words" "submodules not checked out (git submodule update --init)"
  skip "loader: an ArtMethod page that cannot be moved to its backup is not stashed, and the hook in it gets its original entry back at cleanup" "submodules not checked out (git submodule update --init)"
  skip "loader: an ArtMethod page whose copy cannot be mapped in its place is moved back, and the hook in it gets its original entry back at cleanup" "submodules not checked out (git submodule update --init)"
  skip "loader: a stashed ArtMethod page that cannot be moved back at cleanup keeps libzygisk.so mapped" "submodules not checked out (git submodule update --init)"
  skip "loader: a backup reservation the kernel placed away from its hint is not used for the stash" "submodules not checked out (git submodule update --init)"
  skip "loader: hooking the JNI methods of a missing class reports each as not hooked and keeps its name and signature" "submodules not checked out (git submodule update --init)"
  skip "loader: plt hook registration cannot overflow its table between check and lock" "submodules not checked out (git submodule update --init)"
  skip "loader: plt hook exclusion cannot overflow its table between check and lock" "submodules not checked out (git submodule update --init)"
  skip "loader: a module loaded by CSOLoader is listed at its loaded image, not at the mapped copy of its file" "submodules not checked out (git submodule update --init)"
  skip "loader: an API v1-v3 PLT hook commit hands each matching library to PLTI at its ELF header before hooking it" "submodules not checked out (git submodule update --init)"
  skip "loader: an API v1-v3 PLT hook commit with nothing registered succeeds, like the v4 commit" "submodules not checked out (git submodule update --init)"
  skip "loader: an fd exempted on a fork variant without fds_to_ignore does not crash the app" "submodules not checked out (git submodule update --init)"
  skip "loader: exemptFd (API v4) returns whether the fd stays open" "submodules not checked out (git submodule update --init)"
  skip "loader: the child gets zygote's fdsan level back, and a leaked fd a FILE owns is closed without an fdsan abort" "submodules not checked out (git submodule update --init)"
  skip "loader: a leaked fd is closed where bionic has no fdsan (before Android 10)" "submodules not checked out (git submodule update --init)"
  skip "loader: an owned fd whose file is gone becomes /dev/null in ReopenOrDetach without an fdsan abort, and its owner can still close it" "submodules not checked out (git submodule update --init)"
  skip "loader: an owned fd whose file is gone becomes /dev/null in ReopenFile (Android 18) without an fdsan abort, and its owner can still close it" "submodules not checked out (git submodule update --init)"
  skip "loader: an fd whose file is still there goes untouched to the native ReopenOrDetach or ReopenFile" "submodules not checked out (git submodule update --init)"
  skip "loader: a PLT unhook that fails after PLTI freed earlier slots' names leaves no freed name to read or free again" "submodules not checked out (git submodule update --init)"
  skip "loader: an unhook of a symbol that was never hooked still lets the later hooks be removed" "submodules not checked out (git submodule update --init)"
  skip "loader: a property_get unhook that fails in zygote neither loads the modules again nor lets a child unmap libzygisk.so under that hook" "submodules not checked out (git submodule update --init)"
  skip "loader: a property_get unhooked in zygote leaves the child unloader to remove the other hooks and unmap libzygisk.so" "submodules not checked out (git submodule update --init)"
  skip "loader: where only ReopenFile exists (Android 18) zygote hooks it and the child unloader removes it before unmapping libzygisk.so" "submodules not checked out (git submodule update --init)"
  skip "loader: with neither ReopenOrDetach nor ReopenFile hooked the child unloader removes the other hooks and keeps libzygisk.so mapped" "submodules not checked out (git submodule update --init)"
  skip "loader: when the child unloader unmaps libzygisk.so no hook into it is left, with both ReopenOrDetach and ReopenFile present or only ReopenFile" "submodules not checked out (git submodule update --init)"
fi

# loader requests with a 200 ms ZYGISKD_PEER_TIMEOUT_MS
c_build loader_timeout "$R/tests/c/loader_timeout_test.c" "$R/loader/src/common/socket_utils.c" -DZYGISKD_PEER_TIMEOUT_MS=200
c_test loader_timeout silent_peer "loader: a silent zygiskd fails the request like a closed one, after one timeout"
c_test loader_timeout first_field_then_silent "loader: a zygiskd going silent mid-answer fails the request after one timeout"
c_test loader_timeout backlog_full "loader: connect() to a zygiskd that never accepts gives up after one timeout"
c_test loader_timeout companion_fd_untimed "loader: the companion fd handed to a module carries no timeout"
c_test loader_timeout nonblocking_pipe_retries "loader: read_loop still retries EAGAIN on a non-blocking pipe"
c_test loader_timeout untimed_socket_waits "loader: read_loop still waits on a socket without a timeout"
c_test loader_timeout stop_peer_never_started "test harness: a stand-in zygiskd that never started is never signalled (no kill of pid -1 or 0)"

c_build loader_daemon "$R/tests/c/loader_daemon_test.c" "$R/loader/src/common/socket_utils.c"
c_test loader_daemon get_info_daemon_down "loader rezygiskd_get_info: daemon down leaves an empty, freeable info"
c_test loader_daemon get_info_name_at_eof "loader rezygiskd_get_info: a module.prop ending with name= and no newline keeps the module list"
c_test loader_daemon get_info_name_too_long "loader rezygiskd_get_info: a name line longer than the line buffer is still refused"
c_test loader_daemon read_modules_huge_count "loader rezygiskd_read_modules: a module count whose pointer list would not fit in memory allocates no list"
c_test loader_daemon get_info_huge_count "loader rezygiskd_get_info: a module count whose pointer list would not fit in memory allocates no list"
c_test loader_daemon process_flags_name "loader rezygiskd_get_process_flags: a process name of up to 256 bytes reaches zygiskd whole"
c_test loader_daemon process_flags_long_name "loader rezygiskd_get_process_flags: a process name longer than the 256 bytes zygiskd reads is sent cut to 256 bytes instead of whole"

c_build loader_socket "$R/tests/c/loader_socket_test.c"
c_test loader_socket read_string_value "loader read_string: reads a string"
c_test loader_socket read_string_huge_length "loader read_string: SIZE_MAX length is refused before allocating"
c_test loader_socket read_uint32_full "loader read_uint32_t: reads a full value"
c_test loader_socket read_uint32_short "loader read_uint32_t: short answer is a read failure"

echo "== Makefile dependencies"
# Copies of the real loader/zygiskd/top Makefiles and common.mk build fake
# sources with a stub compiler that writes the object and, given -MF, a
# dependency file naming the headers the source includes. Times are set
# back so that only the file under test is newer than its target. A
# missing make counts like a missing C compiler.
mk_skip() { CC_SKIPPED=$((CC_SKIPPED + 1)); skip "$1" "no make"; }
old() { touch -t 200001010000 "$@"; }
mk_stub_cc() {
  cat > "$S/cc" <<'CCSTUB'
#!/bin/sh
out= src= dep= incs= prev=
for a do
  case $prev in -o) out=$a ;; -MF) dep=$a ;; esac
  case $a in -I*) incs="$incs ${a#-I}" ;; *.c) src=$a ;; esac
  prev=$a
done
echo "$out" >> "$CC_LOG"
: > "$out"
if [ -n "$dep" ]; then
  hdrs=
  for h in $(sed -n 's/^#include "\(.*\)"/\1/p' "$src"); do
    for d in $incs; do if [ -f "$d/$h" ]; then hdrs="$hdrs $d/$h"; break; fi; done
  done
  { echo "$out: $src$hdrs"; for h in $hdrs; do echo "$h:"; done; } > "$dep"
fi
CCSTUB
  chmod +x "$S/cc"
}
# mk_tree <case> <loader|zygiskd>: $C/<part>/Makefile and $C/common.mk copied
# from the repo, one source including one header
mk_tree() {
  new_case "$1"; mk_stub_cc
  MK_DIR="$C/$2"; mkdir -p "$MK_DIR"
  cp "$R/common.mk" "$C/common.mk"; cp "$R/$2/Makefile" "$MK_DIR/Makefile"
  if [ "$2" = loader ]; then
    mkdir -p "$MK_DIR/src/include" "$MK_DIR/src/common"
    MK_SRC=src/common/misc.c MK_HDR=src/include/t.h MK_OBJ="$C/b/obj/debug/loader/x86_64/common/misc.o"
  else
    mkdir -p "$MK_DIR/src"
    MK_SRC=src/utils.c MK_HDR=src/t.h MK_OBJ="$C/b/obj/debug/zygiskd/x86_64/utils.o"
  fi
  printf '#define T 1\n' > "$MK_DIR/$MK_HDR"
  printf '#include "t.h"\nint x = T;\n' > "$MK_DIR/$MK_SRC"
}
# mk_make <ZKSU_VERSION> <goal>...: no git, nothing from the host toolchain
mk_make() {
  mk_version=$1; shift
  (cd "$MK_DIR" && CC_LOG="$C/cc.log" make -s BUILD_DIR="$C/b" BUILD_TYPE=debug ARCH=x86_64 CC="$S/cc" \
    ZKSU_VERSION="$mk_version" VER_CODE=1 COMMIT_HASH=test "$@") >> "$C/out" 2>&1
}
mk_backdate() {
  old "$MK_DIR/$MK_SRC" "$MK_DIR/$MK_HDR" "$MK_DIR/Makefile" "$C/common.mk"
  find "$C/b" -type f -exec touch -t 200001010000 {} +
}
mk_builds() { if [ -f "$C/cc.log" ]; then wc -l < "$C/cc.log" | tr -d ' '; else echo 0; fi; }

for part in loader zygiskd; do
  if ! have make; then
    mk_skip "make $part: an edited header rebuilds the objects that include it"
    mk_skip "make $part: a new version rebuilds the objects that embed it"
    mk_skip "make $part: an edited common.mk rebuilds the objects"
    mk_skip "make $part: clean leaves no build dir behind"
    mk_skip "make $part: clean after a build removes its objects"
    mk_skip "make $part: clean and a build in one call still builds"
    mk_skip "make $part: the same version and toolchain rebuild nothing"
    mk_skip "make $part: another API level rebuilds the objects"
    mk_skip "make $part: another NDK rebuilds the objects"
    mk_skip "make $part: another compiler rebuilds the objects"
    mk_skip "make $part: release objects are compiled with FORTIFY"
    continue
  fi
  mk_tree "mk-$part-hdr" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; touch "$MK_DIR/$MK_HDR"; mk_make v1 "$MK_OBJ"
  expect_eq "make $part: an edited header rebuilds the objects that include it" 2 "$(mk_builds)"
  mk_tree "mk-$part-ver" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; mk_make v2 "$MK_OBJ"
  expect_eq "make $part: a new version rebuilds the objects that embed it" 2 "$(mk_builds)"
  mk_tree "mk-$part-flags" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; touch "$C/common.mk"; mk_make v1 "$MK_OBJ"
  expect_eq "make $part: an edited common.mk rebuilds the objects" 2 "$(mk_builds)"
  mk_tree "mk-$part-clean" "$part"; mk_make v1 clean
  check "make $part: clean leaves no build dir behind" test ! -e "$C/b"
  mk_tree "mk-$part-cleanbuilt" "$part"; mk_make v1 "$MK_OBJ"; mk_make v1 clean
  check "make $part: clean after a build removes its objects" test ! -e "$C/b/obj/debug/$part"
  mk_tree "mk-$part-cleanbuild" "$part"; mk_make v1 clean "$MK_OBJ"
  check "make $part: clean and a build in one call still builds" test -f "$MK_OBJ"
  # the toolchain reaches every object: another one given on the command line rebuilds them
  mk_tree "mk-$part-same" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; mk_make v1 "$MK_OBJ"
  expect_eq "make $part: the same version and toolchain rebuild nothing" 1 "$(mk_builds)"
  mk_tree "mk-$part-api" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; mk_make v1 "$MK_OBJ" API_LEVEL=30
  expect_eq "make $part: another API level rebuilds the objects" 2 "$(mk_builds)"
  mk_tree "mk-$part-ndk" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; mk_make v1 "$MK_OBJ" NDK_PATH="$C/example-ndk"
  expect_eq "make $part: another NDK rebuilds the objects" 2 "$(mk_builds)"
  mk_tree "mk-$part-cc" "$part"; mk_make v1 "$MK_OBJ"; mk_backdate; cp "$S/cc" "$S/cc2"; mk_make v1 "$MK_OBJ" CC="$S/cc2"
  expect_eq "make $part: another compiler rebuilds the objects" 2 "$(mk_builds)"
  # FORTIFY: the NDK compiler does not define it by itself (the loader gets it from common.mk)
  mk_tree "mk-$part-fortify" "$part"
  _rel=$(printf '%s' "$MK_OBJ" | sed 's|/obj/debug/|/obj/release/|')
  _n=$( (cd "$MK_DIR" && make -n BUILD_DIR="$C/b" BUILD_TYPE=release ARCH=x86_64 CC="$S/cc" ZKSU_VERSION=v1 VER_CODE=1 COMMIT_HASH=test "$_rel") 2>&1 | grep -c -- ' -D_FORTIFY_SOURCE=2 ')
  expect_eq "make $part: release objects are compiled with FORTIFY" 1 "$_n"
done

# module step: a copy that fails for an arch that is not the last stops the step (a for loop
# alone ends with the status of its last command); python3 is a stand-in for sign.py
if have make; then
  new_case mk-loops
  TOP="$C/top"; mkdir -p "$TOP/loader/src" "$TOP/zygiskd/src" "$TOP/module/src/META-INF/com/google/android" "$TOP/webroot" "$TOP/scripts"
  cp "$R/Makefile" "$R/common.mk" "$TOP/"
  for f in loader/src/a.c zygiskd/src/a.c webroot/x scripts/sign.py; do : > "$TOP/$f"; done
  for f in customize.sh post-fs-data.sh service.sh uninstall.sh verify.sh sepolicy.rule rezygisk.sh banner.png module.prop \
           META-INF/com/google/android/update-binary META-INF/com/google/android/updater-script; do : > "$TOP/module/src/$f"; done
  printf 'all:\n\t@:\n' > "$TOP/loader/Makefile"; printf 'all:\n\t@:\n' > "$TOP/zygiskd/Makefile"
  printf '#!/bin/sh\nexit 0\n' > "$S/python3"; chmod +x "$S/python3"
  O="$TOP/build/obj/debug"
  for arch in archa archb; do
    mkdir -p "$O/zygiskd/$arch" "$O/loader/$arch/stripped"
    : > "$O/loader/$arch/stripped/libzygisk.so"; : > "$O/loader/$arch/stripped/libzygisk_ptrace.so"
  done
  : > "$O/zygiskd/archb/zygiskd"
  mk_l() { (cd "$TOP" && PATH="$S:$PATH" make BUILD_DIR="$TOP/build" BUILD_TYPE=debug VER_CODE=1 COMMIT_HASH=test ARCHS="archa archb" "$@") >> "$C/out" 2>&1; echo $?; }
  mk_l "$O/loader/.done" "$O/zygiskd/.done" > /dev/null
  # control: with every file present the fixture reaches the stamp, so the failures below come from the loops
  : > "$O/zygiskd/archa/zygiskd"
  _rc=$(mk_l "$TOP/build/module-debug.done")
  expect_eq "make: the module step fixture reaches its stamp with every file present" "rc=0 stamp=made" "rc=$_rc stamp=$([ -e "$TOP/build/module-debug.done" ] && echo made || echo none)"
  rm -f "$TOP/build/module-debug.done" "$O/zygiskd/archa/zygiskd"
  _rc=$(mk_l "$TOP/build/module-debug.done")
  expect_eq "make: a failed copy for an arch that is not the last fails the module step" "rc=2 stamp=none" "rc=$_rc stamp=$([ -e "$TOP/build/module-debug.done" ] && echo made || echo none)"
  # the same for the scripts: the first one missing
  : > "$O/zygiskd/archa/zygiskd"; rm -f "$TOP/module/src/customize.sh"
  _rc=$(mk_l "$TOP/build/module-debug.done")
  expect_eq "make: a failed sed of a script that is not the last fails the module step" "rc=2 stamp=none" "rc=$_rc stamp=$([ -e "$TOP/build/module-debug.done" ] && echo made || echo none)"
else
  mk_skip "make: the module step fixture reaches its stamp with every file present"
  mk_skip "make: a failed copy for an arch that is not the last fails the module step"
  mk_skip "make: a failed sed of a script that is not the last fails the module step"
fi

# loader and zygiskd: an ABI that fails to build and is not the last fails the build (a for loop
# alone ends with the status of its last command); the per-ABI make is a stand-in failing for one ABI
for part in loader zygiskd; do
  if have make; then
    new_case "mk-$part-loop"
    mkdir -p "$C/$part"; cp "$R/common.mk" "$C/common.mk"; cp "$R/$part/Makefile" "$C/$part/Makefile"
    printf '#!/bin/sh\ncase " $* " in *" ARCH=$FAIL_ARCH "*) exit 1 ;; esac\nexit 0\n' > "$S/submake"; chmod +x "$S/submake"
    mk_loop() {
      (cd "$C/$part" && FAIL_ARCH="$1" make -s MAKE="$S/submake" BUILD_DIR="$C/b" BUILD_TYPE=debug VER_CODE=1 COMMIT_HASH=test ARCHS="archa archb" all) >> "$C/out" 2>&1
      echo "rc=$? done=$([ -e "$C/b/obj/debug/$part/.done" ] && echo made || echo none)"
    }
    expect_eq "make $part: every ABI built gives its stamp" "rc=0 done=made" "$(mk_loop none)"
    rm -f "$C/b/obj/debug/$part/.done"
    expect_eq "make $part: an ABI that fails to build and is not the last fails the build" "rc=2 done=none" "$(mk_loop archa)"
  else
    mk_skip "make $part: every ABI built gives its stamp"
    mk_skip "make $part: an ABI that fails to build and is not the last fails the build"
  fi
done

# the plti library follows its submodule's files (csoloader has the same rule)
if have make; then
  mk_tree mk-plti loader
  mkdir -p "$MK_DIR/src/external/plti/src"
  printf 'int p;\n' > "$MK_DIR/src/external/plti/src/plti.c"
  printf 'all:\n\t@mkdir -p $(out) && echo built >> $(out)/../built.log && : > $(out)/libplti.a\n' > "$MK_DIR/src/external/plti/Makefile"
  LIB="$C/b/obj/debug/plti/x86_64/libplti.a"
  mk_make v1 "$LIB"; old "$LIB" "$MK_DIR/src/external/plti/Makefile" "$C/b/obj/debug/loader/x86_64/.version"; touch "$MK_DIR/src/external/plti/src/plti.c"; mk_make v1 "$LIB"
  built=0; [ -f "$C/b/obj/debug/plti/built.log" ] && built=$(wc -l < "$C/b/obj/debug/plti/built.log" | tr -d ' ')
  expect_eq "make loader: an edited submodule source rebuilds its library" 2 "$built"
  # and the toolchain: another API level rebuilds it, the same one does not
  mk_tree mk-plti-api loader; LIB="$C/b/obj/debug/plti/x86_64/libplti.a"
  mkdir -p "$MK_DIR/src/external/plti/src"
  printf 'int p;\n' > "$MK_DIR/src/external/plti/src/plti.c"
  printf 'all:\n\t@mkdir -p $(out) && echo built >> $(out)/../built.log && : > $(out)/libplti.a\n' > "$MK_DIR/src/external/plti/Makefile"
  mk_lib_old() { old "$LIB" "$MK_DIR/src/external/plti/Makefile" "$MK_DIR/src/external/plti/src/plti.c" "$C/b/obj/debug/loader/x86_64/.version"; }
  mk_lib_built() { if [ -f "$C/b/obj/debug/plti/built.log" ]; then wc -l < "$C/b/obj/debug/plti/built.log" | tr -d ' '; else echo 0; fi; }
  mk_make v1 "$LIB"; mk_lib_old; mk_make v1 "$LIB"
  expect_eq "make loader: a submodule library stays built for the same toolchain" 1 "$(mk_lib_built)"
  mk_lib_old; mk_make v1 "$LIB" API_LEVEL=30
  expect_eq "make loader: another API level rebuilds a submodule library" 2 "$(mk_lib_built)"
else
  mk_skip "make loader: an edited submodule source rebuilds its library"
  mk_skip "make loader: a submodule library stays built for the same toolchain"
  mk_skip "make loader: another API level rebuilds a submodule library"
fi

# loader/Makefile run on its own (no BUILD_DIR from the top Makefile): the submodule library is
# built where the loader links it from, the build dir next to loader/, not inside the submodule
if have make; then
  mk_tree mk-plti-standalone loader
  mkdir -p "$MK_DIR/src/external/plti/src"
  printf 'int p;\n' > "$MK_DIR/src/external/plti/src/plti.c"
  printf 'all:\n\t@mkdir -p $(out) && : > $(out)/libplti.a\n' > "$MK_DIR/src/external/plti/Makefile"
  # a goal read after the real Makefile: only the submodule library is built
  printf 'plti-only: $(PLTI_LIB)\n' > "$C/plti-only.mk"
  (cd "$MK_DIR" && CC_LOG="$C/cc.log" make -s BUILD_TYPE=debug ARCH=x86_64 CC="$S/cc" ZKSU_VERSION=v1 VER_CODE=1 COMMIT_HASH=test \
    -f Makefile -f "$C/plti-only.mk" plti-only) >> "$C/out" 2>&1
  _got="linked-from=$([ -f "$C/build/obj/debug/plti/x86_64/libplti.a" ] && echo built || echo missing) in-submodule=$([ -e "$MK_DIR/src/external/build" ] && echo yes || echo no)"
  expect_eq "make loader: run on its own, the submodule library is built where the loader links it from" "linked-from=built in-submodule=no" "$_got"
else
  mk_skip "make loader: run on its own, the submodule library is built where the loader links it from"
fi

# top Makefile: a new version (a new commit) makes every stamp out of date
if have make; then
  new_case mk-top
  TOP="$C/top"; mkdir -p "$TOP/loader/src" "$TOP/zygiskd/src" "$TOP/module/src" "$TOP/webroot" "$TOP/scripts"
  cp "$R/Makefile" "$R/common.mk" "$TOP/"
  for f in loader/src/a.c zygiskd/src/a.c module/src/x webroot/x scripts/sign.py; do : > "$TOP/$f"; done
  # make -q still runs the $(MAKE) lines of an out-of-date stamp: sub-makes that build nothing
  printf 'all:\n\t@:\n' > "$TOP/loader/Makefile"; printf 'all:\n\t@:\n' > "$TOP/zygiskd/Makefile"
  mk_q() { (cd "$TOP" && make -q BUILD_DIR="$TOP/build" BUILD_TYPE=debug VER_CODE="$1" COMMIT_HASH=test "$2") >> "$C/out" 2>&1; echo $?; }
  mk_q 1 "$TOP/build/obj/debug/loader/.done" > /dev/null
  mkdir -p "$TOP/build/obj/debug/loader" "$TOP/build/obj/debug/zygiskd"
  : > "$TOP/build/obj/debug/loader/.done"; : > "$TOP/build/obj/debug/zygiskd/.done"; : > "$TOP/build/module-debug.done"
  find "$TOP" -type f -exec touch -t 200001010000 {} +
  touch -t 200101010000 "$TOP/build/obj/debug/loader/.done" "$TOP/build/obj/debug/zygiskd/.done" "$TOP/build/module-debug.done"
  same="" newv=""
  for st in obj/debug/loader/.done obj/debug/zygiskd/.done module-debug.done; do same="$same $(mk_q 1 "$TOP/build/$st")"; done
  for st in obj/debug/loader/.done obj/debug/zygiskd/.done module-debug.done; do newv="$newv $(mk_q 2 "$TOP/build/$st")"; done
  expect_eq "make: the loader, zygiskd and module stamps stay up to date for the same version" " 0 0 0" "$same"
  expect_eq "make: a new version makes the loader, zygiskd and module stamps out of date" " 1 1 1" "$newv"
  # same version again, then a minimum root version set on the command line
  mk_q 1 "$TOP/build/obj/debug/loader/.done" > /dev/null
  touch -t 200001010000 "$TOP/build/version-debug"
  minv=""
  for st in obj/debug/loader/.done obj/debug/zygiskd/.done module-debug.done; do
    minv="$minv $( (cd "$TOP" && make -q BUILD_DIR="$TOP/build" BUILD_TYPE=debug VER_CODE=1 COMMIT_HASH=test MIN_MAGISK_VERSION=27000 "$TOP/build/$st") >> "$C/out" 2>&1; echo $?)"
  done
  expect_eq "make: a minimum root version set on the command line makes the stamps out of date" " 1 1 1" "$minv"
  # the same for another API level
  mk_q 1 "$TOP/build/obj/debug/loader/.done" > /dev/null
  touch -t 200001010000 "$TOP/build/version-debug"
  apiv=""
  for st in obj/debug/loader/.done obj/debug/zygiskd/.done module-debug.done; do
    apiv="$apiv $( (cd "$TOP" && make -q BUILD_DIR="$TOP/build" BUILD_TYPE=debug VER_CODE=1 COMMIT_HASH=test API_LEVEL=30 "$TOP/build/$st") >> "$C/out" 2>&1; echo $?)"
  done
  expect_eq "make: an API level set on the command line makes the stamps out of date" " 1 1 1" "$apiv"
  # an edited top Makefile (it holds the module recipe) makes the module stamp out of date
  mk_q 1 "$TOP/build/obj/debug/loader/.done" > /dev/null
  find "$TOP" -type f -exec touch -t 200001010000 {} +
  touch -t 200101010000 "$TOP/build/obj/debug/loader/.done" "$TOP/build/obj/debug/zygiskd/.done" "$TOP/build/module-debug.done"
  expect_eq "make: the module stamp stays up to date for an unchanged top Makefile" 0 "$(mk_q 1 "$TOP/build/module-debug.done")"
  touch "$TOP/Makefile"
  expect_eq "make: an edited top Makefile makes the module stamp out of date" 1 "$(mk_q 1 "$TOP/build/module-debug.done")"
else
  mk_skip "make: the loader, zygiskd and module stamps stay up to date for the same version"
  mk_skip "make: a new version makes the loader, zygiskd and module stamps out of date"
  mk_skip "make: a minimum root version set on the command line makes the stamps out of date"
  mk_skip "make: an API level set on the command line makes the stamps out of date"
  mk_skip "make: the module stamp stays up to date for an unchanged top Makefile"
  mk_skip "make: an edited top Makefile makes the module stamp out of date"
fi

# the module id is fixed: the scripts and the daemon use /data/adb/modules/rezygisk only, so an
# id set in the environment does not reach the build
if have make; then
  new_case mk-module-id
  cp "$R/common.mk" "$C/common.mk"
  printf 'include common.mk\nall:\n\t@echo $(MODULE_ID)\n' > "$C/Makefile"
  expect_eq "make: MODULE_ID set in the environment does not change the module id" rezygisk "$(cd "$C" && MODULE_ID=other make -s 2>&1)"
else
  mk_skip "make: MODULE_ID set in the environment does not change the module id"
fi

echo "== WebUI (node)"
# tests/webui/webui_test.mjs imports the real webroot/js files with
# browser and KernelSU stand-ins
NODE_SKIPPED=0
node_test() {
  if ! have node; then
    NODE_SKIPPED=$((NODE_SKIPPED + 1)); skip "$2" "no node"; return
  fi
  d="$W/webui-$1"; mkdir -p "$d"
  if out=$(node "$R/tests/webui/webui_test.mjs" "$1" "$d" 2>&1); then ok "$2"; else bad "$2" "$(printf '%s\n' "$out" | tail -n 6)"; fi
}
node_test error_log_literal "WebUI: error text reaches the log file literally, never as shell code"
node_test error_log_no_error_object "WebUI: an error event without an error object is logged"
node_test rejection_log_literal "WebUI: rejection reason reaches the log file literally, never as shell code"
node_test module_ids_validated "WebUI: module ids outside the module id charset never reach the shell"
node_test credit_link_quoted "WebUI: a credit link reaches am start as one quoted word"
node_test credit_link_exec_throws "WebUI: a credit link whose am start cannot run shows its address once and is not opened beside ksu"
node_test credit_link_without_ksu "WebUI: without KernelSU (desktop browser) a credit link opens instead of throwing"
node_test dev_stand_ins_current "WebUI: the desktop stand-in answers list the shipped languages and the module names the modules page asks for"
node_test error_log_exec_throws "WebUI: a log command whose exec cannot run leaves no unhandled rejection for the error handlers to log again"
node_test module_names_in_order "WebUI: each module shows its own name, also next to modules without one"
node_test home_zygote64_not_injected "WebUI: a 64-bit zygote reported as not injected is shown as not injected"
node_test daemon_reason_shown "WebUI: Home shows why a ReZygiskd is not running, as text"
node_test daemon_reason_readable "WebUI: the ReZygiskd reason on the Home status card has the card's text colour, readable in the light theme"
node_test monitor_reason_shown "WebUI: Actions shows why the monitor stopped, as text, until a button changes the state"
node_test monitor_reason_own_line "WebUI: the monitor reason on Actions sits under the status, not in the title row"
node_test monitor_ctl_binary "WebUI: the monitor buttons use the installed zygisk-ptrace, also on 32-bit-only devices"
node_test actions_listeners_once "WebUI: a monitor button tap runs one command, also after the Actions page was opened several times"
node_test system_theme_follows_choice "WebUI: an OS light/dark switch follows the theme chosen in this session, not the one saved at start"
node_test amoled_after_light_switch_color "WebUI: Amoled chosen after Light sets every color Light set, the switch track included"
node_test rtl_restored "WebUI: opened with Arabic chosen earlier, the page is right to left"
node_test language_switch_retranslates "WebUI: a page re-translated after a language switch reads as the page shown in that language, for every pair of shipped languages"
node_test settings_reload_listeners_once "WebUI: after a language pick reloads the settings page, one tap on a switch flips it once"
node_test language_tap_reloads_settings_only "WebUI: a language tapped while its page still slides in leaves that page shown; otherwise Settings is reloaded once"
node_test language_list_cards "WebUI: the language list shows one card per readable language, none for a trailing newline or a broken file"
node_test language_list_empty "WebUI: an empty language list is reported and shows no card"
node_test first_view_after_switch_once "WebUI: the modules page first opened after a language switch lists each module once"
node_test module_names_escaped "WebUI: module names are shown as text, not parsed as HTML"
node_test modules_state_unreadable "WebUI: the modules page survives an unreadable state.json"
node_test modules_names_unreadable "WebUI: the modules page lists modules when their names cannot be read"

# --- release cleanup (module-ci.sh release): delete only a release the forge still reports as a draft.
# The publish PATCH may be applied by the forge while its reply is lost; deleting on "PUBLISHED != 1"
# alone then removes a published release. Real: log/die/jget/api/cleanup and the publish statements
# (REQ= .. PUBLISHED=1) cut from .forgejo/module-ci.sh; stubbed: curl (fake forge at https://forge.invalid).
if command -v bash >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    RW="$W"/release-cleanup; mkdir -p "$RW/bin"
    {
        echo 'set -euo pipefail'
        echo 'API=https://forge.invalid/api/v1/repos/example/mod RELEASE_ID=7 PUBLISHED=0 SRC_SHA=0123456789abcdef0123456789abcdef01234567'
        echo 'DRAFT_REQUESTED=0 TAG=v9.9-ci7 REQ={}'
        echo 'AUTH_DIR=$(mktemp -d) AUTH_H=$AUTH_DIR/header; : > "$AUTH_H"'
        sed -n '/^log() {/p; /^die() {/p; /^jget() {/,/^print(d)/p; /^api() {/,/^}/p; /^cleanup() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        echo 'trap cleanup EXIT'
        echo 'if [ "$1" = create ]; then RELEASE_ID=""'
        sed -n '/^DRAFT_REQUESTED=1$/,/^RELEASE_ID="\$(api POST \/releases /p' "$R/.forgejo/module-ci.sh"
        echo 'elif [ "$1" = publish ]; then'
        sed -n '/^REQ="\$(python3 -I -c .import json,sys;print(json.dumps({"draft":False/,/^PUBLISHED=1$/p' "$R/.forgejo/module-ci.sh"
        echo 'else die "upload failed"; fi'
    } > "$RW/rel.sh"
    # fake curl: logs "METHOD URL"; POST exits $POST_RC, PATCH $PATCH_RC; GET of the release answers draft=$DRAFT or fails (DRAFT=fail)
    cat > "$RW/bin/curl" <<EOF
#!/bin/sh
m=GET; p=; for a in "\$@"; do [ "\$p" = -X ] && m=\$a; p=\$a; u=\$a; done
echo "\$m \$u" >> "$RW/calls"
case "\$m" in
  POST) exit "\${POST_RC:-0}" ;;
  PATCH) exit "\${PATCH_RC:-0}" ;;
  GET) [ "\$DRAFT" = fail ] && exit 22; printf '{"id": 7, "draft": %s}' "\$DRAFT" ;;
esac
EOF
    chmod 755 "$RW/bin/curl"
    rel() { rel_mode=$1; shift; : > "$RW/calls"; env PATH="$RW/bin:$PATH" TMPDIR="$RW" "$@" bash "$RW/rel.sh" "$rel_mode" > "$RW/err" 2>&1; }
    if ! grep -q '^PUBLISHED=1$' "$RW/rel.sh" || ! grep -q '^cleanup() {' "$RW/rel.sh" || ! grep -q '^api() {' "$RW/rel.sh"; then
        bad "release cleanup: cleanup()/api()/publish statements not found in module-ci.sh"
    else
        rel publish PATCH_RC=28 DRAFT=false; rc=$?
        if [ "$rc" -ne 0 ] && grep -q '^PATCH ' "$RW/calls" && ! grep -q '^DELETE ' "$RW/calls"; then
            ok "release cleanup: failed PATCH, forge reports published: release kept, job fails"
        else bad "release cleanup: failed PATCH, published (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
        rel upload DRAFT=true; rc=$?
        if [ "$rc" -ne 0 ] && grep -qx 'DELETE https://forge.invalid/api/v1/repos/example/mod/releases/7' "$RW/calls"; then
            ok "release cleanup: failure before publish deletes the draft"
        else bad "release cleanup: draft not deleted (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
        rel publish PATCH_RC=28 DRAFT=fail; rc=$?
        if [ "$rc" -ne 0 ] && ! grep -q '^DELETE ' "$RW/calls" && grep -q 'release 7' "$RW/err"; then
            ok "release cleanup: unreadable state: nothing deleted, release id logged"
        else bad "release cleanup: unreadable state (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
        rel publish DRAFT=false; rc=$?
        if [ "$rc" -eq 0 ] && ! grep -q '^DELETE ' "$RW/calls"; then
            ok "release cleanup: good publish deletes nothing, exit 0"
        else bad "release cleanup: good publish (rc=$rc): $(tr '\n' ';' < "$RW/calls")"; fi
        rel create POST_RC=28 DRAFT=true; rc=$?
        if [ "$rc" -ne 0 ] && grep -q '^POST ' "$RW/calls" && ! grep -q '^DELETE ' "$RW/calls" \
          && grep -q 'the draft request for v9.9-ci7 failed or its reply was lost' "$RW/err" && ! grep -q 'unbound variable' "$RW/err"; then
          ok "release cleanup: failed or unanswered draft request: tag logged for a check by hand"
        else bad "release cleanup: lost draft reply (rc=$rc): $(tr '\n' ';' < "$RW/err")"; fi
    fi
else
    skip "release cleanup" "bash/python3 missing"
fi

# --- version of the zip (module-ci.sh release): the build user wrote module.prop, so its versionCode
# and version must be those of the released commit. Real: log/die/prop_get and the statements from the
# unzip of module.prop to VC=, cut from .forgejo/module-ci.sh; a local repository of two commits.
if command -v bash >/dev/null 2>&1 && command -v git >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    NW="$W"/release-ver; mkdir -p "$NW/repo" "$NW/rel"
    {
        echo 'set -euo pipefail; RUN_NUMBER=7 VERSION_CODE_OFFSET=0; eval "${CONF:-}"'
        sed -n '/^log() {/p; /^die() {/p; /^prop_get() {/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^unzip -p "\$REL\/module.zip" module.prop/,/^VC=/p' "$R/.forgejo/module-ci.sh"
        echo 'echo "$VC|$VERSION"'
    } > "$NW/ver.sh"
    if (cd "$NW/repo" && git init -q && for _m in a b; do git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m $_m || exit 1; done) > /dev/null 2>&1; then
        _sha=$(git -C "$NW/repo" rev-parse HEAD); _h=$(git -C "$NW/repo" rev-parse --short=7 HEAD); _h12=$(git -C "$NW/repo" rev-parse --short=12 HEAD)
        # ver_case <name> <versionCode> <version> <want: VC|VERSION or "refused"> [conf]
        ver_case() {
            python3 -I -c 'import sys, zipfile
zipfile.ZipFile(sys.argv[1], "w").writestr("module.prop", "id=x\nversion=%s\nversionCode=%s\n" % (sys.argv[2], sys.argv[3]))' "$NW/rel/module.zip" "$3" "$2"
            got=$(cd "$NW/repo" && env REL="$NW/rel" SRC_SHA="$_sha" CONF="${5:-}" bash "$NW/ver.sh" 2> "$NW/err") || got=fails
            [ "$got" != fails ] || ! grep -q '^ERROR: built version' "$NW/err" || got=refused
            expect_eq "release version of the zip: $1" "$4" "$got"
        }
        ver_case "the commit's own is taken" 2 "v1.0.0 (2-$_h-release)" "2|v1.0.0 (2-$_h-release)-ci7"
        ver_case "a longer short hash and a pre-release name are taken" 2 "v1.0.1-rc.1 (2-$_h12-release)" "2|v1.0.1-rc.1 (2-$_h12-release)-ci7"
        ver_case "a versionCode that is not the number of commits is refused" 2147483647 "v1.0.0 (2-$_h-release)" refused
        ver_case "another number in the version is refused" 2 "v1.0.0 (3-$_h-release)" refused
        ver_case "another commit in the version is refused" 2 "v1.0.0 (2-0000000-release)" refused
        ver_case "other text in the version is refused" 2 "v1.0.0 [x](https://evil.invalid) (2-$_h-release)" refused
        ver_case "a prebuilt zip keeps its own" 9 "v7" "9|v7-ci7" 'prebuilt() { :; }'
    else
        bad "release version of the zip: fixture repository" "git commit failed, not run"
    fi
else
    skip "release version of the zip" "bash/git/unzip/python3 missing"
fi

# --- versionCode (module-ci.sh release): a release is published only above the versionCode the
# manager already has, the update.json on main and every published release. Real: log/die/api and
# the statements from VC=$((BUILT_VC .. to the floor check, cut from .forgejo/module-ci.sh; stubbed:
# curl (a fake forge serving release list pages), git (a local repo whose main holds update.json).
if command -v bash >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
    VW="$W"/release-vc; mkdir -p "$VW/bin" "$VW/forge"
    {
        echo 'set -euo pipefail'
        echo 'API=https://forge.invalid/api/v1/repos/example/mod BUILT_VC=674 VERSION_CODE_OFFSET=0 VERSION_CODE_FLOOR=0'
        echo 'UPDATE_JSON_PATH=.forgejo/update.json'
        echo 'AUTH_DIR=$(mktemp -d) AUTH_H=$AUTH_DIR/header; : > "$AUTH_H"'
        sed -n '/^log() {/p; /^die() {/p; /^api() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^VC=\$((BUILT_VC + VERSION_CODE_OFFSET))$/,/^\[ "\$VC" -ge "\$VERSION_CODE_FLOOR" \]/p' "$R/.forgejo/module-ci.sh"
        echo 'echo "VC=$VC"'
    } > "$VW/vc.sh"
    # fake forge: GET .../releases?limit=50&page=N answers forge/page-N.json, [] past the last page;
    # LIST=fail: every request fails
    cat > "$VW/bin/curl" <<EOF
#!/bin/sh
for a in "\$@"; do u=\$a; done
[ "\$LIST" = fail ] && exit 22
case "\$u" in
  */releases\?limit=50\&page=*) p=\${u##*page=}; if [ -f "$VW/forge/page-\$p.json" ]; then cat "$VW/forge/page-\$p.json"; else echo '[]'; fi ;;
  *) exit 22 ;;
esac
EOF
    chmod 755 "$VW/bin/curl"
    # vc_case <name> <update.json content or "none"> <page-1.json> <page-2.json> <want: VC=N or "fails">
    vc_case() {
        rm -rf "$VW/repo" "$VW/forge"; mkdir -p "$VW/repo/.forgejo" "$VW/forge"
        [ "$2" = none ] || printf '%s\n' "$2" > "$VW/repo/.forgejo/update.json"
        printf '%s\n' "$3" > "$VW/forge/page-1.json"
        [ -z "$4" ] || printf '%s\n' "$4" > "$VW/forge/page-2.json"
        : > "$VW/repo/f"
        if ! (cd "$VW/repo" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t) > /dev/null 2>&1; then
            bad "release versionCode: $1" "fixture: the repository commit failed, not run"; return
        fi
        got=$(cd "$VW/repo" && env PATH="$VW/bin:$PATH" TMPDIR="$VW" ${LIST:+LIST=$LIST} bash "$VW/vc.sh" 2>"$VW/err") || got=fails
        [ "$got" != fails ] || grep -q "^ERROR: " "$VW/err" || got="fails without a die message: $(tail -n 1 "$VW/err")"
        if [ "$got" = "$5" ]; then ok "release versionCode: $1"; else bad "release versionCode: $1" "expected $5, got $got: $(tail -n 1 "$VW/err")"; fi
    }
    rel_entry() { printf '{"id": %s, "draft": %s, "body": "Built by module-release #1.\\nversionCode %s\\nsha256 x"}' "$1" "$2" "$3"; }
    if ! grep -q '^VC=\$((BUILT_VC' "$VW/vc.sh"; then
        bad "release versionCode: VC statements not found in module-ci.sh"
    else
        vc_case "unchanged when above update.json and every release" '{"versionCode": 666}' "[$(rel_entry 3 false 666)]" "" "VC=674"
        vc_case "update.json already at the built versionCode: one above it" '{"versionCode": 674}' "[$(rel_entry 3 false 600)]" "" "VC=675"
        vc_case "highest published release wins over update.json, the first entry, the highest id and drafts" '{"versionCode": 666}' \
            "[$(rel_entry 30 false 671), $(rel_entry 40 true 900)]" "[$(rel_entry 10 false 700)]" "VC=701"
        vc_case "no update.json on main counts as 0" none "[]" "" "VC=674"
        vc_case "update.json versionCode not a number: nothing published" '{"versionCode": "abc"}' "[]" "" "fails"
        vc_case "update.json not JSON: nothing published" 'not json' "[]" "" "fails"
        vc_case "release list not a list: nothing published" '{"versionCode": 1}' '{"message": "x"}' "" "fails"
        LIST=fail; vc_case "unreadable release list: nothing published" '{"versionCode": 1}' "[]" "" "fails"; LIST=
    fi
else
    skip "release versionCode" "bash/python3/git missing"
fi

# --- release changes (module-ci.sh release): the release body lists the first-parent subjects of
# main since the previous published release, CI's own update.json commits left out, as "- " lines
# in a fenced block; anything unreadable gives a "not listed" line, never a failed release. Real:
# log/die/api, CHANGES_MAX and change_list(), and the statements from CHANGES= to the draft REQ=, cut
# from .forgejo/module-ci.sh; stubbed: curl (a fake forge serving release list pages), the release
# clone (a clone -b main, with its tags, of a local repository).
if command -v bash >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
    CW="$W"/release-changes; mkdir -p "$CW/bin"
    {
        echo 'set -euo pipefail'
        echo 'API=https://forge.invalid/api/v1/repos/example/mod RUN_NUMBER=7 DESC="fork main" VC=900 ZIP_SHA=0123abcd'
        echo 'ZIP_NAME=mod-v9.zip UPDATE_URL=https://forge.invalid/example/mod/raw/branch/main/.forgejo/update.json'
        echo 'TAG=v9 ZIP_PREFIX=mod VERSION=v9'
        echo 'AUTH_DIR=$(mktemp -d) AUTH_H=$AUTH_DIR/header; : > "$AUTH_H"'
        sed -n '/^log() {/p; /^die() {/p; /^api() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^CHANGES_MAX=/p; /^change_list() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        echo '[ -z "${CAP:-}" ] || CHANGES_MAX=$CAP'
        echo 'SRC_SHA=$(git rev-parse HEAD)'
        sed -n '/^CHANGES=/,/^REQ=/p' "$R/.forgejo/module-ci.sh"
        echo 'printf "%s" "$BODY" > "$BODY_OUT"; printf "%s" "$REQ" > "$BODY_OUT.req"'
    } > "$CW/changes.sh"
    # fake forge: GET .../releases?limit=50&page=N answers forge/page-N.json, [] past the last page;
    # LIST=fail: every request fails
    cat > "$CW/bin/curl" <<EOF
#!/bin/sh
for a in "\$@"; do u=\$a; done
[ "\$LIST" = fail ] && exit 22
case "\$u" in
  */releases\?limit=50\&page=*) p=\${u##*page=}; if [ -f "$CW/forge/page-\$p.json" ]; then cat "$CW/forge/page-\$p.json"; else echo '[]'; fi ;;
  *) exit 22 ;;
esac
EOF
    chmod 755 "$CW/bin/curl"
    cg() { git -C "$CW/origin" -c user.name=t -c user.email=t@example.invalid "$@"; }
    # origin: v-old and v-prev released at "first"; then CI's update.json commit, a subject made of
    # markup and shell, one with terminal control characters, a merged side branch and a subject
    # shaped like the versionCode line; v-draft and v-tip are tags on the tip
    hostile='fix: ```end``` $(touch "'"$CW"'/pwned") `touch "'"$CW"'/pwned"` "q" '"'s'"' back\slash @someone #12'
    esc_subject=$(printf 'colour: \033[31mred\033[0m')
    rm -rf "$CW/origin"; mkdir -p "$CW/origin"
    if (git -C "$CW/origin" init -q -b main && : > "$CW/origin/f" && cg add f && cg commit -qm first && cg tag v-old && cg tag v-prev \
        && cg commit -q --allow-empty -m 'update.json: v-prev (versionCode 800)' \
        && cg commit -q --allow-empty -m "$hostile" && cg commit -q --allow-empty -m "$esc_subject" \
        && cg checkout -q -b side && cg commit -q --allow-empty -m 'inside the side branch' && cg checkout -q main \
        && cg merge -q --no-ff -m 'Merge side' side && cg commit -q --allow-empty -m 'versionCode 9999' \
        && cg tag v-draft && cg tag v-tip \
        ) > /dev/null 2>&1; then
        # changes_case <name> <page-1.json> <want body tail> [tag the clone is reset to]; PAGE2: page-2.json
        changes_case() {
            rm -rf "$CW/repo" "$CW/forge" "$CW/pwned"; mkdir -p "$CW/forge"
            printf '%s\n' "$2" > "$CW/forge/page-1.json"
            [ -z "${PAGE2:-}" ] || printf '%s\n' "$PAGE2" > "$CW/forge/page-2.json"
            if ! git clone -q -b main "$CW/origin" "$CW/repo" > /dev/null 2>&1; then bad "release changes: $1" "fixture: clone failed, not run"; return; fi
            [ -z "${4:-}" ] || git -C "$CW/repo" reset -q --hard "$4"
            if ! (cd "$CW/repo" && env PATH="$CW/bin:$PATH" TMPDIR="$CW" BODY_OUT="$CW/body" ${LIST:+LIST=$LIST} ${CAP:+CAP=$CAP} bash "$CW/changes.sh") 2>"$CW/err"; then
                bad "release changes: $1" "the release stopped: $(tail -n 3 "$CW/err")"; return
            fi
            # the body starts with the 4 lines it always had, its only versionCode line is VC's, and the
            # JSON sent to the forge carries the body as it is
            got=$(python3 -I - "$CW/body" "$CW/body.req" "$3" "$CW/pwned" <<'PY'
import json, os, re, sys
body = open(sys.argv[1]).read()
head = ["versionCode 900", "sha256 0123abcd  mod-v9.zip", "updateJson https://forge.invalid/example/mod/raw/branch/main/.forgejo/update.json", ""]
lines = body.split("\n")
vcs = [m.group(1) for l in lines for m in [re.fullmatch(r"versionCode ([0-9]+)", l.strip())] if m]
problems = []
if not re.fullmatch(r"Built by module-release #7 from [0-9a-f]{12} \(fork main\)\.", lines[0]) or lines[1:5] != head: problems.append("head lines: %r" % lines[:5])
if vcs != ["900"]: problems.append("versionCode lines: %r" % vcs)
if json.loads(open(sys.argv[2]).read())["body"] != body: problems.append("REQ body differs from BODY")
if os.path.exists(sys.argv[4]): problems.append("a subject ran as shell code")
want = sys.argv[3].replace("\\n", "\n")
if "\n".join(lines[5:]) != want: problems.append("changes:\n%s\nexpected:\n%s" % ("\n".join(lines[5:]), want))
print("\n".join(problems))
PY
)
            if [ -z "$got" ]; then ok "release changes: $1"; else bad "release changes: $1" "$got"; fi
        }
        crel() { printf '{"tag_name": "%s", "draft": %s, "body": "Built by module-release #1.\\nversionCode %s\\nsha256 x"}' "$1" "$2" "$3"; }
        pages="[$(crel v-old false 700), $(crel v-prev false 800), $(crel v-draft true 950)]"
        hostile_line=$(printf '%s' "$hostile")
        changes_case "the subjects since the previous release, newest first, control characters, CI's update.json commits and side branch commits left out" "$pages" \
            "Changes since v-prev:\\n\`\`\`\\n- versionCode 9999\\n- Merge side\\n- colour: [31mred[0m\\n- $hostile_line\\n\`\`\`"
        CAP=2; changes_case "a list longer than CHANGES_MAX ends with the count left out" "$pages" \
            "Changes since v-prev:\\n\`\`\`\\n- versionCode 9999\\n- Merge side\\n- ... and 2 more\\n\`\`\`"; CAP=
        changes_case "nothing since the previous release" "$pages" "Changes since v-prev: none" v-prev
        changes_case "no earlier published release: not listed" "[$(crel v-draft true 950)]" "Changes: not listed (no earlier release on this history)"
        changes_case "previous release tag not in this history: not listed" "[$(crel v-gone false 800)]" "Changes: not listed (no earlier release on this history)"
        changes_case "previous release tag on a commit after this one: not listed" "[$(crel v-tip false 850)]" "Changes: not listed (no earlier release on this history)" v-prev
        PAGE2="[$(crel v-old false 700)]"; changes_case "a later list page with a lower versionCode keeps the pick" "[$(crel v-prev false 800)]" \
            "Changes since v-prev:\\n\`\`\`\\n- versionCode 9999\\n- Merge side\\n- colour: [31mred[0m\\n- $hostile_line\\n\`\`\`"; PAGE2=
        changes_case "a release whose tag_name is not a plain tag name is never picked" "[$(crel v-prev false 800), $(crel 'v-tip x' false 990)]" \
            "Changes since v-prev:\\n\`\`\`\\n- versionCode 9999\\n- Merge side\\n- colour: [31mred[0m\\n- $hostile_line\\n\`\`\`"
        changes_case "a release list that is not a JSON list: not listed, the release goes on" '{}' "Changes: not listed (the release list could not be read)"
        LIST=fail; changes_case "unreadable release list: not listed, the release goes on" "$pages" "Changes: not listed (the release list could not be read)"; LIST=
    else
        bad "release changes: fixture repository could not be built, not run"
    fi
else
    skip "release changes" "bash/python3/git missing"
fi

# --- release changelog (module-ci.sh release): the update.json "changelog" is the raw/branch/main URL
# of the change list file the release commits next to update.json (CHANGES_FILE in module-ci.conf),
# so the root manager shows the changes since the previous release; a "not listed" list still gives
# a markdown file and a valid update.json; without CHANGES_FILE the CHANGELOG_PATH link is kept.
# Real: load_conf() with .forgejo/module-ci.conf, log/die/api, change_list(), the CHANGELOG_URL
# block, the CHANGES= line and the update.json commit step with its push, cut from
# .forgejo/module-ci.sh; stubbed: curl (a fake forge serving one release list page), git_auth (plain
# git; with RACE set a foreign commit lands on main right before the first push, or before each),
# sleep, origin (a local bare repository).
if command -v bash >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
    LW="$W"/release-changelog; rm -rf "$LW"; mkdir -p "$LW/bin"
    {
        echo 'set -euo pipefail'
        echo 'SERVER_URL=https://forge.invalid REPOSITORY=example/mod API=https://forge.invalid/api/v1/repos/example/mod'
        sed -n '/^load_conf() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        echo 'load_conf "$CONF"'
        echo 'VERSION="v9 (900-0123abc-release)-ci7" VC=900 ZIP_URL=https://forge.invalid/example/mod/releases/download/v9/mod-v9.zip'
        echo 'AUTH_DIR=$(mktemp -d) AUTH_H=$AUTH_DIR/header; : > "$AUTH_H"'
        cat <<'EOF'
sleep() { :; }
git_auth() {
    if [ "$1" = push ] && { [ "${RACE:-}" = each ] || { [ "${RACE:-}" = once ] && [ ! -e .git/raced ]; }; }; then
        : > .git/raced
        git --git-dir="$ORIGIN" update-ref refs/heads/main "$(git --git-dir="$ORIGIN" commit-tree 'main^{tree}' -p main -m foreign)"
    fi
    git "$@"
}
EOF
        sed -n '/^log() {/p; /^die() {/p; /^api() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^CHANGES_MAX=/p; /^change_list() {/,/^}/p' "$R/.forgejo/module-ci.sh"
        echo 'SRC_SHA=$(git rev-parse HEAD)'
        sed -n '/^CHANGELOG_URL=""/,/^fi/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^CHANGES=/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^# update.json (and the fork-owned module.prop) in main/,/^got=""/p' "$R/.forgejo/module-ci.sh"
    } > "$LW/changelog.sh"
    cat > "$LW/bin/curl" <<EOF
#!/bin/sh
for a in "\$@"; do u=\$a; done
[ "\$LIST" = fail ] && exit 22
case "\$u" in
  */releases\?limit=50\&page=1) cat "$LW/page-1.json" ;;
  */releases\?limit=50\&page=*) echo '[]' ;;
  *) exit 22 ;;
esac
EOF
    chmod 755 "$LW/bin/curl"
    printf '%s\n' '[{"tag_name": "v-prev", "draft": false, "body": "Built by module-release #1.\nversionCode 800\nsha256 x"}]' > "$LW/page-1.json"
    # a conf without CHANGES_FILE (the shape before it existed): load_conf's own default applies
    sed 's/^CHANGES_FILE=.*/CHANGELOG_PATH=README.md/' "$R/.forgejo/module-ci.conf" > "$LW/old.conf"
    lg() { git -C "$LW/seed" -c user.name=t -c user.email=t@example.invalid "$@"; }
    if (git init -q -b main "$LW/seed" && printf 'readme\n' > "$LW/seed/README.md" && lg add README.md && lg commit -qm first && lg tag v-prev \
        && lg commit -q --allow-empty -m 'feat: an example change' \
        && git clone -q --bare "$LW/seed" "$LW/origin.git") > /dev/null 2>&1; then
        LSEED=$(git -C "$LW/seed" rev-parse main)
        # changelog_case <name> <want change list text, "" = no file> <want update.json changelog URL>
        changelog_case() {
            rm -rf "$LW/repo" "$LW/check"
            git -C "$LW/origin.git" update-ref refs/heads/main "$LSEED"
            if ! git clone -q -b main "$LW/origin.git" "$LW/repo" > /dev/null 2>&1; then bad "release changelog: $1" "fixture: clone failed, not run"; return; fi
            if ! (cd "$LW/repo" && env -u CHANGES_FILE PATH="$LW/bin:$PATH" TMPDIR="$LW" CONF="${CASE_CONF:-$R/.forgejo/module-ci.conf}" ${LIST:+LIST=$LIST} ORIGIN="$LW/origin.git" RACE="${RACE:-}" \
                GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
                bash "$LW/changelog.sh") > "$LW/out" 2>&1; then
                if [ "${RACE:-}" = each ] && grep -qx 'ERROR: push of update.json failed' "$LW/out"; then ok "release changelog: $1"; return; fi
                bad "release changelog: $1" "the release stopped: $(tail -n 3 "$LW/out")"; return
            fi
            if [ "${RACE:-}" = each ]; then bad "release changelog: $1" "the release went on: $(tail -n 3 "$LW/out")"; return; fi
            if ! git clone -q -b main "$LW/origin.git" "$LW/check" > /dev/null 2>&1; then bad "release changelog: $1" "fixture: pushed main not readable"; return; fi
            files=$(git -C "$LW/check" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ')
            got=$(python3 -I -c '
import json, os, sys
repo, want, url, files = sys.argv[1:5]
problems = []
try:
    d = json.load(open(os.path.join(repo, ".forgejo/update.json")))
    if d.get("changelog") != url: problems.append("update.json changelog %r, expected %r" % (d.get("changelog"), url))
    if d.get("versionCode") != 900: problems.append("update.json versionCode %r" % d.get("versionCode"))
except ValueError as e:
    problems.append("update.json is not valid JSON: %s" % e)
f = os.path.join(repo, ".forgejo/changelog.md")
if want:
    exp = "# ReZygisk v9 (900-0123abc-release)-ci7\n\n" + want.replace("\\n", "\n") + "\n"
    if not os.path.exists(f): problems.append("no .forgejo/changelog.md on the pushed main")
    elif open(f).read() != exp: problems.append("changelog.md:\n%s\nexpected:\n%s" % (open(f).read(), exp))
    if files.split() != [".forgejo/changelog.md", ".forgejo/update.json"]: problems.append("the release commit holds: %s" % files)
elif os.path.exists(f): problems.append("a changelog.md was committed without CHANGES_FILE")
print("\n".join(problems))' "$LW/check" "$2" "$3" "$files")
            if [ "${RACE:-}" = once ] && [ "$(git -C "$LW/check" log --format=%s | sed -n 2p)" != foreign ]; then got="$got the commit that landed on main in between is not below the release's"; fi
            if [ -z "$got" ]; then ok "release changelog: $1"; else bad "release changelog: $1" "$got"; fi
        }
        changelog_case "update.json links the change list file committed with it, holding the changes since the previous release" \
            "Changes since v-prev:\\n\`\`\`\\n- feat: an example change\\n\`\`\`" "https://forge.invalid/example/mod/raw/branch/main/.forgejo/changelog.md"
        LIST=fail; changelog_case "unreadable release list: the file says not listed, update.json stays valid" \
            "Changes: not listed (the release list could not be read)" "https://forge.invalid/example/mod/raw/branch/main/.forgejo/changelog.md"; LIST=
        RACE=once; changelog_case "a commit that lands on main before the push is kept, and update.json and the change list file are committed on top of it" \
            "Changes since v-prev:\\n\`\`\`\\n- feat: an example change\\n\`\`\`" "https://forge.invalid/example/mod/raw/branch/main/.forgejo/changelog.md"
        RACE=each; changelog_case "main moves before every push: the release stops with an error" "" ""; RACE=
        if grep -q CHANGES_FILE "$LW/old.conf" || ! grep -qx 'CHANGELOG_PATH=README.md' "$LW/old.conf"; then
            bad "release changelog: without CHANGES_FILE" "fixture: module-ci.conf has no CHANGES_FILE line to replace, not run"
        else
            CASE_CONF="$LW/old.conf"; changelog_case "a conf without CHANGES_FILE links the CHANGELOG_PATH file at the released commit, no change list file" \
                "" "https://forge.invalid/example/mod/raw/commit/$LSEED/README.md"; CASE_CONF=
        fi
    else
        bad "release changelog: fixture repository could not be built, not run"
    fi
else
    skip "release changelog" "bash/python3/git missing"
fi

# --- release input (module-ci.sh release): the release is of the dispatched commit itself. A src
# file and a merge.bundle the build user left in .ci-out are not read: nothing is fetched, merged or
# pushed. Real: log/die and the statements from the build-results check to the zip copy, cut from
# .forgejo/module-ci.sh; the work tree is a local repo with two commits.
if command -v bash >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
    PW="$W"/release-src; rm -rf "$PW"; mkdir -p "$PW/repo" "$PW/out" "$PW/rel"
    {
        echo 'set -euo pipefail'
        sed -n '/^log() {/p; /^die() {/p' "$R/.forgejo/module-ci.sh"
        sed -n '/^# build results are data owned by the build user/,/^cp "\$OUT\/module.zip" "\$REL\/module.zip"$/p' "$R/.forgejo/module-ci.sh"
        echo 'echo "SRC_SHA=$SRC_SHA DESC=$DESC"'
    } > "$PW/src.sh"
    if (cd "$PW/repo" && git init -q && : > a && git add a && git -c user.name=t -c user.email=t@example.invalid commit -qm a \
        && : > b && git add b && git -c user.name=t -c user.email=t@example.invalid commit -qm b) > /dev/null 2>&1; then
        _base=$(git -C "$PW/repo" rev-parse HEAD~1); _other=$(git -C "$PW/repo" rev-parse HEAD)
        printf '%s\n%s\n' "$_other" "$_other" > "$PW/out/src"; : > "$PW/out/merge.bundle"
        echo 'fork main' > "$PW/out/desc"; : > "$PW/out/module.zip"
        got=$(cd "$PW/repo" && env OUT="$PW/out" REL="$PW/rel" BASE_SHA="$_base" UPSTREAM_URL="$PW/none" UPSTREAM_BRANCH=main \
            bash "$PW/src.sh" 2> "$PW/err") || got="fails: $(tail -n 1 "$PW/err")"
        if [ "$got" = "SRC_SHA=$_base DESC=fork main" ] && [ -f "$PW/rel/module.zip" ]; then
            ok "release: a src and merge.bundle the build user left are not read, the dispatched commit is released"
        else
            bad "release: a src and merge.bundle the build user left are not read, the dispatched commit is released" "got $got"
        fi
    else
        bad "release input: fixture repository" "git commit failed, not run"
    fi
else
    skip "release input" "bash/git missing"
fi

# build step (module-ci.sh build): whatever the build user started is killed after the build,
# failed or not. setpriv and chown are stubs: the stub runs only the build-user step and records
# every other call without running it (here the test user may well be the build uid, and
# `kill -9 -- -1` would end this session). A script with a kill that does not go through setpriv
# is never run.
if ! command -v bash >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
    skip "module-ci.sh build step" "bash/git missing"
else
    BW="$(mktemp -d "$W/case.XXXXXX")"; mkdir -p "$BW/bin"
    cat > "$BW/bin/setpriv" <<'EOF'
#!/bin/sh
all="$*"
while [ $# -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done
[ "$1" = bash ] && [ "${3:-}" = build-user ] && exec "$@"
case " $all " in *" kill "*) echo "kill-requested $all" ;; *) echo "not-run $all" ;; esac >> "${0%/*}/log"
env | sed -n 's/^\([^=]*TOKEN[^=]*\)=.*/token-seen \1/p' >> "${0%/*}/log"
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' > "$BW/bin/chown"
    chmod 755 "$BW/bin/setpriv" "$BW/bin/chown"
    # bw_kill_lines <script>: lines holding a kill, pkill, killall or killall5 word (comment lines
    # skipped), except the one build-user kill run through setpriv exactly as module-ci.sh writes it;
    # status 0 when there is one. An allowlist: no other shape of a line is trusted.
    bw_kill_ok='    env -i PATH="$PATH" setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?'
    bw_kill_lines() {
        awk -v ok="$bw_kill_ok" '/^[[:space:]]*#/ { next }
            /(^|[^A-Za-z0-9_])(kill|pkill|killall|killall5)([^A-Za-z0-9_]|$)/ && $0 != ok { print NR ":" $0; found = 1 }
            END { exit !found }' "$1"
    }
    # bw_log <file>: where the setpriv stub writes, by a link beside it (the kill gets no environment)
    bw_log() { : > "$1"; ln -sfn "$1" "$BW/bin/log"; }
    bw_log "$BW/stub.log"
    "$BW/bin/setpriv" --reuid=1000 --regid=1000 --clear-groups touch "$BW/marker"
    if [ ! -e "$BW/marker" ] && grep -q "^not-run .*touch" "$BW/stub.log"; then
        ok "setpriv stub: a call other than the build-user step is recorded, not run"
    else bad "setpriv stub: a call other than the build-user step is recorded, not run" "$(cat "$BW/stub.log")"; fi
    printf '%s\n' 'x() {' '    # the kill below' "$bw_kill_ok" '    pkill -9 -U "$BUILD_UID"' '    setpriv --reuid=1 true && pkill -9 -U 1' \
        '    : "${X#y}"; killall5 -9' '    setpriv --reuid=1 true & pkill -9 -U 1' '    setpriv --reuid=1 true "$(pkill -9 -U 1)"' \
        '    setpriv --reuid=1 true `killall -9 x`' '    setpriv --reuid=1 true < <(pkill -9 -U 1)' '    setpriv --reuid=1 kill -9 -- -1' '}' > "$BW/kills.sh"
    # every line but the exempt one (3) and the comment (2): 4 to 11
    _want=$(awk 'NR >= 4 && NR <= 11 { print NR ":" $0 }' "$BW/kills.sh")
    if [ "$(bw_kill_lines "$BW/kills.sh")" = "$_want" ] && ! bw_kill_lines "$R/.forgejo/module-ci.sh" > /dev/null; then
        ok "setpriv stub: a kill outside setpriv is found, module-ci.sh has none"
    else bad "setpriv stub: a kill outside setpriv is found, module-ci.sh has none" "$(bw_kill_lines "$BW/kills.sh"; bw_kill_lines "$R/.forgejo/module-ci.sh")"; fi
    # build_step <ok|failed>: a work tree with this module-ci.sh and a conf whose build() passes or fails
    build_step() {
        _b="$BW/$1"; mkdir -p "$_b/.forgejo"
        cp "$R/.forgejo/module-ci.sh" "$_b/.forgejo/"
        if [ "$1" = ok ]; then
            printf 'build() { echo zip > "$OUT/module.zip"; }\n' > "$_b/.forgejo/module-ci.conf"
        else
            printf 'build() { echo "stub build failed" >&2; return 1; }\n' > "$_b/.forgejo/module-ci.conf"
        fi
        (cd "$_b" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t) > /dev/null 2>&1
        bw_log "$_b/setpriv.log"
        if [ "$(PATH="$BW/bin:$PATH" command -v setpriv)" != "$BW/bin/setpriv" ]; then
            bad "build step $1: setpriv stub not first on PATH, not run"; return
        fi
        if _k=$(bw_kill_lines "$_b/.forgejo/module-ci.sh"); then bad "build step $1: kill outside setpriv, not run" "$_k"; return; fi
        _rc=0
        (cd "$_b" && env PATH="$BW/bin:$PATH" SERVER_URL=https://forge.invalid \
            REPOSITORY=owner/repo BASE_SHA="$(git rev-parse HEAD)" bash .forgejo/module-ci.sh build "$_b") > "$_b/out.log" 2>&1 || _rc=$?
        if [ "$1" = ok ]; then _want=0; [ -f "$_b/.ci-out/module.zip" ] && _res=zip || _res=missing
        else _want=1; grep -q "stub build failed" "$_b/out.log" && _res=stub-failure || _res=missing; fi
        if [ "$([ "$_rc" = 0 ] && echo 0 || echo 1)" = "$_want" ] && [ "$_res" != missing ] \
            && ! grep -q "unbound variable" "$_b/out.log" && grep -q 'kill-requested .*--reuid=1000 .*kill -9 -- -1' "$_b/setpriv.log"; then
            ok "module-ci.sh build step $1: exit as expected, build user's processes killed"
        else
            bad "module-ci.sh build step $1 (rc=$_rc, $_res, kills: $(grep -c kill-requested "$_b/setpriv.log")): $(tail -n 2 "$_b/out.log" | tr '\n' ' ')"
        fi
    }
    build_step ok
    build_step failed

    # A release builds only upstream commits that are already on main (merged and gated there):
    # an upstream tip that is not an ancestor of the dispatched commit stops the build step before
    # it merges or builds anything. Upstream is a local bare repo.
    # up_case <ahead|merged> <name>
    up_case() {
        _b="$BW/up-$1"; _u="$BW/upstream-$1.git"; mkdir -p "$_b/.forgejo"
        cp "$R/.forgejo/module-ci.sh" "$_b/.forgejo/"
        printf 'UPSTREAM_URL="%s"\nUPSTREAM_BRANCH=main\nbuild() { echo zip > "$OUT/module.zip"; }\n' "$_u" > "$_b/.forgejo/module-ci.conf"
        (cd "$_b" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t) > /dev/null 2>&1
        git init -q --bare "$_u" && git -C "$_b" push -q "$_u" HEAD:refs/heads/main
        if [ "$1" = ahead ]; then
            git clone -q -b main "$_u" "$BW/upclone-$1" && git -C "$BW/upclone-$1" -c user.name=u -c user.email=u@example.invalid \
                commit -q --allow-empty -m "upstream commit not on main" && git -C "$BW/upclone-$1" push -q origin HEAD:refs/heads/main
        fi
        _base=$(git -C "$_b" rev-parse HEAD); _tip=$(git --git-dir="$_u" rev-parse main 2>/dev/null)
        # the fixture itself: ahead = a child of the dispatched commit, merged = the dispatched commit
        if [ "$1" = ahead ]; then _fx=$(git --git-dir="$_u" rev-parse "main^" 2>/dev/null); else _fx=$_tip; fi
        if [ -z "$_tip" ] || [ "$_fx" != "$_base" ] || { [ "$1" = ahead ] && [ "$_tip" = "$_base" ]; }; then
            bad "build step upstream $2: fixture setup failed, not run"; return
        fi
        bw_log "$_b/setpriv.log"
        if [ "$(PATH="$BW/bin:$PATH" command -v setpriv)" != "$BW/bin/setpriv" ]; then
            bad "build step upstream $2: setpriv stub not first on PATH, not run"; return
        fi
        if _k=$(bw_kill_lines "$_b/.forgejo/module-ci.sh"); then bad "build step upstream $2: kill outside setpriv, not run" "$_k"; return; fi
        _rc=0
        (cd "$_b" && env PATH="$BW/bin:$PATH" SERVER_URL=https://forge.invalid \
            REPOSITORY=owner/repo BASE_SHA="$_base" bash .forgejo/module-ci.sh build "$_b") > "$_b/out.log" 2>&1 || _rc=$?
        _got="rc=$([ "$_rc" = 0 ] && echo 0 || echo 1) zip=$([ -f "$_b/.ci-out/module.zip" ] && echo yes || echo no) head=$([ "$(git -C "$_b" rev-parse HEAD)" = "$_base" ] && echo base || echo moved)"
        if [ "$1" = ahead ]; then
            _want="rc=1 zip=no head=base"
            grep -q "^ERROR: upstream [0-9a-f]* has commits not on main" "$_b/out.log" || _got="$_got (no refusal message)"
        else _want="rc=0 zip=yes head=base"; fi
        [ "$_want" = "$_got" ] || _got="$_got; log: $(tail -n 2 "$_b/out.log" | tr '\n' ' ')"
        expect_eq "module-ci.sh build step upstream: $2" "$_want" "$_got"
    }
    up_case ahead "a tip not yet on main stops the build, nothing merged or built"
    up_case merged "a tip already on main builds"

    # After the build, root reads .ci-out/upstream-desc and writes .ci-out/desc, which the build user
    # owned: a link it leaves there (or .ci-out replaced by a link) must not turn them into root's read
    # or write of a file elsewhere. build() plants the link to a victim outside the work tree; the
    # step must fail, leave the victim as it was and copy none of it into desc.
    # upstream-desc is the source note of prebuilt(): one that build() leaves is not read
    # out_case <id> <name> <statements run after module.zip was written> <ok|refused|unread> [build]
    out_case() {
        _b="$BW/out-$1"; _v="$BW/victim-$1"; mkdir -p "$_b/.forgejo" "$_v"
        printf 'victim line\n' > "$_v/file"
        cp "$R/.forgejo/module-ci.sh" "$_b/.forgejo/"
        printf 'V="%s"\n%s() { echo zip > "$OUT/module.zip"; %s; }\n' "$_v" "${5:-prebuilt}" "$3" > "$_b/.forgejo/module-ci.conf"
        (cd "$_b" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t) > /dev/null 2>&1
        bw_log "$_b/setpriv.log"
        if [ "$(PATH="$BW/bin:$PATH" command -v setpriv)" != "$BW/bin/setpriv" ]; then
            bad "build step results $2: setpriv stub not first on PATH, not run"; return
        fi
        if _k=$(bw_kill_lines "$_b/.forgejo/module-ci.sh"); then bad "build step results $2: kill outside setpriv, not run" "$_k"; return; fi
        _rc=0
        (cd "$_b" && env -u WORK -u OUT -u BUILD_UID PATH="$BW/bin:$PATH" SERVER_URL=https://forge.invalid \
            REPOSITORY=owner/repo BASE_SHA="$(git rev-parse HEAD)" bash .forgejo/module-ci.sh build "$_b") > "$_b/out.log" 2>&1 || _rc=$?
        # what root wrote as desc, never read through a link (the victim is checked on its own)
        _desc=$( { [ -L "$_b/.ci-out" ] || [ -L "$_b/.ci-out/desc" ] || [ "$_b/.ci-out/desc" -ef "$_v/file" ] || cat "$_b/.ci-out/desc"; cat "$_v/dir/desc"; } 2>/dev/null)
        _got="rc=$([ "$_rc" = 0 ] && echo 0 || echo 1) victim=$(cat "$_v/file" 2>/dev/null | tr '\n' ' ')desc=$_desc"
        if [ "$4" = ok ]; then _want="rc=0 victim=victim line desc=made-up note"
        elif [ "$4" = unread ]; then _want="rc=0 victim=victim line desc="
        else _want="rc=1 victim=victim line desc="; grep -q '^ERROR: .* is not a ' "$_b/out.log" || _got="$_got (no refusal message)"; fi
        grep -q 'kill-requested .*--reuid=1000 .*kill -9 -- -1' "$_b/setpriv.log" || _got="$_got (no kill recorded)"
        # a desc root wrote behind a replaced .ci-out may be empty: its existence is the write
        [ ! -e "$_v/dir/desc" ] || _got="$_got (desc written behind the link)"
        [ "$_want" = "$_got" ] || _got="$_got; log: $(tail -n 2 "$_b/out.log" | tr '\n' ' ')"
        expect_eq "module-ci.sh build step results: $2" "$_want" "$_got"
    }
    out_case plain "a regular upstream-desc is used" 'echo "made-up note" > "$OUT/upstream-desc"' ok
    out_case forged "an upstream-desc that build() left is not read" 'echo "made-up note" > "$OUT/upstream-desc"' unread build
    out_case desclink "desc left as a symlink: refused, nothing written through it" 'ln -s "$V/file" "$OUT/desc"' refused
    out_case updesclink "upstream-desc left as a symlink: refused, nothing read through it" 'ln -s "$V/file" "$OUT/upstream-desc"' refused
    out_case outlink ".ci-out replaced by a symlink: refused, nothing written through it" 'mv "$OUT" "$V/dir" && ln -s "$V/dir" "$OUT"' refused
    out_case deschard "desc left as a hard link: refused, nothing written through it" 'ln "$V/file" "$OUT/desc"' refused
    out_case updeschard "upstream-desc left as a hard link: refused, nothing read through it" 'ln "$V/file" "$OUT/upstream-desc"' refused

    # The runner gives the Release step, which has the release token, what the command files of the
    # Build step hold (forgejo-runner 13.3.0, act/runner/step.go: mode 0666 in one folder). The build
    # user must not reach them, a changed one stops the step, and the kill that runs as the build
    # user carries none of the step's tokens.
    # cmd_case <id> <name> <statements run by build()> <done|text of the error> [setup statements]
    cmd_case() {
        _b="$BW/cmd-$1"; _act="$BW/act-$1"; mkdir -p "$_b/.forgejo" "$_act"; chmod 755 "$_act"
        for _f in env path output state summary; do : > "$_act/$_f"; chmod 666 "$_act/$_f"; done
        cp "$R/.forgejo/module-ci.sh" "$_b/.forgejo/"
        printf 'ACT="%s"\nbuild() { echo zip > "$OUT/module.zip"; stat -c "%%a" "$ACT"/* > "$OUT/modes"; %s; }\n' "$_act" "$3" > "$_b/.forgejo/module-ci.conf"
        (cd "$_b" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t) > /dev/null 2>&1
        bw_log "$_b/setpriv.log"
        if [ "$(PATH="$BW/bin:$PATH" command -v setpriv)" != "$BW/bin/setpriv" ]; then
            bad "command files $2: setpriv stub not first on PATH, not run"; return
        fi
        if _k=$(bw_kill_lines "$_b/.forgejo/module-ci.sh"); then bad "command files $2: kill outside setpriv, not run" "$_k"; return; fi
        _rc=0
        (cd "$_b"; export GITHUB_ACTIONS=true GITHUB_ENV="$_act/env" GITHUB_PATH="$_act/path" GITHUB_OUTPUT="$_act/output" \
            GITHUB_STATE="$_act/state" GITHUB_STEP_SUMMARY="$_act/summary" FORGEJO_TOKEN=made-up GITHUB_TOKEN=made-up
         eval "${5:-:}"
         env PATH="$BW/bin:$PATH" SERVER_URL=https://forge.invalid REPOSITORY=owner/repo \
            BASE_SHA="$(git rev-parse HEAD)" bash .forgejo/module-ci.sh build "$_b") > "$_b/out.log" 2>&1 || _rc=$?
        if [ "$4" = done ]; then
            _want="rc=0 modes=600 600 600 600 600 "
            _got="rc=$_rc modes=$(tr '\n' ' ' < "$_b/.ci-out/modes")"
            grep -q '^kill-requested ' "$_b/setpriv.log" || _got="$_got (no kill recorded)"
            ! grep -q '^token-seen ' "$_b/setpriv.log" || _got="$_got (tokens in the environment of the kill)"
        else
            _want="rc=1 error desc=no"
            _got="rc=$_rc $(grep '^ERROR: ' "$_b/out.log" | grep -qF -e "$4" && echo error || echo no-error) desc=$([ -e "$_b/.ci-out/desc" ] && echo yes || echo no)"
        fi
        [ "$_want" = "$_got" ] || _got="$_got; log: $(tail -n 2 "$_b/out.log" | tr '\n' ' ')"
        expect_eq "module-ci.sh build step command files: $2" "$_want" "$_got"
    }
    cmd_case plain "closed to the build user, and no token in the kill's environment" : done
    for _f in env path output state summary; do
        cmd_case "add-$_f" "a line added to $_f stops the step" "echo BASH_ENV=/evil >> \"\$ACT/$_f\"" "command files were changed"
    done
    cmd_case swap "another file in the place of env stops the step" 'cp "$ACT/env" "$ACT/n"; chmod 600 "$ACT/n"; mv "$ACT/n" "$ACT/env"' "command files were changed"
    cmd_case folder "a folder others can write in stops the step" : "others can write in the folder" 'chmod 777 "$_act"'
    cmd_case link "a link stops the step" : "is not a regular file of this user" 'mv "$_act/env" "$_act/real"; ln -s real "$_act/env"'
    cmd_case none "a runner that names no files stops the step" : "the runner names no GITHUB_ENV" 'unset GITHUB_ENV GITHUB_PATH'
fi

# the job builds the dispatched commit even when main has moved since: the steps whose run text
# clones or calls `module-ci.sh build` run against a local bare repo whose main has a commit after
# BASE_SHA. The fixture's .forgejo/module-ci.sh is a marker script that records which commit's copy
# ran; the real pipeline is never reachable from here. Run blocks are read without PyYAML.
wf_dispatched() {
  _wf=$W/workflow
  mkdir -p "$_wf/job" "$_wf/forge/owner" "$_wf/seed/.forgejo" || return 1
  git init -q --bare "$_wf/forge/owner/repo.git" && git init -q "$_wf/seed" || return 1
  for _c in dispatched later-on-main; do
    printf '#!/bin/sh\necho "%s $*" >> "$MARKER_LOG"\n' "$_c" > "$_wf/seed/.forgejo/module-ci.sh"
    (cd "$_wf/seed" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm "$_c") || return 1
    [ "$_c" = dispatched ] && _base=$(git -C "$_wf/seed" rev-parse HEAD)
  done
  git -C "$_wf/seed" push -q "$_wf/forge/owner/repo.git" HEAD:refs/heads/main || return 1
  python3 -I - "$R/.forgejo/workflows/module-release.yml" > "$_wf/steps.sh" <<'PY'
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text or "module-ci.sh build" in text:
        print("(\n" + text + "\n)")
PY
  : > "$_wf/marker.log"
  (cd "$_wf/job" && env SERVER_URL="file://$_wf/forge" REPOSITORY=owner/repo BASE_SHA="$_base" \
    MARKER_LOG="$_wf/marker.log" sh "$_wf/steps.sh") > "$_wf/out.log" 2>&1 || { tail -n 2 "$_wf/out.log"; return 1; }
  [ "$(git -C "$_wf/job/src" rev-parse HEAD)" = "$_base" ] && [ "$(cat "$_wf/marker.log")" = "dispatched build src" ] \
    || { echo "     ran: $(tr '\n' ';' < "$_wf/marker.log")"; return 1; }
}
if command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
  check "workflow: checkout and build use the dispatched commit after main moved" wf_dispatched
else
  skip "workflow dispatched-commit check" "python3/git missing"
fi

# an interrupted run ends and removes its scratch dir: the trap lines at the top of this file
# run in a child shell that sends TERM to itself (its own $$, never a pid from here); the
# child must end with 130 before its next statement, its scratch dir gone
new_case trap-term
sed -n "/^trap /p" "$R/tests/run.sh" > "$C/traps.sh"
printf '%s\n' 'W=$(mktemp -d "$1/w.XXXXXX") || exit 9' 'echo "$W" > "$1/wdir"' '. "$1/traps.sh"' 'kill -TERM $$' 'echo continued > "$1/continued"' > "$C/child.sh"
sh "$C/child.sh" "$C" > "$C/out" 2>&1
_rc=$?
_wd=$(cat "$C/wdir" 2>/dev/null)
_got="rc=$_rc continued=$([ -e "$C/continued" ] && echo yes || echo no) scratch=$([ -n "$_wd" ] && [ ! -e "$_wd" ] && echo removed || echo left)"
expect_eq "run.sh: TERM ends the run at once and removes its scratch dir" "rc=130 continued=no scratch=removed" "$_got"

# a case dir that is not a repository (git init failed) never resolves to one above $W: the
# statements at the top of this file run with W under a decoy repository of the test's own
if have git; then
  _gc="$W/git-ceiling"; mkdir -p "$_gc/decoy/w/case"
  git init -q "$_gc/decoy" > /dev/null 2>&1
  sed -n "/^unset GIT_DIR /p; /^export GIT_CEILING_DIRECTORIES=/p" "$R/tests/run.sh" > "$_gc/top.sh"
  # control: without a ceiling the case dir resolves to the decoy (its init worked)
  _gd_found=$(cd "$_gc/decoy/w/case" && env -u GIT_CEILING_DIRECTORIES git rev-parse --absolute-git-dir 2>&1)
  if [ "$_gd_found" != "$_gc/decoy/.git" ]; then
    bad "git: a case dir outside any repository does not resolve to one above the scratch dir" "no decoy repository above the case dir: $_gd_found"
  elif (W="$_gc/decoy/w"; . "$_gc/top.sh"; cd "$W/case" && git rev-parse --git-dir) > "$_gc/out" 2>&1; then
    bad "git: a case dir outside any repository does not resolve to one above the scratch dir" "$(cat "$_gc/out")"
  else
    ok "git: a case dir outside any repository does not resolve to one above the scratch dir"
  fi
else
  skip "git: a case dir outside any repository does not resolve to one above the scratch dir" "no git"
fi

# the git calls of this file use the case's own repository also when the caller set GIT_DIR:
# the unset at the top of this file runs with GIT_DIR naming a decoy repository under $W
if have git; then
  _gd="$W/git-dir"; mkdir -p "$_gd/case"
  git init -q --bare "$_gd/decoy.git" > /dev/null 2>&1
  sed -n "/^unset GIT_DIR /p" "$R/tests/run.sh" > "$_gd/top.sh"
  _got=$(export GIT_DIR="$_gd/decoy.git"; . "$_gd/top.sh"; cd "$_gd/case" && git init -q && git rev-parse --absolute-git-dir 2>&1)
  expect_eq "git: a GIT_DIR set by the caller is not used" "$_gd/case/.git" "$_got"
else
  skip "git: a GIT_DIR set by the caller is not used" "no git"
fi

if have bash; then
# release env: an environment entry whose name is no shell identifier stays exported in bash and
# reaches every child; release mode must drop it. Real: the start block cut from module-ci.sh, then a
# child (env) that records its environment.
XW="$W/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$R/.forgejo/module-ci.sh"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
if (cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1 && grep -q '^XENV_OUT=' "$XW/env" && ! grep -q -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env"; then
    ok "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do"
else
    bad "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do: $(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null) in the child, $(tail -n 1 "$XW/err")"
fi

# release token: the token is a shell variable of module-ci.sh only; no child (curl, git, python3,
# unzip) carries it in its environment, and the workflow's fetch of module-ci.sh runs without it.
# Real: the statements from the RELEASE_TOKEN check through git_auth(), cut from module-ci.sh, and
# the Release step's run block, cut from the workflow; stubbed: curl, git and bash, which record
# whether RELEASE_TOKEN is in their environment.
EW="$W/release-env"; mkdir -p "$EW/bin"
{
    echo 'set -euo pipefail'
    echo 'SERVER_URL=https://forge.invalid REPOSITORY=example/mod'
    awk '/^: "\$\{RELEASE_TOKEN:\?\}"/ { on = 1 } on { print } on && /^git_auth\(\) \{/ { g = 1 } g && /^}$/ { exit }' "$R/.forgejo/module-ci.sh"
    echo 'api GET /releases > /dev/null'
    echo 'git_auth version > /dev/null'
} > "$EW/env.sh"
awk '/- name: Release/ { r = 1; next }
     r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
     on && /^ *$/ { print ""; next }
     on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' "$R/.forgejo/workflows/module-release.yml" > "$EW/step.sh"
for t in curl git bash; do
    printf '#!/bin/sh\nif [ -n "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ]; then echo "%s token-in-env"; else echo "%s clean"; fi >> "%s"\n' "$t" "$t" "$EW/calls" > "$EW/bin/$t"
    chmod 755 "$EW/bin/$t"
done
REALBASH="$(command -v bash)"
: > "$EW/calls"
if ! grep -q '^git_auth() {' "$EW/env.sh" || ! grep -q '^api() {' "$EW/env.sh"; then
    bad "release token: RELEASE_TOKEN check, api() or git_auth() not found in module-ci.sh"
elif env PATH="$EW/bin:$PATH" TMPDIR="$EW" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=fixture-token RUN_NUMBER=7 "$REALBASH" "$EW/env.sh" > "$EW/err" 2>&1 \
    && [ "$(sort "$EW/calls" | tr '\n' ' ')" = "curl clean git clean " ]; then
    ok "release token: module-ci.sh runs curl and git without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN in their environment"
else
    bad "release token: in a child's environment: $(tr '\n' ' ' < "$EW/calls") $(tail -n 1 "$EW/err")"
fi
: > "$EW/calls"
if ! grep -q 'module-ci.sh release' "$EW/step.sh"; then
    bad "release token: the Release step's run block was not found in the workflow"
elif (cd "$EW" && env PATH="$EW/bin:$PATH" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=fixture-token SERVER_URL=https://forge.invalid \
        REPOSITORY=example/mod BASE_SHA=0123 RUN_NUMBER=7 "$REALBASH" -e step.sh) > "$EW/step.err" 2>&1 \
    && [ "$(tr '\n' ' ' < "$EW/calls")" = "curl clean bash token-in-env " ]; then
    ok "release token: the Release step fetches module-ci.sh without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN, the script gets it"
else
    bad "release token: Release step children: $(tr '\n' ' ' < "$EW/calls") $(tail -n 1 "$EW/step.err")"
fi

else
  skip "release token environment" "no bash"
fi

# module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
# a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
# no error line) from a reader that quits after line 1
if have bash; then
PGD="$W/pipefail"; mkdir -p "$PGD"
{ printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$R/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1); pg_rc=$?
check "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" [ "$pg_rc:$pg_out" = "0:v=v1-first" ]
else
  skip "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" "no bash"
fi

echo "passed $PASSED failed $FAILED skipped $SKIPPED"
if [ "$FAILED" -ne 0 ]; then exit 1; fi
if [ "${REZYGISK_REQUIRE_NODE:-}" = 1 ] && [ "$NODE_SKIPPED" -ne 0 ]; then
  echo "REZYGISK_REQUIRE_NODE=1: $NODE_SKIPPED node case(s) skipped"
  exit 1
fi
if [ "${REZYGISK_REQUIRE_CC:-}" = 1 ] && [ "$CC_SKIPPED" -ne 0 ]; then
  echo "REZYGISK_REQUIRE_CC=1: $CC_SKIPPED C case(s) skipped"
  exit 1
fi
exit 0
