#!/usr/bin/env bash
# Shared buildpack logic, sourced by bin/build and the test suite.
# Not executed directly.

# build_effective_aptfile
# Builds the effective Aptfile in the current working directory by merging a
# physical Aptfile (if present) with the BP_APT_PACKAGES and BP_APT_REPOS
# environment variables, then sorting and de-duplicating the result.
#
# Entries are combined so that a physical Aptfile and the env vars can be used
# together safely:
#   * Physical Aptfile lines are kept as-is.
#   * BP_APT_PACKAGES is a space-separated list of packages.
#   * BP_APT_REPOS is a pipe-separated list ('|' separates entries) of
#     ':repo:deb' / ':repo:key' lines.
# Blank lines are stripped and the result is sorted + uniq'd.
build_effective_aptfile() {
  local merged_aptfile
  merged_aptfile=$(mktemp)

  # 1. Physical Aptfile (if present)
  if [[ -f Aptfile ]]; then
    cat Aptfile >> "$merged_aptfile"
  fi

  # 2. Packages from BP_APT_PACKAGES (space-separated)
  if [[ -n "${BP_APT_PACKAGES:-}" ]]; then
    echo "${BP_APT_PACKAGES}" | tr -s '[:space:]' '\n' >> "$merged_aptfile"
  fi

  # 3. Repositories/keys from BP_APT_REPOS (pipe-separated; '|' separates entries)
  if [[ -n "${BP_APT_REPOS:-}" ]]; then
    echo "${BP_APT_REPOS}" | tr '|' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' >> "$merged_aptfile"
  fi

  # 4. Combine, strip blank lines, sort, and de-duplicate, then write the Aptfile.
  grep -v -s -e '^$' "$merged_aptfile" | sort | uniq > Aptfile
  rm -f "$merged_aptfile"
}

# --- apt mirrors --------------------------------------------------------------
#
# Implements Paketo's standard dependency-mirror mechanism for apt sources
# (see paketo.io/docs/howto/configuration/#dependency-mirrors), so builds in
# restricted networks can fetch indexes/.debs from internal mirrors:
#
#   BP_DEPENDENCY_MIRROR=<url>                     default for EVERY repository
#   BP_DEPENDENCY_MIRROR_<ENCODED_HOST>=<url>      per-exact-host override
#
# <ENCODED_HOST> is the repository hostname uppercased with "." encoded as "_"
# and "-" encoded as "__" (e.g. ARCHIVE_UBUNTU_COM for archive.ubuntu.com).
# Country-code subdomains are distinct hosts needing their own entry. Overrides win over the default;
# hosts with neither fall through to direct downloads. Unknown-but-well-formed
# hostnames are simply inert; shapes that cannot encode a legal hostname
# (leading/trailing "_", triple or longer "_" runs) are skipped with a
# warning. Because apt indexes/.debs are this buildpack's dependency
# downloads, the bare default intentionally also redirects third-party apt
# repositories, matching other Paketo buildpacks.
# The dependency-mirror binding variant is not consumed yet.
#
# Invalid URLs, whitespace-free non-http(s)/file values and conflicting
# definitions (same host twice, incl. case collisions of variable names) fail
# fast with the offending variable named; empty or whitespace-only values
# behave as unset.

# apt_mirror_normalize <label> <value>
# Validates a single mirror value and prints its normalized form (surrounding
# whitespace and trailing slashes stripped, no trailing newline). An empty or
# whitespace-only value prints nothing and succeeds: empty means "not
# configured". Returns 1 with a message naming <label> on stderr if the value
# is not an absolute http(s)/file URL free of internal whitespace.
apt_mirror_normalize() {
  local name="$1" value="$2" normalized had_chars=0
  if printf '%s' "$value" | tr -d '[:space:]' | grep -q .; then
    had_chars=1
  fi
  normalized="$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  while [ -n "$normalized" ] && [ "${normalized%/}" != "$normalized" ] && [ "${normalized%://}" = "$normalized" ]; do
    normalized="${normalized%/}"
  done
  if [ -z "$normalized" ]; then
    if [ "$had_chars" -eq 1 ]; then
      printf 'ERROR: %s must be an absolute http(s)/file URL without whitespace, got "%s"\n' "$name" "$value" >&2
      return 1
    fi
    return 0
  fi
  if ! printf '%s' "$normalized" | grep -Eq '^(https?|file)://[^[:space:]]+$'; then
    printf 'ERROR: %s must be an absolute http(s)/file URL without whitespace, got "%s"\n' "$name" "$value" >&2
    return 1
  fi
  printf '%s' "$normalized"
}

# _apt_mirror_hash <file>
# Prints a stable digest of the file's contents (used as a cache-busting
# fingerprint that never stores raw mirror URLs / credentials in a layer).
_apt_mirror_hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum < "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 < "$1" | cut -d' ' -f1
  else
    cksum < "$1" | tr -d ' \n'
  fi
}

# collect_dependency_mirrors <table-file>
# Reads BP_DEPENDENCY_MIRROR and every BP_DEPENDENCY_MIRROR_<ENCODED_HOST>
# variable from the environment and writes resolved rows
# "<KEY><TAB><NORMALIZED-URL>" to <table-file>, sorted by KEY. The bare
# default is stored under the reserved key "BP_DEPENDENCY_MIRROR" (a legal
# hostname can never encode to that exact string). Keys are uppercased;
# ENCODED_HOST names are validated for plausibility (see module header).
# Returns 1 (message on stderr) for invalid URLs or colliding host keys.
# Sets DEP_MIRROR_FINGERPRINT: hash over the table, empty when unconfigured.
collect_dependency_mirrors() {
  local table="$1" name key value norm rows dup_key
  : > "$table"
  DEP_MIRROR_FINGERPRINT=""
  rows="$(mktemp)"
  for name in $(compgen -v 'BP_DEPENDENCY_MIRROR' | LC_ALL=C sort); do
    value="${!name}"
    if ! printf '%s' "$value" | tr -d '[:space:]' | grep -q .; then
      continue  # empty/whitespace-only behaves as unset
    fi
    if [ "$name" = "BP_DEPENDENCY_MIRROR" ]; then
      key="BP_DEPENDENCY_MIRROR"
    else
      key="$(printf '%s' "${name#BP_DEPENDENCY_MIRROR_}" | LC_ALL=C tr 'a-z' 'A-Z')"
      if [ -z "$key" ] || printf '%s' "$key" | grep -Eq '(^_|_$|___)'; then
        printf 'WARNING: ignoring %s: "%s" cannot encode a legal repository hostname (dots -> _, dashes -> __)\n' "$name" "$key" >&2
        continue
      fi
    fi
    norm="$(apt_mirror_normalize "$name" "$value")" || { rm -f "$rows"; return 1; }
    printf '%s\t%s\n' "$key" "$norm" >> "$rows"
  done
  if [ -s "$rows" ]; then
    dup_key="$(cut -f1 "$rows" | LC_ALL=C sort | LC_ALL=C uniq -d | head -n 1)"
    if [ -n "$dup_key" ]; then
      rm -f "$rows"
      printf 'ERROR: duplicate mirror configuration for "%s" (check BP_DEPENDENCY_MIRROR_* variable names for case collisions)\n' "$dup_key" >&2
      return 1
    fi
    LC_ALL=C sort "$rows" >> "$table"
  fi
  rm -f "$rows"
  if [ -s "$table" ]; then
    DEP_MIRROR_FINGERPRINT="$(_apt_mirror_hash "$table")"
  fi
}

# dep_mirror_describe <table-file>
# Renders human-readable, credential-masked lines describing the collected
# configuration, e.g. "default mirror: https://***@proxy/internal/base" or
# "repository SECURITY_UBUNTU_COM: https://art.internal/security".
dep_mirror_describe() {
  awk -F'\t' '
    function mask(u) { sub(/\/\/[^/@]*@/, "//***@", u); return u }
    $1 == "BP_DEPENDENCY_MIRROR" { printf "default mirror: %s\n", mask($2); next }
    { printf "repository %s: %s\n", $1, mask($2) }
  ' "$1"
}

# apply_dependency_mirrors <table-file> <sources-file>...
# Rewrites the URI of every matching apt source entry. For each URI whose
# hostname is plain (no port/userinfo), the encoded hostname key is looked up
# first, then the "BP_DEPENDENCY_MIRROR" default row; unmatched hosts are
# left untouched. The base (with optional {originalHost} expansion) replaces
# scheme+authority and the original path/query is appended verbatim. Handles
# classic "deb"/"deb-src" lines, including entries with bracketed options
# (e.g. "[signed-by=...]"). Deb822 ".sources" files are intentionally not
# parsed on this change.
# Missing/unreadable files are skipped; files are modified in place.
apply_dependency_mirrors() {
  local table="$1"
  shift
  local file tmp
  [ -s "$table" ] || return 0
  for file in "$@"; do
    [ -f "$file" ] || continue
    tmp="$(mktemp)"
    awk \
      -v mirror_table="$table" '
      BEGIN {
        DEFAULT_KEY = "BP_DEPENDENCY_MIRROR"
        while ((getline line < mirror_table) > 0) {
          p = index(line, "\t")
          if (p > 0) mt_tbl[substr(line, 1, p - 1)] = substr(line, p + 1)
        }
        close(mirror_table)
      }
      function mt_encode_host(h,   e) {
        e = h
        gsub(/-/, "__", e)
        gsub(/[._]/, "_", e)
        return toupper(e)
      }
      function mt_rstrip_slash(v) {
        while (length(v) > 1 && substr(v, length(v), 1) == "/") v = substr(v, 1, length(v) - 1)
        return v
      }
      function mt_first_nonzero(a, b) {
        if (a == 0) return b
        if (b == 0) return a
        return (a < b ? a : b)
      }
      function mt_apply_placeholder(val, h,   out, pos) {
        out = ""
        pos = index(val, "{originalHost}")
        while (pos > 0) {
          out = out substr(val, 1, pos - 1) h
          val = substr(val, pos + 14)
          pos = index(val, "{originalHost}")
        }
        return out val
      }
      function mt_lookup_base(h,   key) {
        key = mt_encode_host(h)
        if (key in mt_tbl) return mt_tbl[key]
        if (DEFAULT_KEY in mt_tbl) return mt_tbl[DEFAULT_KEY]
        return ""
      }
      function mt_new_uri(u,   seppos, sch, restpart, sep, h, v) {
        seppos = index(u, "://")
        if (seppos == 0) return ""
        sch = substr(u, 1, seppos - 1)
        if (sch != "http" && sch != "https" && sch != "file") return ""
        restpart = substr(u, seppos + 3)
        sep = mt_first_nonzero(index(restpart, "/"), index(restpart, "?"))
        sep = mt_first_nonzero(sep, index(restpart, "#"))
        if (sep == 0) { h = restpart } else { h = substr(restpart, 1, sep - 1) }
        if (h == "" || index(h, "@") > 0 || index(h, ":") > 0) return ""
        v = mt_lookup_base(h)
        if (v == "") return ""
        v = mt_apply_placeholder(mt_rstrip_slash(v), h)
        if (sep == 0) return v
        return v substr(restpart, sep)
      }
      {
        if ($0 ~ /^[ \t]*(deb|deb-src)[ \t]/) {
          f = 2
          if ($2 ~ /^[[]/) {
            while (f <= NF && $f !~ /\]$/) {
              f++
            }
            f++
          }
          if (f <= NF) {
            nwline = mt_new_uri($f)
            if (nwline != "") $f = nwline
          }
        }
        print
      }
    ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$file" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
  done
}
