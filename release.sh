#!/usr/bin/env bash
# Extract the minimum Tint subset sokol-shdc needs from a Dawn tree.
#
# This script only rewrites include/, src/, dawn.ref, and cc_sources.txt
# It does not touch sokol-tools; it just prepares the Tint subset.
# If Dawn changes (e.g. invents a new kind of 'thing'), edit the tables below.
#
# Policy
#   - Keep by role: public API, lang/core, SPIR-V reader, WGSL writer, shared utils
#   - Unknown files inside a kept role are kept (new IR transforms, types, etc.)
#   - Unknown lang/* dialects are dropped (new backends are removed until allowed)
#   - Unknown src/utils/*.h are dropped except the named allowlist
#   - Optional, inverse, platform, and generated-input files are dropped by table
#
# The script is idempotent
#   - Wipe-and-replace src/ and include/. Reuses dawn/ if present
#   - The new extract is built in .release-tmp/ and only replaces the old
#     one if every step succeeds
#   - Extracts the latest Dawn by default (dawn/ is updated first), or the
#     commit given with --rev (e.g. the one in dawn.ref)
#   - Same Dawn revision in => same extract out
set -euo pipefail

cd "$(dirname "$0")"

DAWN_URL="https://dawn.googlesource.com/dawn"

# Dialects copied from dawn/src/tint/lang/. Everything else there is dropped.
KEEP_DIALECTS=(
    core
    spirv
    wgsl
)

# Only these Dawn src/utils headers are copied (not src/utils/*.h).
KEEP_DAWN_UTILS=(
    compiler.h
    numeric.h
    assert.h            # pulled by numeric.h
    underlying_type.h   # pulled by numeric.h
)

# Paths relative to src/tint/, removed after copy. Missing paths are fine.
DROP_SUBTREES=(
    api/helpers              # cmdline / other-backend helper
    lang/core/ir/binary      # IR encode/decode, unused
    lang/spirv/writer        # we read SPIR-V, not write it
    lang/wgsl/reader         # we write WGSL, not parse it
    lang/wgsl/ls             # language server
    utils/command            # cmdline
    utils/file               # tmpfiles / platform IO
    utils/protos             # protobuf
    utils/templates          # code-generator inputs, not compiled
)

# find -name patterns applied under src/. Missing matches are fine.
DROP_NAMES=(
    "BUILD.*"
    CMakeLists.txt
    OWNERS
    DIR_METADATA
    "*.tmpl"
    "*.tmpl.inc"
    "*.def"
    "*_test.cc"
    "*_test.h"
    "*_bench.cc"
    "*_fuzz.cc"
    parse_num.cc
    parse_num.h
)

# Platform-only implementations. Portable *_other.cc stubs are kept.
DROP_PLATFORM_NAMES=(
    "*_windows.cc"
    "*_posix.cc"
    "*_ansi.cc"
    "*_mac.cc"
    "*_linux.cc"
    "executable*"
)

REQUIRED_DAWN=(
    src/tint/api
    src/tint/lang/core
    src/tint/lang/spirv/reader
    src/tint/lang/wgsl/writer
    include/tint/tint.h
    src/utils/compiler.h
    src/utils/numeric.h
    src/utils/assert.h
    src/utils/underlying_type.h
)

# The TINT_BUILD_* backends sokol-shdc compiles. Includes inside
# '#if TINT_BUILD_<X>' blocks for any other <X> are not checked.
BUILT_BACKENDS="TINT_BUILD_SPV_READER TINT_BUILD_WGSL_WRITER"

die() { echo "error: $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [--rev <sha>] [--no-fetch] [--refresh-dawn] [--clean] [--help]

Rebuild src/, include/, dawn.ref, and cc_sources.txt from a Dawn checkout.

  --rev <sha>      extract this Dawn commit (full sha) instead of the latest
  --no-fetch       extract dawn/ as it is (no network access)
  --refresh-dawn   delete dawn/ and clone ${DAWN_URL} again, then extract
  --clean          delete dawn/ only (no extract)
  --help           show this help

If dawn/ is missing it is cloned with --depth 1. If it exists it is reused,
and updated to the latest Dawn (or to --rev) unless --no-fetch is given.
EOF
}

require_path() {
    local path=$1
    [[ -e "$path" ]] || die "required path missing: $path"
}

file_count() {
    find "$1" -type f 2>/dev/null | wc -l | tr -d ' '
}

# Print each '#include "src/..."' under src/ and include/ that doesn't resolve,
# skipping '#if TINT_BUILD_<X>' blocks for backends not in BUILT_BACKENDS.
unresolved_includes() {
    find src include -type f \( -name '*.h' -o -name '*.cc' \) -exec awk -v on=" ${BUILT_BACKENDS} " '
        FNR == 1 { depth = 0; off = 0 }
        /^[ \t]*#[ \t]*if/ {
            depth++; guard[depth] = 0
            if (match($0, /TINT_BUILD_[A-Z0-9_]+/)) {
                guard[depth] = index(on, " " substr($0, RSTART, RLENGTH) " ") ? 1 : -1
            }
            if (guard[depth] < 0) off++
            next
        }
        /^[ \t]*#[ \t]*(else|elif)/ { off += guard[depth]; guard[depth] = -guard[depth]; next }
        /^[ \t]*#[ \t]*endif/ { if (guard[depth] < 0) off--; depth--; next }
        off == 0 && /^[ \t]*#[ \t]*include[ \t]*"src\// { split($0, q, "\""); print FILENAME, q[2] }
    ' {} + | while read -r file inc; do
        [[ -e "$inc" ]] || echo "  ${file}: ${inc}"
    done
}

# --- args ---
rev=""
no_fetch=0
refresh_dawn=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --rev)
            [[ $# -ge 2 ]] || die "--rev needs a commit sha"
            rev=$2
            shift
            ;;
        --no-fetch) no_fetch=1 ;;
        --refresh-dawn) refresh_dawn=1 ;;
        --clean)
            echo "removing dawn/"
            rm -rf dawn
            exit 0
            ;;
        --help|-h) usage; exit 0 ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
    shift
done
if [[ -n "$rev" && ! "$rev" =~ ^[0-9a-f]{40}$ ]]; then
    die "--rev needs a full 40-character commit sha: $rev"
fi
if [[ "$refresh_dawn" -eq 1 && "$no_fetch" -eq 1 ]]; then
    die "--refresh-dawn and --no-fetch can't be combined"
fi

# --- resolve Dawn ---
if [[ "$refresh_dawn" -eq 1 ]]; then
    rm -rf dawn
fi
cloned=0
if [[ ! -d dawn ]]; then
    [[ "$no_fetch" -eq 0 ]] || die "dawn/ is missing (drop --no-fetch to clone it)"
    echo "cloning ${DAWN_URL} ..."
    git clone --depth 1 "$DAWN_URL" dawn
    cloned=1
fi
[[ -e dawn/.git ]] || die "dawn/ exists but is not a git checkout"
if [[ "$no_fetch" -eq 0 ]]; then
    if [[ -n "$(git -C dawn status --porcelain)" ]]; then
        die "dawn/ has local changes (use --no-fetch to extract it as it is)"
    fi
    if [[ -n "$rev" ]]; then
        echo "fetching Dawn ${rev} ..."
        git -C dawn fetch --depth 1 origin "$rev" || die "can't fetch Dawn commit $rev"
        git -C dawn checkout -q --detach FETCH_HEAD
    elif [[ "$cloned" -eq 0 ]]; then
        echo "fetching the latest Dawn ..."
        git -C dawn fetch --depth 1 origin HEAD || die "can't fetch the latest Dawn"
        git -C dawn checkout -q --detach FETCH_HEAD
    fi
elif [[ -n "$rev" ]]; then
    git -C dawn checkout -q --detach "$rev" 2>/dev/null \
        || die "Dawn commit $rev is not in dawn/ (drop --no-fetch to fetch it)"
else
    echo "reusing dawn/ as it is (--no-fetch)"
fi
dawn_ref=$(git -C dawn rev-parse HEAD)
echo "dawn $(git -C dawn log -1 --format='%H (%cd)' --date=short)"

echo "checking Dawn roles ..."
for rel in "${REQUIRED_DAWN[@]}"; do
    require_path "dawn/${rel}"
done

# --- extract into a staging directory ---
root=$PWD
dawn="${root}/dawn"
stage="${root}/.release-tmp"
rm -rf "$stage"
trap 'rm -rf "$stage"' EXIT
mkdir -p "${stage}/src/tint/lang" "${stage}/src/utils" "${stage}/include"
cd "$stage"

# --- copy kept roles ---
echo "copying api, kept dialects, utils, include/tint, named src/utils headers ..."
cp -a "${dawn}/src/tint/api" src/tint/api
cp -a "${dawn}/src/tint/utils" src/tint/utils
cp -a "${dawn}/include/tint" include/tint

for dialect in "${KEEP_DIALECTS[@]}"; do
    require_path "${dawn}/src/tint/lang/${dialect}"
    cp -a "${dawn}/src/tint/lang/${dialect}" "src/tint/lang/${dialect}"
done

for hdr in "${KEEP_DAWN_UTILS[@]}"; do
    require_path "${dawn}/src/utils/${hdr}"
    cp -a "${dawn}/src/utils/${hdr}" "src/utils/${hdr}"
done

# --- drop subtrees ---
for rel in "${DROP_SUBTREES[@]}"; do
    rm -rf "src/tint/${rel}"
done

# --- drop by filename ---
# (built without negative array subscripts, macOS still ships bash 3.2)
name_args=(-name "${DROP_NAMES[0]}")
for pat in "${DROP_NAMES[@]:1}"; do
    name_args+=(-o -name "$pat")
done
while IFS= read -r -d '' f; do
    rm -f "$f"
done < <(find src -type f \( "${name_args[@]}" \) -print0)

# --- drop platform implementations (utils only) ---
if [[ -d src/tint/utils ]]; then
    plat_args=(-name "${DROP_PLATFORM_NAMES[0]}")
    for pat in "${DROP_PLATFORM_NAMES[@]:1}"; do
        plat_args+=(-o -name "$pat")
    done
    while IFS= read -r -d '' f; do
        rm -f "$f"
    done < <(find src/tint/utils -type f \( "${plat_args[@]}" \) -print0)
fi

# --- prune empty directories ---
find src include -type d -empty -delete 2>/dev/null || true

# --- assert extract roles ---
echo "checking extract roles ..."
for rel in "${REQUIRED_DAWN[@]}"; do
    require_path "$rel"
done

echo "checking includes ..."
missing=$(unresolved_includes)
if [[ -n "$missing" ]]; then
    die "includes missing from the extract (adjust the tables above):"$'\n'"${missing}"
fi

# --- inventory (paths relative to src/tint/) ---
{
    echo "# generated by release.sh — do not edit"
    find src/tint -type f -name '*.cc' | sed 's|^src/tint/||' | LC_ALL=C sort
} >cc_sources.txt
echo "$dawn_ref" >dawn.ref

# --- replace the old extract ---
cd "$root"
rm -rf src include
mv "${stage}/src" "${stage}/include" "${stage}/cc_sources.txt" "${stage}/dawn.ref" .

# --- census ---
echo
echo "extract complete"
echo "  dawn.ref     $(cat dawn.ref)"
echo "  files        $(file_count src) under src/, $(file_count include) under include/"
echo "  cc_sources   $(grep -cve '^#' -e '^$' cc_sources.txt) entries in cc_sources.txt"
echo "  dialects     ${KEEP_DIALECTS[*]}"
echo -n "  dawn lang/*  "
if [[ -d dawn/src/tint/lang ]]; then
    dropped=()
    for d in dawn/src/tint/lang/*/; do
        name=$(basename "$d")
        keep=0
        for k in "${KEEP_DIALECTS[@]}"; do
            [[ "$name" == "$k" ]] && keep=1 && break
        done
        if [[ "$keep" -eq 0 ]]; then
            dropped+=("$name")
        fi
    done
    if [[ ${#dropped[@]} -eq 0 ]]; then
        echo "(none dropped)"
    else
        echo "dropped ${dropped[*]}"
    fi
fi
echo "  drop subtrees ${DROP_SUBTREES[*]}"
