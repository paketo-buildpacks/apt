#!/usr/bin/env bash
# Tests the dependency-mirror logic in bin/buildlib.sh (issue #12) by sourcing
# the real production functions: bare BP_DEPENDENCY_MIRROR acts as the default
# mirror for all repositories and per-host BP_DEPENDENCY_MIRROR_<ENCODED_HOST>
# variables (hostname uppercased, "." -> "_", "-" -> "__") override it for
# exact repository hosts. Because this sources bin/buildlib.sh (not a copy),
# it catches regressions in the actual code used by bin/build. Every scenario
# runs in a command-substitution subshell so exported variables never leak.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/buildlib.sh
source "${SCRIPT_DIR}/../bin/buildlib.sh"

pass=0
fail=0

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name"
    echo "  expected:"
    echo "$expected" | sed 's/^/    /'
    echo "  actual:"
    echo "$actual" | sed 's/^/    /'
    fail=$((fail + 1))
  fi
}

assert_same_file() {
  local name="$1" actual="$2" expected="$3"
  if cmp -s "$actual" "$expected"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name"
    diff -u "$expected" "$actual" | sed 's/^/  /' || true
    fail=$((fail + 1))
  fi
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Emits "RC=<ok|ERR>", table rows as "KEY|URL" lines, and "FPL=<len>".
collect_view() {
  local t="$1" rc=ok
  if ! collect_dependency_mirrors "$t"; then rc=ERR; fi
  printf 'RC=%s\n' "$rc"
  awk -F'\t' 'NF >= 2 { print $1 "|" $2 }' "$t"
  printf 'FPL=%s\n' "${#DEP_MIRROR_FINGERPRINT}"
}

# ---------------------------------------------------------------------------
# collect_dependency_mirrors
# ---------------------------------------------------------------------------

res=$( ( unset BP_DEPENDENCY_MIRROR 2>/dev/null || true; \
         for v in $(compgen -v 'BP_DEPENDENCY_MIRROR' || true); do unset "$v"; done; \
         collect_view "$WORKDIR/c1.tbl" ) )
assert_eq "collect: nothing configured -> empty table, empty fingerprint" \
  "RC=ok
FPL=0" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR="  https://user:sekret999@proxy.internal/mirror///  "; collect_view "$WORKDIR/c2.tbl" ) )
assert_eq "collect: bare default accepted under sentinel key; trim/trailing-slash normalized" \
  "RC=ok
BP_DEPENDENCY_MIRROR|https://user:sekret999@proxy.internal/mirror
FPL=64" "$res"

fp=$( ( export BP_DEPENDENCY_MIRROR="https://user:sekret999@proxy.internal/mirror"
        collect_dependency_mirrors "$WORKDIR/c2b.tbl"; printf '%s' "$DEP_MIRROR_FINGERPRINT" ) )
case "$fp" in
  *sekret999*) echo "FAIL: collect: fingerprint must hide raw configuration"; fail=$((fail + 1)) ;;
  *) echo "PASS: collect: hashed fingerprint hides URLs/credentials from layers"; pass=$((pass + 1)) ;;
esac

res=$( ( export BP_DEPENDENCY_MIRROR="ftp://nope"; collect_view "$WORKDIR/c3.tbl" ) 2>/dev/null )
assert_eq "collect: invalid bare default fails fast" "RC=ERR
FPL=0" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR_ARCHIVE_UBUNTU_COM=https://m.internal/a
         export BP_DEPENDENCY_MIRROR_PORTS_UBUNTU_COM=https://m.internal/p/
         export BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM=https://m.internal/sec
         export BP_DEPENDENCY_MIRROR_US_ARCHIVE_UBUNTU_COM=https://m.internal/us
         collect_view "$WORKDIR/c4.tbl" ) )
assert_eq "collect: per-host vars parsed, keys kept, rows sorted, URLs normalized" \
  "RC=ok
ARCHIVE_UBUNTU_COM|https://m.internal/a
PORTS_UBUNTU_COM|https://m.internal/p
SECURITY_UBUNTU_COM|https://m.internal/sec
US_ARCHIVE_UBUNTU_COM|https://m.internal/us
FPL=64" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR_us_archive_ubuntu_com=https://m.internal/us
         collect_view "$WORKDIR/c5.tbl" ) )
assert_eq "collect: lowercase per-host variable names are accepted and uppercased" \
  "RC=ok
US_ARCHIVE_UBUNTU_COM|https://m.internal/us
FPL=64" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR__LEADING_=https://m.internal/a
         export BP_DEPENDENCY_MIRROR_TRAILING_=https://m.internal/a
         export BP_DEPENDENCY_MIRROR_HAS___TRIPLE=https://m.internal/a
         export BP_DEPENDENCY_MIRROR_VALID_ONE=https://m.internal/ok
         collect_view "$WORKDIR/c6.tbl" ) 2>/dev/null )
assert_eq "collect: implausible encoded names skipped with warning, valid kept" \
  "RC=ok
VALID_ONE|https://m.internal/ok
FPL=64" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR_AB_COM=https://a.internal
         export BP_DEPENDENCY_MIRROR_ab_COM=https://b.internal
         collect_view "$WORKDIR/c7.tbl" ) 2>/dev/null )
assert_eq "collect: case-colliding host definitions rejected" "RC=ERR
FPL=0" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM="ftp://wrong-scheme"
         collect_view "$WORKDIR/c8.tbl" ) 2>/dev/null )
assert_eq "collect: per-host entry validates its URL" "RC=ERR
FPL=0" "$res"

res=$( ( export BP_DEPENDENCY_MIRROR="   "
         export BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM=""
         collect_view "$WORKDIR/c9.tbl" ) )
assert_eq "collect: empty/whitespace-only values behave as unset" "RC=ok
FPL=0" "$res"

# ---------------------------------------------------------------------------
# apply_dependency_mirrors
# ---------------------------------------------------------------------------

fixture_classic() { # $1=path — classic one-line sources with every shape
  cat > "$1" <<'EOF'
deb http://archive.ubuntu.com/ubuntu noble main restricted universe multiverse
deb http://us.archive.ubuntu.com/ubuntu noble-updates main
deb https://security.ubuntu.com/ubuntu noble-security main restricted
deb http://ports.ubuntu.com/ubuntu-ports/ noble main universe
deb-src http://archive.ubuntu.com/ubuntu noble-updates universe
deb [arch=amd64 signed-by=/usr/share/keyrings/k.gpg] http://extra.node-1.archive.ubuntu.com/ubuntu noble main
deb [signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main
deb http://download.docker.com/docker-ubuntu noble stable
deb http://localhost:3142/cache/archive.ubuntu.com/ubuntu noble main
deb http://tok:pw@pkgs.corp.example/internal focal main

# a comment mentioning http://archive.ubuntu.com/ubuntu stays verbatim
EOF
}

# A1: bare default mirrors EVERY plain host (incl. third-party); port/userinfo
#     authorities guarded; options/comments/blank lines byte-preserved.
a="$WORKDIR/a1.list"; fixture_classic "$a"
(
  export BP_DEPENDENCY_MIRROR="https://umbrella.internal/"
  T="$WORKDIR/tbl1"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$a"
)
cat > "$WORKDIR/a1.exp" <<'EOF'
deb https://umbrella.internal/ubuntu noble main restricted universe multiverse
deb https://umbrella.internal/ubuntu noble-updates main
deb https://umbrella.internal/ubuntu noble-security main restricted
deb https://umbrella.internal/ubuntu-ports/ noble main universe
deb-src https://umbrella.internal/ubuntu noble-updates universe
deb [arch=amd64 signed-by=/usr/share/keyrings/k.gpg] https://umbrella.internal/ubuntu noble main
deb [signed-by=/usr/share/keyrings/google-chrome.gpg] https://umbrella.internal/linux/chrome/deb/ stable main
deb https://umbrella.internal/docker-ubuntu noble stable
deb http://localhost:3142/cache/archive.ubuntu.com/ubuntu noble main
deb http://tok:pw@pkgs.corp.example/internal focal main

# a comment mentioning http://archive.ubuntu.com/ubuntu stays verbatim
EOF
assert_same_file "apply: default umbrella mirror hits every plain host; guards intact" "$a" "$WORKDIR/a1.exp"

# A2: a per-host variable wins over the default for its exact host only.
a="$WORKDIR/a2.list"; fixture_classic "$a"
(
  export BP_DEPENDENCY_MIRROR="https://dflt.internal/all"
  export BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM="https://sec.internal/security"
  T="$WORKDIR/tbl2"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$a"
)
got=$(sed -n '1,3p' "$a")
exp=$'deb https://dflt.internal/all/ubuntu noble main restricted universe multiverse\ndeb https://dflt.internal/all/ubuntu noble-updates main\ndeb https://sec.internal/security/ubuntu noble-security main restricted'
assert_eq "apply: per-host variable overrides default for that host only" "$exp" "$got"

# A3: per-host variables only (no default): mapped hosts rewrite; unmapped
#     hosts fall through to direct downloads — incl. country-code subdomains,
#     which are DISTINCT hosts from their parent domain.
a="$WORKDIR/a3.list"; fixture_classic "$a"
(
  export BP_DEPENDENCY_MIRROR_ARCHIVE_UBUNTU_COM="https://main.internal/mirror"
  export BP_DEPENDENCY_MIRROR_PORTS_UBUNTU_COM="https://arm.internal/ports-mirror"
  T="$WORKDIR/tbl3"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$a"
)
got=$(sed -n '1,5p' "$a")
exp=$'deb https://main.internal/mirror/ubuntu noble main restricted universe multiverse\ndeb http://us.archive.ubuntu.com/ubuntu noble-updates main\ndeb https://security.ubuntu.com/ubuntu noble-security main restricted\ndeb https://arm.internal/ports-mirror/ubuntu-ports/ noble main universe\ndeb-src https://main.internal/mirror/ubuntu noble-updates universe'
assert_eq "apply: entries-only rewrites exact hosts only, subdomains stay distinct" "$exp" "$got"

# A4: {originalHost} expansion works in both the default and a per-host base.
printf 'deb http://archive.ubuntu.com/ubuntu noble main\ndeb https://dl.google.com/linux/chrome/deb/ stable main\n' > "$WORKDIR/a4.list"
(
  export BP_DEPENDENCY_MIRROR="https://cache.corp.example/{originalHost}"
  export BP_DEPENDENCY_MIRROR_DL_GOOGLE_COM="https://gh.corp.example/{originalHost}/chrome"
  T="$WORKDIR/tbl4"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$WORKDIR/a4.list"
)
got=$(cat "$WORKDIR/a4.list")
exp=$'deb https://cache.corp.example/archive.ubuntu.com/ubuntu noble main\ndeb https://gh.corp.example/dl.google.com/chrome/linux/chrome/deb/ stable main'
assert_eq "apply: {originalHost} expands in default and per-host bases" "$exp" "$got"

# A5: deb822 .sources files pass through completely untouched on this change
#     (active support lands in a follow-up).
cat > "$WORKDIR/a5.sources" <<'EOF'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: noble noble-updates
Components: main restricted
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
cp "$WORKDIR/a5.sources" "$WORKDIR/a5.ref"
(
  export BP_DEPENDENCY_MIRROR="https://umbrella.internal"
  T="$WORKDIR/tbl5"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$WORKDIR/a5.sources"
)
assert_same_file "apply: deb822 .sources pass through untouched (support lands separately)" "$WORKDIR/a5.sources" "$WORKDIR/a5.ref"

# A6: edge shapes: bracketed-option spacing preserved, file:// target base,
#     original path kept verbatim (including odd double slashes), and an
#     unmapped host untouched when no default is configured.
printf 'deb [signed-by=/etc/apt/keyrings/x.gpg arch=i386,amd64] http://archive.ubuntu.com/ubuntu focal main\ndeb http://security.ubuntu.com/ubuntu///jammy-security main\ndeb https://download.docker.com/linux/ubuntu stable channel\n' > "$WORKDIR/a6.list"
(
  export BP_DEPENDENCY_MIRROR_ARCHIVE_UBUNTU_COM="file:///srv/apt-mirror/ubuntu"
  export BP_DEPENDENCY_MIRROR_DOWNLOAD_DOCKER_COM="https://docker.internal/proxy///"
  T="$WORKDIR/tbl6"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$WORKDIR/a6.list"
)
got=$(cat "$WORKDIR/a6.list")
exp=$'deb [signed-by=/etc/apt/keyrings/x.gpg arch=i386,amd64] file:///srv/apt-mirror/ubuntu/ubuntu focal main\ndeb http://security.ubuntu.com/ubuntu///jammy-security main\ndeb https://docker.internal/proxy/linux/ubuntu stable channel'
assert_eq "apply: file:// targets, options kept, original path verbatim, unmapped skipped" "$exp" "$got"

# A7: nothing configured -> perfect no-op, bytes identical.
a="$WORKDIR/a7.list"; fixture_classic "$a"; cp "$a" "$WORKDIR/a7.ref"
(
  T="$WORKDIR/tbl7"; collect_dependency_mirrors "$T"; apply_dependency_mirrors "$T" "$a"
)
assert_same_file "apply: no configuration leaves sources byte-identical" "$a" "$WORKDIR/a7.ref"

echo ""
echo "Total: $((pass + fail))  Passed: $pass  Failed: $fail"
[[ "$fail" -eq 0 ]]
