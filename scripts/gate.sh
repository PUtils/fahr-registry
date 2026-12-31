#!/bin/sh
# gate.sh: check a pull request against the registry's rules.
#
#   scripts/gate.sh [--github-output FILE] BASE HEAD
#
# BASE and HEAD are commits in the current git repository: BASE is the tip of the branch the pull request merges into,
# HEAD is the pull request's head. The gate reads HEAD only as data, through git; it never runs anything from it.
#
# Every changed path falls in one of three classes:
#   data     index/... and blobs/...           checked here; a pass may merge without review
#   signers  allowed_signers, root.txt         format-checked here; always needs a maintainer's review
#   code     everything else                   not checked here; always needs a maintainer's review
# A pull request that changes more than one class is rejected: split it.
#
# A data change must:
#   - touch exactly one principal's entries, index/@<principal>/<name> and its .sig, plus the blobs they add;
#   - only append to an index file (a delist is an appended "<version> delisted" line);
#   - carry a .sig for every changed index file that verifies, against the base's allowed_signers, as that principal;
#   - add only blobs that a new index line names, each a regular file whose sha256 matches its name and line, holding
#     <name>.ifahr at its root and no absolute or ".." entries.
#
# Prints a report; with --github-output also writes kind=<data|signers|code|mixed|none> and automerge=<yes|no> to FILE.
# Exits 0 when the pull request passes (automerge=yes only for data), 1 when it is rejected, 2 on a usage error.
set -u
LC_ALL=C
export LC_ALL

out=
if [ "${1:-}" = --github-output ]; then
    [ $# -ge 2 ] || { echo "usage: gate.sh [--github-output FILE] BASE HEAD" >&2; exit 2; }
    out=$2
    shift 2
fi
[ $# -eq 2 ] || { echo "usage: gate.sh [--github-output FILE] BASE HEAD" >&2; exit 2; }

MAX_BLOB_BYTES=${MAX_BLOB_BYTES:-16777216}
NAMESPACE=fahr-registry

base=$(git rev-parse -q --verify "$1^{commit}") || { echo "gate: $1 is not a commit" >&2; exit 2; }
head=$(git rev-parse -q --verify "$2^{commit}") || { echo "gate: $2 is not a commit" >&2; exit 2; }
mb=$(git merge-base "$base" "$head") || { echo "gate: $1 and $2 share no history" >&2; exit 2; }

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT INT TERM

errors=0
err() { echo "  rejected: $*"; errors=$((errors + 1)); }
finish() { # KIND AUTOMERGE
    if [ -n "$out" ]; then printf 'kind=%s\nautomerge=%s\n' "$1" "$2" >> "$out"; fi
    if [ "$errors" -gt 0 ]; then
        echo "FAIL: $errors problem(s); see above."
        exit 1
    fi
    exit 0
}

sha256_of() { # FILE -> hex
    if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d ' ' -f 1
    elif command -v shasum > /dev/null 2>&1; then shasum -a 256 "$1" | cut -d ' ' -f 1
    else openssl dgst -sha256 "$1" | sed 's/.* //'; fi
}

# The file at REV:PATH into DEST; fails if it is not there.
show() { git cat-file blob "$1:$2" > "$3" 2> /dev/null; }
# The tree mode of PATH at REV (empty if absent).
mode_of() { git ls-tree "$1" -- "$2" | awk '{ print $1; exit }'; }

# ---- classify -----------------------------------------------------------------------------------------------------------
git diff --no-renames --name-status "$mb" "$head" > "$tmp/changes" || { echo "gate: cannot diff" >&2; exit 2; }
: > "$tmp/data"; : > "$tmp/signers"; : > "$tmp/code"
while IFS="$(printf '\t')" read -r status path; do
    case $path in
        *[!A-Za-z0-9._/@-]*|'') err "the path '$path' has characters a registry path may not use"; continue ;;
    esac
    case $path in
        index/*|blobs/*) printf '%s\t%s\n' "$status" "$path" >> "$tmp/data" ;;
        allowed_signers|root.txt) printf '%s\t%s\n' "$status" "$path" >> "$tmp/signers" ;;
        *) printf '%s\t%s\n' "$status" "$path" >> "$tmp/code" ;;
    esac
done < "$tmp/changes"

nd=$(grep -c . "$tmp/data") ns=$(grep -c . "$tmp/signers") nc=$(grep -c . "$tmp/code")
classes=0
for n in "$nd" "$ns" "$nc"; do [ "$n" -gt 0 ] && classes=$((classes + 1)); done

echo "registry gate: $nd data, $ns signers, $nc code path(s) changed"

if [ "$classes" -eq 0 ]; then
    echo "Nothing to check: the pull request changes no files."
    finish none no
fi

if [ "$classes" -gt 1 ]; then
    err "this pull request mixes registry data, signer and code changes; split it into one pull request per kind:"
    [ "$nd" -gt 0 ] && { echo "    data (index/, blobs/):"; cut -f2 "$tmp/data" | sed 's/^/      /'; }
    [ "$ns" -gt 0 ] && { echo "    signers (allowed_signers, root.txt):"; cut -f2 "$tmp/signers" | sed 's/^/      /'; }
    [ "$nc" -gt 0 ] && { echo "    code (everything else):"; cut -f2 "$tmp/code" | sed 's/^/      /'; }
    finish mixed no
fi

if [ "$nc" -gt 0 ]; then
    [ "$errors" -gt 0 ] && finish code no
    echo "A code change: the data gate does not apply, and a maintainer reviews and merges it."
    finish code no
fi

# ---- signers: enrolment and registry metadata -------------------------------------------------------------------------
if [ "$ns" -gt 0 ]; then
    if git cat-file -e "$head:allowed_signers" 2> /dev/null; then
        show "$head" allowed_signers "$tmp/as"
        [ "$(mode_of "$head" allowed_signers)" = 100644 ] || err "allowed_signers must be a regular file"
        # One key per line: <principal> [namespaces="fahr-registry"] ssh-ed25519 <base64> [comment]. A principal is a
        # plain name (no wildcard, list or pattern), so a key can never sign for a principal it was not enrolled as.
        awk -v ns="$NAMESPACE" '
            /^[ \t]*(#|$)/ { next }
            {
                p = $1; i = 2
                if (p !~ /^[a-z0-9][a-z0-9-]*$/ || length(p) > 39) { printf "  rejected: allowed_signers line %d: the principal \"%s\" is not a plain name ([a-z0-9-], at most 39)\n", NR, p; bad++; next }
                if ($i == "namespaces=\"" ns "\"") i++
                if ($i != "ssh-ed25519") { printf "  rejected: allowed_signers line %d: expected an ssh-ed25519 key (and optionally namespaces=\"%s\"), got \"%s\"\n", NR, ns, $i; bad++; next }
                if ($(i + 1) !~ /^AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+\/]+=*$/) { printf "  rejected: allowed_signers line %d: the key is not an ed25519 public key\n", NR; bad++; next }
            }
            END { exit bad > 0 }' "$tmp/as" || errors=$((errors + 1))
    else
        err "allowed_signers is removed; the registry needs it"
    fi
    if git cat-file -e "$head:root.txt" 2> /dev/null; then
        [ "$(mode_of "$head" root.txt)" = 100644 ] || err "root.txt must be a regular file"
    fi
    [ "$errors" -gt 0 ] && finish signers no
    echo "A change to the registry's signers or metadata: it is never merged automatically; a maintainer reviews it."
    show "$mb" allowed_signers "$tmp/as.old" 2> /dev/null || : > "$tmp/as.old"
    added=$(grep -v -x -F -f "$tmp/as.old" "$tmp/as" 2> /dev/null | awk '!/^[ \t]*(#|$)/ { print $1 }' | sort -u)
    [ -n "$added" ] && echo "  enrols or changes the key(s) of: $(printf '%s' "$added" | tr '\n' ' ')"
    finish signers no
fi

# ---- data ------------------------------------------------------------------------------------------------------------
if ! show "$base" allowed_signers "$tmp/signers.base"; then
    err "no principal is enrolled yet (the base has no allowed_signers), so no data change can be signed"
    finish data no
fi
command -v ssh-keygen > /dev/null 2>&1 || { echo "gate: ssh-keygen is required" >&2; exit 2; }

: > "$tmp/principals"   # each principal touched
: > "$tmp/entries"      # index/@p/name for each index file or .sig touched
: > "$tmp/blobs"        # each blob added
while IFS="$(printf '\t')" read -r status path; do
    case $path in
        index/@*/*)
            rest=${path#index/@}; p=${rest%%/*}; file=${rest#*/}
            case $file in */*) err "$path: an index file sits directly in index/@<principal>/"; continue ;; esac
            name=${file%.sig}
            if ! printf '%s' "$p" | grep -Eq '^[a-z0-9][a-z0-9-]{0,38}$'; then err "$path: '@$p' is not a principal name ([a-z0-9-], at most 39)"; continue; fi
            if ! printf '%s' "$name" | grep -Eq '^[a-z][a-z0-9-]{0,63}$'; then err "$path: '$name' is not a library name ([a-z][a-z0-9-], at most 64)"; continue; fi
            case $status in
                A|M) ;;
                D) err "$path: index files are never removed; delist a version by appending '<version> delisted'"; continue ;;
                *) err "$path: change kind $status is not allowed"; continue ;;
            esac
            [ "$(mode_of "$head" "$path")" = 100644 ] || { err "$path: must be a regular file"; continue; }
            printf '%s\n' "$p" >> "$tmp/principals"
            printf 'index/@%s/%s\n' "$p" "$name" >> "$tmp/entries"
            ;;
        blobs/*)
            if ! printf '%s' "$path" | grep -Eq '^blobs/[0-9a-f]{2}/[0-9a-f]{64}\.tar$'; then err "$path: a blob is blobs/<ab>/<sha256-hex>.tar"; continue; fi
            hex=${path#blobs/??/}; hex=${hex%.tar}
            ab=$(printf '%s' "$hex" | cut -c 1-2)
            [ "$path" = "blobs/$ab/$hex.tar" ] || { err "$path: a blob sits under blobs/<first two hex digits>/"; continue; }
            [ "$status" = A ] || { err "$path: blobs are immutable; they are only ever added"; continue; }
            [ "$(mode_of "$head" "$path")" = 100644 ] || { err "$path: must be a regular file"; continue; }
            printf '%s\n' "$path" >> "$tmp/blobs"
            ;;
        *) err "$path: not a registry data path (index/@<principal>/<name>[.sig] or blobs/<ab>/<hex>.tar)" ;;
    esac
done < "$tmp/data"

sort -u "$tmp/principals" -o "$tmp/principals"
sort -u "$tmp/entries" -o "$tmp/entries"
np=$(grep -c . "$tmp/principals")
if [ "$np" -gt 1 ]; then
    err "a data change touches one principal's entries; this one touches $(sed 's/^/@/' "$tmp/principals" | tr '\n' ' ')"
fi
if [ "$np" -eq 0 ] && [ -s "$tmp/blobs" ]; then
    err "blobs are added only with the index line that names them"
fi

: > "$tmp/referenced"   # blob paths named by new index lines
while read -r entry; do
    [ -n "$entry" ] || continue
    rest=${entry#index/@}; p=${rest%%/*}; name=${rest#*/}
    show "$head" "$entry" "$tmp/new" || { err "$entry: the index file is missing"; continue; }
    show "$head" "$entry.sig" "$tmp/new.sig" || { err "$entry: unsigned; add $entry.sig, signed with ssh-keygen -Y sign -n $NAMESPACE"; continue; }
    [ "$(mode_of "$head" "$entry.sig")" = 100644 ] || { err "$entry.sig: must be a regular file"; continue; }

    # The signature, as this principal, against the base's signers: a key added in this same pull request counts for nothing.
    if ! ssh-keygen -Y verify -f "$tmp/signers.base" -I "$p" -n "$NAMESPACE" -s "$tmp/new.sig" < "$tmp/new" > "$tmp/verify" 2>&1; then
        err "$entry: the signature does not verify as @$p against allowed_signers (is the key enrolled as $p?)"
        continue
    fi

    # Append-only: the base's file must be an exact prefix of the new one.
    if show "$base" "$entry" "$tmp/old"; then :; else : > "$tmp/old"; fi
    oldsize=$(wc -c < "$tmp/old" | tr -d ' ')
    newsize=$(wc -c < "$tmp/new" | tr -d ' ')
    if [ "$newsize" -lt "$oldsize" ] || ! head -c "$oldsize" "$tmp/new" | cmp -s - "$tmp/old"; then
        err "$entry: index files are append-only; this change edits or removes existing lines (a published version never changes; if main moved, rebase on it)"
        continue
    fi
    if [ "$oldsize" -gt 0 ] && [ "$(tail -c 1 "$tmp/old" | od -An -c | tr -d ' ')" != '\n' ]; then
        err "$entry: the existing file does not end in a newline"; continue
    fi
    if [ "$newsize" -gt 0 ] && [ "$(tail -c 1 "$tmp/new" | od -An -c | tr -d ' ')" != '\n' ]; then
        err "$entry: every line must end in a newline"; continue
    fi
    tail -c "+$((oldsize + 1))" "$tmp/new" > "$tmp/added"

    # Every line of the whole file must be well formed, and a version is released once and delisted at most once, after.
    awk -v entry="$entry" -v firstnew="$(grep -c '' "$tmp/old")" '
        function bad(m) { printf "  rejected: %s line %d: %s\n", entry, NR, m; nbad++ }
        {
            v = $1
            if (v !~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/) { bad("\"" v "\" is not a version X.Y.Z"); next }
            if (NF == 2 && $2 == "delisted") {
                if (!(v in rel)) bad(v " is delisted but was never released here")
                else if (v in del) bad(v " is already delisted")
                del[v] = 1; next
            }
            if (NF != 3) { bad("expected \"<version> sha256:<hex> blobs/<ab>/<hex>.tar\" or \"<version> delisted\""); next }
            if ($2 !~ /^sha256:[0-9a-f]+$/ || length($2) != 71) { bad("\"" $2 "\" is not sha256:<64 hex digits>"); next }
            hex = substr($2, 8)
            if ($3 != "blobs/" substr(hex, 1, 2) "/" hex ".tar") { bad("the blob path must be blobs/" substr(hex, 1, 2) "/" hex ".tar"); next }
            if (v in rel) { bad("version " v " is already published; a version never changes (publish a new one)"); next }
            rel[v] = 1
            if (NR > firstnew) print $3 > "/dev/stderr"
        }
        END { exit nbad > 0 }' "$tmp/new" 2>> "$tmp/referenced" || { errors=$((errors + 1)); continue; }

    # Each blob a new line names: present, the right bytes, a bundle of this library.
    tail -c "+$((oldsize + 1))" "$tmp/new" | awk 'NF == 3 { print $1, $3 }' | while read -r ver blob; do
        if ! show "$head" "$blob" "$tmp/blob"; then echo "  rejected: $entry $ver: the blob $blob is not in the registry or this pull request"; continue; fi
        size=$(wc -c < "$tmp/blob" | tr -d ' ')
        if [ "$size" -gt "$MAX_BLOB_BYTES" ]; then echo "  rejected: $blob is $size bytes; the limit is $MAX_BLOB_BYTES"; continue; fi
        hex=${blob#blobs/??/}; hex=${hex%.tar}
        got=$(sha256_of "$tmp/blob")
        if [ "$got" != "$hex" ]; then echo "  rejected: $entry $ver: $blob has sha256 $got, not the $hex its name and index line give"; continue; fi
        if ! tar -tPf "$tmp/blob" > "$tmp/list" 2> /dev/null; then echo "  rejected: $blob is not a tar archive"; continue; fi
        if grep -Eq '^/|(^|/)\.\.(/|$)' "$tmp/list"; then echo "  rejected: $blob has an absolute or '..' path; a bundle unpacks only below its folder"; continue; fi
        if ! sed 's|^\./||' "$tmp/list" | grep -qx "$name.ifahr"; then echo "  rejected: $blob has no $name.ifahr at its root"; continue; fi
        echo "  ok: @$p/$name $ver, $blob ($size bytes)"
    done > "$tmp/blobreport"
    cat "$tmp/blobreport"
    n=$(grep -c 'rejected:' "$tmp/blobreport")
    errors=$((errors + n))
    awk -v e="$entry" 'NF == 2 { print "  ok: " e " delists " $1 }' "$tmp/added"
    [ -s "$tmp/added" ] || echo "  ok: $entry re-signed, unchanged"
done < "$tmp/entries"

# No orphan blobs: each blob added is named by a line this pull request adds.
while read -r blob; do
    [ -n "$blob" ] || continue
    grep -qx "$blob" "$tmp/referenced" || err "$blob: no new index line names this blob"
done < "$tmp/blobs"

if [ "$errors" -eq 0 ]; then
    echo "PASS: a signed, append-only change to @$(cat "$tmp/principals")'s entries; it may merge without review."
    finish data yes
fi
finish data no
