#!/bin/sh
# Install the Roc compiler pinned in platform/main.roc into .tools/ (as
# .tools/roc), for this machine's OS and CPU. Public downloads, no login.
#
#   scripts/install_roc.sh [--with-source]   # the source has RustGlue.roc, for `just glue`
#
# The pin is either a release version (0.1.0-RC2, from roc-lang/roc) or a
# nightly tag (nightly-2026-09-29-7f11a82, from roc-lang/nightlies).
# Prints nothing but errors and the installed version; `--print-dirs` prints
# the binary and source directory names under .tools/ instead (for the justfile).
set -eu
cd "$(dirname "$0")/.."
pin=$(sed -n 's/.*roc: "\([^"]*\)".*/\1/p' platform/main.roc | head -1)
os=${ROC_OS:-}
if [ -z "$os" ]; then
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64) os=macos_apple_silicon ;;
        Darwin-x86_64) os=macos_x86_64 ;;
        Linux-aarch64 | Linux-arm64) os=linux_arm64 ;;
        Linux-x86_64) os=linux_x86_64 ;;
        *) echo "no Roc build for $(uname -s) $(uname -m)" >&2; exit 1 ;;
    esac
fi
case "$pin" in
    nightly-*)
        suffix=${pin#nightly-}
        base="https://github.com/roc-lang/nightlies/releases/download/$pin"
        bin_dir="roc_nightly-$os-$suffix"
        src_dir="roc_nightly-source-$suffix" ;;
    *)
        base="https://github.com/roc-lang/roc/releases/download/$pin"
        bin_dir="roc-$os-$pin"
        src_dir="roc-source-$pin" ;;
esac

if [ "${1:-}" = "--print-dirs" ]; then
    echo "$bin_dir $src_dir"
    exit 0
fi

mkdir -p .tools
dest=${ROC_DEST:-.tools}

fetch() {
    mkdir -p "$dest"
    curl -fsSL --proto =https -o "$dest/$1.tar.gz" "$base/$1.tar.gz"
    tar xzf "$dest/$1.tar.gz" -C "$dest"
    rm "$dest/$1.tar.gz"
}

if [ -n "${ROC_DEST:-}" ]; then
    # Another OS's compiler, for a container build: just unpack it.
    [ -x "$dest/$bin_dir/roc" ] || fetch "$bin_dir"
    exit 0
fi

if [ -x .tools/roc ] && .tools/roc version 2>/dev/null | grep -q -- "$pin"; then
    echo "roc $pin already installed"
else
    fetch "$bin_dir"
    ln -sf "$bin_dir/roc" .tools/roc
    .tools/roc version
fi
if [ "${1:-}" = "--with-source" ] && [ ! -d ".tools/$src_dir" ]; then
    fetch "$src_dir"
fi
