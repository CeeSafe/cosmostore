#!/bin/sh
# Builds a release of cosmostore (ADR-0159 §4): the C that `ceesafec build --emit c` writes, packed with what a Linux
# server or CI needs to compile it and run it in a container. Adapted from cee-proxy's deploy/build.sh.
#
#   deploy/build.sh        -> out/release/cosmostore-<version>-<commit>.tar.gz, then its path and `c-sha256 <digest>`
#
# What it is built from is pinned:
#   - the compiler exactly, by deploy/pins.env (ceesafe.toml keeps only a floor): another version is refused;
#   - CeeSafe.Web by commit in ceesafe.toml, with ceesafe.lock holding each package's hash; a [patch] is refused.
# cosmostore itself is exported at HEAD with `git archive` (commit first: a dirty tree is refused), never read from the
# working tree. The C is emitted twice from fresh exports, and the two must be byte for byte the same.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
CEESAFEC=${CEESAFEC:-ceesafec}

. "$here/pins.env"
have=$("$CEESAFEC" --version | awk '{ print $2 }')
if [ "$have" != "$CEESAFE_VERSION" ]; then
    echo "build.sh: deploy/pins.env pins ceesafec $CEESAFE_VERSION; $CEESAFEC is $have" >&2
    exit 1
fi
if [ -n "$(git -C "$root" status --porcelain --untracked-files=no)" ]; then
    echo "build.sh: cosmostore has uncommitted changes; a release is built from a commit" >&2
    exit 1
fi
if git -C "$root" show HEAD:ceesafe.toml | grep -q '^\[patch\]'; then
    echo "build.sh: ceesafe.toml has a [patch]; a release is built from pinned commits only" >&2
    exit 1
fi
commit=$(git -C "$root" rev-parse HEAD)
short=$(git -C "$root" rev-parse --short=10 HEAD)
version=$(git -C "$root" show HEAD:ceesafe.toml | sed -n 's/^version = "\(.*\)"/\1/p' | head -1)
name=cosmostore-$version-$short

# emit <dir>: cosmostore at HEAD in <dir>, and the C emitted from it into <dir>/out/c
emit() {
    rm -rf "$1"
    mkdir -p "$1"
    git -C "$root" archive HEAD | tar -x -C "$1"
    # ceesafec fetches the pinned commits into its cache (~/.ceesafe) when they are not there, and checks each
    # checkout against the lock's hash
    (cd "$1" && "$CEESAFEC" build --emit c -o out/c > /dev/null)
    # web_tls's shim, named by ceesafe_link.txt with this machine's paths: copied into c/, and compile.sh written
    python3 "$here/linkmanifest.py" "$1/out/c" > /dev/null
}

# digest <dir>: one SHA-256 over the files' names and contents, in name order
digest() {
    (cd "$1" && find . -type f | LC_ALL=C sort | while read -r f; do printf '%s ' "$f"; shasum -a 256 < "$f"; done) |
        shasum -a 256 | cut -c1-64
}

work=$root/out/release
tree=$work/tree
mkdir -p "$work"
emit "$tree"
one=$(digest "$tree/out/c")
emit "$tree"
two=$(digest "$tree/out/c")
if [ "$one" != "$two" ]; then
    echo "build.sh: two emits of the same sources differ ($one, $two)" >&2
    exit 1
fi

pkg=$work/$name
rm -rf "$pkg"
mkdir -p "$pkg"
cp -R "$tree/out/c" "$pkg/c"
cp "$here/Dockerfile" "$pkg/"
{
    echo "cosmostore $version"
    echo "commit $commit"
    "$CEESAFEC" --version
    # each pinned repository once, from the lock: `<repository> <commit>`
    awk -F'"' '/^source = "git\+/ { url = substr($2, 5) } /^commit = / { print url, $2 }' "$tree/ceesafe.lock" |
        LC_ALL=C sort -u
    echo "c-sha256 $one"
    echo "compile sh compile.sh in c/ (gcc, OpenSSL 3)"
} > "$pkg/BUILD"
# without macOS's extended attributes, which GNU tar warns about
if tar --version 2> /dev/null | grep -q bsdtar; then xattrs=--no-xattrs; else xattrs=; fi
COPYFILE_DISABLE=1 tar $xattrs -C "$work" -czf "$work/$name.tar.gz" "$name"
rm -rf "$tree"
echo "$work/$name.tar.gz"
echo "c-sha256 $one"
