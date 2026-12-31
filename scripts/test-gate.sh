#!/bin/sh
# test-gate.sh: run gate.sh against fixture pull requests, good and malicious, in a throwaway repository.
#
#   scripts/test-gate.sh
#
# Keys are generated here for the run and deleted after it. Needs only sh, git, ssh-keygen, tar and sha256.
set -u
LC_ALL=C
export LC_ALL

gate=$(cd "$(dirname "$0")" && pwd -P)/gate.sh
work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT INT TERM
keys=$work/keys repo=$work/repo
mkdir -p "$keys" "$repo"

for who in alice bob carol; do
    ssh-keygen -q -t ed25519 -N '' -C "test-$who" -f "$keys/$who" < /dev/null || exit 2
done

sha256_of() {
    if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d ' ' -f 1
    else shasum -a 256 "$1" | cut -d ' ' -f 1; fi
}
signer_line() { printf '%s namespaces="fahr-registry" %s\n' "$1" "$(cut -d ' ' -f 1,2 "$keys/$2.pub")"; }

g() { git -C "$repo" "$@"; }
g init -q -b main
g config user.name test
g config user.email test@example.invalid
g config commit.gpgsign false

# bundle NAME TAG [EXTRA-ENTRY] -> blob path (relative); writes the blob into the repo
bundle() {
    d=$work/src-$1-$2
    rm -rf "$d"; mkdir -p "$d"
    printf 'interface %s // %s\n' "$1" "$2" > "$d/$1.ifahr"
    printf 'fn f() -> i64 { 1 } // %s\n' "$2" > "$d/$1.fahr"
    (cd "$d" && tar -cf "$work/b.tar" "$1.ifahr" "$1.fahr")
    hex=$(sha256_of "$work/b.tar")
    mkdir -p "$repo/blobs/$(printf '%s' "$hex" | cut -c 1-2)"
    rel=blobs/$(printf '%s' "$hex" | cut -c 1-2)/$hex.tar
    cp "$work/b.tar" "$repo/$rel"
    printf '%s\n' "$rel"
}
# publish PRINCIPAL NAME VERSION [KEY|-]: add a version, and sign with KEY (default: the principal's own key; - = unsigned)
publish() {
    rel=$(bundle "$2" "$3")
    hex=${rel#blobs/??/}; hex=${hex%.tar}
    mkdir -p "$repo/index/@$1"
    printf '%s sha256:%s %s\n' "$3" "$hex" "$rel" >> "$repo/index/@$1/$2"
    sign "$1" "$2" "${4:-$1}"
}
sign() { # PRINCIPAL NAME KEY|-
    [ "$3" = - ] && return 0
    rm -f "$repo/index/@$1/$2.sig"
    ssh-keygen -Y sign -q -f "$keys/$3" -n fahr-registry "$repo/index/@$1/$2" < /dev/null > /dev/null 2>&1 || { echo "signing failed" >&2; exit 2; }
}
commit() { g add -A && g commit -q -m "$1" --allow-empty; }

# ---- the base: alice and bob enrolled, each with a package --------------------------------------------------------------
printf '# Fahr registry\n' > "$repo/README.md"
mkdir -p "$repo/scripts"; printf 'echo\n' > "$repo/scripts/gate.sh"
{ signer_line alice alice; signer_line bob bob; } > "$repo/allowed_signers"
printf 'format 1\n' > "$repo/root.txt"
publish alice geometry 1.0.0
publish bob strings 1.0.0
publish bob strings 1.1.0
commit base
g branch -q base

pass=0 fail=0
# case NAME EXPECT-EXIT EXPECT-KIND EXPECT-AUTOMERGE [MUST-SAY]: the working tree's changes, committed on a branch off base
case_() {
    commit "$1"
    out=$work/out
    : > "$out"
    report=$(cd "$repo" && sh "$gate" --github-output "$out" base HEAD 2>&1)
    code=$?
    kind=$(sed -n 's/^kind=//p' "$out") am=$(sed -n 's/^automerge=//p' "$out")
    ok=1
    [ "$code" = "$2" ] && [ "$kind" = "$3" ] && [ "$am" = "$4" ] || ok=
    if [ -n "$ok" ] && [ -n "${5:-}" ]; then printf '%s' "$report" | grep -qi -- "$5" || ok=; fi
    if [ -n "$ok" ]; then
        pass=$((pass + 1)); echo "ok    $1"
    else
        fail=$((fail + 1)); echo "FAIL  $1: exit $code kind=$kind automerge=$am (wanted $2 $3 $4${5:+, saying '$5'})"
        printf '%s\n' "$report" | sed 's/^/      /'
    fi
    g checkout -q -f base 2> /dev/null; g clean -q -fdx
    g checkout -q -B fixture base
}
g checkout -q -B fixture base

# ---- good -----------------------------------------------------------------------------------------------------------
publish alice geometry 1.1.0
case_ "alice publishes a new version of her package" 0 data yes "PASS"

publish alice vectors 0.1.0
case_ "alice publishes a new package" 0 data yes "PASS"

printf '1.0.0 delisted\n' >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "alice delists her own version" 0 data yes "delists 1.0.0"

printf 'More words.\n' >> "$repo/README.md"
case_ "a code-only change waits for review" 0 code no "maintainer"

signer_line carol carol >> "$repo/allowed_signers"
case_ "enrolling a new principal waits for review" 0 signers no "enrols or changes the key(s) of: carol"

publish alice geometry 1.1.0; publish alice vectors 0.1.0
case_ "two packages of one principal in one change" 0 data yes "PASS"

# ---- malicious --------------------------------------------------------------------------------------------------------
publish bob strings 2.0.0 alice
case_ "alice edits bob's entry, signing as herself" 1 data no "does not verify as @bob"

rel=$(bundle strings evil); hex=${rel#blobs/??/}; hex=${hex%.tar}
sed "s|^1.1.0 .*|1.1.0 sha256:$hex $rel|" "$repo/index/@bob/strings" > "$work/x" && cp "$work/x" "$repo/index/@bob/strings"
sign bob strings bob
case_ "bob overwrites a published version in place" 1 data no "append-only"

publish bob strings 1.1.0
case_ "bob re-publishes an existing version with new bytes" 1 data no "already published"

rel=$(bundle geometry 2.0.0); other=$(bundle geometry other); ohex=${other#blobs/??/}; ohex=${ohex%.tar}
rm -f "$repo/$other"
printf '2.0.0 sha256:%s %s\n' "$ohex" "$rel" >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "an index line whose digest and blob path disagree" 1 data no "blob path must be"

rel=$(bundle geometry 2.0.0); hex=${rel#blobs/??/}; hex=${hex%.tar}
printf 'tampered\n' >> "$repo/$rel"
printf '2.0.0 sha256:%s %s\n' "$hex" "$rel" >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "a blob whose bytes do not match its digest" 1 data no "has sha256"

publish alice geometry 2.0.0 -
case_ "an unsigned change (stale signature)" 1 data no "does not verify"

publish alice newpkg 1.0.0 -
case_ "an unsigned new package (no signature)" 1 data no "unsigned"

publish alice geometry 2.0.0; printf 'More words.\n' >> "$repo/README.md"
case_ "a mixed data and code change" 1 mixed no "split it"

signer_line carol carol >> "$repo/allowed_signers"; publish carol tools 1.0.0
case_ "self-enrolment: carol adds her key and publishes together" 1 mixed no "split it"

publish carol tools 1.0.0
case_ "carol publishes before she is enrolled" 1 data no "does not verify as @carol"

publish bob tools 1.0.0 carol
case_ "carol signs into bob's namespace with her own key" 1 data no "does not verify as @bob"

printf '1.0.0 delisted\n' >> "$repo/index/@bob/strings"; sign bob strings alice
case_ "alice delists bob's package" 1 data no "does not verify as @bob"

grep -v '^1.1.0 ' "$repo/index/@bob/strings" > "$work/x" && cp "$work/x" "$repo/index/@bob/strings"; sign bob strings alice
case_ "alice removes bob's version line" 1 data no "does not verify as @bob"

grep -v '^1.1.0 ' "$repo/index/@bob/strings" > "$work/x" && cp "$work/x" "$repo/index/@bob/strings"; sign bob strings bob
case_ "bob removes his own line instead of delisting it" 1 data no "append-only"

g rm -q "index/@bob/strings" "index/@bob/strings.sig"
case_ "deleting a package's index" 1 data no "never removed"

publish alice geometry 2.0.0; publish bob strings 2.0.0
case_ "one change touching two principals" 1 data no "touches one principal"

bundle junk 0.0.1 > /dev/null
case_ "an orphan blob" 1 data no "no new index line names this blob"

g checkout -q base -- "index/@alice/geometry"
mkdir -p "$work/evil" && printf 'x\n' > "$work/evil/geometry.ifahr" && (cd "$work/evil" && tar -cPf "$work/e.tar" geometry.ifahr /etc/hosts)
hex=$(sha256_of "$work/e.tar"); ab=$(printf '%s' "$hex" | cut -c 1-2); mkdir -p "$repo/blobs/$ab"; cp "$work/e.tar" "$repo/blobs/$ab/$hex.tar"
printf '2.0.0 sha256:%s blobs/%s/%s.tar\n' "$hex" "$ab" "$hex" >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "a bundle with an absolute or '..' path" 1 data no "absolute or '..'"

rel=$(bundle vectors 2.0.0); hex=${rel#blobs/??/}; hex=${hex%.tar}
printf '2.0.0 sha256:%s %s\n' "$hex" "$rel" >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "a bundle without the library's interface" 1 data no "has no geometry.ifahr"

ln -s ../../allowed_signers "$repo/index/@alice/link"
case_ "a symlink in the index" 1 data no "regular file"

printf '* ssh-ed25519 %s\n' "$(cut -d ' ' -f 2 "$keys/carol.pub")" >> "$repo/allowed_signers"
case_ "enrolling a wildcard principal" 1 signers no "not a plain name"

mkdir -p "$repo/index/@bad_name"; cp "$repo/index/@alice/geometry" "$repo/index/@bad_name/geometry"
case_ "a principal name outside the grammar" 1 data no "not a principal name"

printf '1.2.0 delisted\n' >> "$repo/index/@alice/geometry"; sign alice geometry alice
case_ "delisting a version that was never released" 1 data no "never released"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
