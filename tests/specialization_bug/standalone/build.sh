#!/usr/bin/env bash
# Build the standalone reproduction's host for this machine (Linux x86-64 or
# arm64, musl), and put it with musl's startup and C library files in
# platform/targets/. Those files are Zig's musl build, which roc-net's
# scripts/fetch_linux_runtime.py downloads and verifies; none of roc-net's own
# host code is used.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
case "$(uname -m)" in
    x86_64) target=x64musl; triple=x86_64-unknown-linux-musl ;;
    aarch64 | arm64) target=arm64musl; triple=aarch64-unknown-linux-musl ;;
    *) echo "unsupported CPU: $(uname -m)" >&2; exit 1 ;;
esac
runtime="$root/platform/targets/$target"
if [ ! -f "$runtime/rcrt1.o" ]; then
    python3 "$root/scripts/fetch_linux_runtime.py" "$target"
fi
(cd "$here/host" && cargo build --release --target "$triple")
out="$here/platform/targets/$target"
mkdir -p "$out"
for file in rcrt1.o libc.a libunwind.a libzigc.a libcompiler_rt.a; do
    cp "$runtime/$file" "$out/"
done
cp "$here/host/target/$triple/release/libhost.a" "$out/"
echo "built $out"
