# fahr-registry

The package registry for the [Fahr](https://github.com/PUtils/Fahr) language. It is a
content-addressed store: each library version is a bundle named by its SHA-256 digest, an
index names the versions of each library, and a signature ties every index to the
principal who publishes it.

`frc` reads a registry that the `FRC_REGISTRY` environment variable points at. A local
folder is supported today; point it at a checkout of this repository:

```sh
FRC_REGISTRY=/path/to/fahr-registry frc build
```

Libraries are named `@principal/name`. The principal is the publisher's identity: only the
holder of a principal's enrolled key can publish or delist under it.

## Layout

The repository holds two kinds of files, and a pull request changes only one kind.

**Data**: what consumers read.

```
root.txt                         registry metadata
allowed_signers                  the enrolled principals' keys, in ssh allowed_signers format
index/@<principal>/<name>        one library's versions
index/@<principal>/<name>.sig    the principal's ssh signature over that index file
blobs/<ab>/<hex>.tar             a library version's bundle, named by its SHA-256
```

`<ab>` is the first two hex digits of the bundle's digest.

**Code**: everything else (this README, `scripts/`, `.github/`).

### The index

`index/@<principal>/<name>` has one line per event, oldest first:

```
<version> sha256:<hex> blobs/<ab>/<hex>.tar      a release
<version> delisted                               a delist of an earlier release
```

- **principal** is `[a-z0-9][a-z0-9-]*`, at most 39 characters.
- **name** is `[a-z][a-z0-9-]*`, at most 64 characters.
- **version** is `X.Y.Z`, without leading zeros. A version is released once and never
  changes; it can be delisted once, after its release.
- **digest** is the SHA-256 of the bundle, with a `sha256:` prefix.

The file is **append-only**. A delist is an appended line, not a removal: the release line
and its blob stay, so a project whose `fahr.lock` already pins that digest still builds,
while new resolution skips the version. Because the file only grows, an old signed copy of
it can never be replayed to roll it back.

`frc` picks a version by the config's spec (an exact version, a `^` range, `latest`, or
`first`), fetches the named blob, and **always** checks its SHA-256 against the digest
before unpacking. A mismatch is a hard error: the registry may be tampered.

### The bundle

Each blob is a `tar` of a library's source. It must contain `<name>.ifahr`, the library's
interface, at its root, and no absolute or `..` paths; the rest is the library's `.fahr`
sources. A bundle may be at most 16 MiB.

### Signatures

The digest is the root of trust; the signature says who published it. Every
`index/@<principal>/<name>` is signed with

```sh
ssh-keygen -Y sign -f <key> -n fahr-registry index/@<principal>/<name>
```

and the signature stored beside it as `<name>.sig`. It verifies with `ssh-keygen -Y verify`
against `allowed_signers`, with the path's principal as the identity:

```sh
ssh-keygen -Y verify -f allowed_signers -I <principal> -n fahr-registry \
    -s index/@<principal>/<name>.sig < index/@<principal>/<name>
```

`allowed_signers` has one line per key:

```
<principal> namespaces="fahr-registry" ssh-ed25519 <base64-key> [comment]
```

The principal is a plain name, never a pattern, and the key is ed25519.

## Publishing

Every change is a pull request. The `registry-gate` check (`scripts/gate.sh`) sorts it by
the paths it touches.

**A data pull request** (only `index/` and `blobs/`) publishes or delists. It passes when:

- it touches the entries of exactly one principal, `index/@<principal>/...`, plus the
  blobs its new lines name;
- every changed index file only grows: the old file is an exact prefix of the new one;
- every changed index file has a `.sig` that verifies as that principal against the
  `allowed_signers` already on `main` (a key added in the same pull request counts for
  nothing);
- every line is well formed, no version is released twice, and a delist follows its
  release;
- every new release's blob is present, a regular file, its SHA-256 matches its name and
  index line, and it is a tar bundle holding `<name>.ifahr`;
- it adds no blob that no new line names, and removes nothing.

A data pull request that passes is merged automatically, with no review. The publisher
signs; the gate checks the signature; nobody else is involved.

**A signers pull request** (only `allowed_signers` or `root.txt`) enrols a principal or
changes registry metadata. The gate checks its format, and a maintainer always reviews it:
a key cannot enrol itself. Once a principal is enrolled, its data pull requests merge
without review.

**A code pull request** (anything else) goes through ordinary review. The data gate does not
apply to it.

**A pull request that mixes kinds** is rejected: split it.

To run the gate locally, from a clone with both commits present:

```sh
scripts/gate.sh origin/main HEAD
```

`scripts/test-gate.sh` runs the gate against good and malicious fixture pull requests, using
throwaway keys. Both need only `sh`, `git`, `ssh-keygen`, `tar` and `sha256sum` (or
`shasum`).

### Packages with native code

The registry accepts bundles that contain native code. Whether to build one is the
consumer's decision, so `frc` is to warn before it installs a library that carries native
code.

## Repository settings

The gate runs as a `pull_request_target` workflow, so it always runs the checks on `main`
and reads the pull request only as data. For data pull requests to merge on their own, the
repository needs:

1. **Settings → General → Pull Requests → Allow auto-merge** on.
2. A ruleset (or branch protection) on `main` that **requires the `gate` status check** to
   pass before merging. Leave required reviews off: only maintainers can merge code and
   signers pull requests, and the gate never marks those for auto-merge.
3. **Squash merging** allowed (the default); the gate enables auto-merge as a squash.

The workflow asks for `contents: write` and `pull-requests: write` itself, which enabling
auto-merge needs. With the ruleset on, direct pushes to `main` also need the check, unless
a maintainer is on the ruleset's bypass list.

Without these, the gate still runs and reports, and a maintainer merges passing data pull
requests by hand.

## Status

Ready to receive packages once the first principal is enrolled. Remote fetch (over git or
HTTP) is not wired into `frc` yet; use a local checkout through `FRC_REGISTRY` for now.
