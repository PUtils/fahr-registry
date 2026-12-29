# fahr-registry

The package registry for the [Fahr](https://github.com/PUtils/Fahr) language. It is a
content-addressed store: each library version is a bundle named by its SHA-256 digest, an
index names the versions of each library, and an optional signature lets `frc` tell a
tampered registry from an honest one.

`frc` reads a registry that the `FRC_REGISTRY` environment variable points at. A local
folder is supported today; point it at a checkout of this repository:

```sh
FRC_REGISTRY=/path/to/fahr-registry frc build
```

A library takes its version from this registry when its `fahr.config` line names neither a
`folder` nor a `git` source:

```fahr-config
libs {
    geometry version "1.4.2";
}
```

## Layout

```
root.txt                      registry metadata; a "principal <name>" line names the signing identity
allowed_signers               the signing keys, in ssh allowed_signers format
index/<ab>/<name>             one library's versions, newest or oldest chosen by the config's spec
index/<ab>/<name>.sig         an ssh signature over that index file (optional)
blobs/<ab>/<digest>.tar       a library version's bundle, named by its digest
```

`<ab>` is the first two characters of the library name (for an index path) or of the hex
digest (for a blob path), which keeps any one directory small.

### The index

`index/<ab>/<name>` has one line per published version:

```
<version> sha256:<hex-digest> <blob-path>
```

- **version** is `X.Y.Z`.
- **digest** is the SHA-256 of the bundle, with a `sha256:` prefix.
- **blob-path** is the bundle's path, relative to the registry root (for example
  `blobs/ge/<digest>.tar`).

`frc` picks a version from this file by the config's spec (an exact version, a `^` range,
`latest`, or `first`), fetches the named blob, and **always** checks its SHA-256 against the
digest before unpacking. A mismatch is a hard error: the registry may be tampered.

### The bundle

Each blob is a `tar` of a library's source. It must contain `<name>.ifahr`, the library's
interface; the rest is the library's `.fahr` sources.

### Signatures

The digest is the root of trust; a signature is an extra check on the index. Each
`index/<ab>/<name>` may be signed with `ssh-keygen -Y sign -n fahr-registry`, the signature
stored beside it as `<name>.sig`. `frc` verifies it with `ssh-keygen -Y verify` against the
keys in `allowed_signers` and the `principal` named in `root.txt`. A signature that is
present and does not verify is a hard error; a missing signature, key, or tool only warns,
and the digest still stands.

To enable signing, add `allowed_signers` (one line per key, in the form
`<principal> ssh-ed25519 <key>`) and a `root.txt` with a matching `principal <name>` line.

## Status

Empty, and ready to receive packages. Remote fetch (over git or HTTP) is not wired yet; use
a local checkout through `FRC_REGISTRY` for now.
