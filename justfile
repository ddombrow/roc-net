# Run `just` to list recipes.

# Pass recipe arguments through as "$@" so quoted arguments keep their spaces.
set positional-arguments

# Use the project-local compiler installed by `just setup`.
export PATH := justfile_directory() / ".tools" + ":" + env("PATH")

# The Roc compiler pinned in the platform header (a release or a nightly).
roc_pin := `sed -n 's/.*roc: "\([^"]*\)".*/\1/p' platform/main.roc | head -1`
glue := ".tools/" + `scripts/install_roc.sh --print-dirs | cut -d' ' -f2` + "/src/glue/src/RustGlue.roc"
bin_dir := "target/examples"

# `roc build` options for every program built here. Roc 0.1.0-RC2's default
# build (--opt=speed) miscompiles some programs (tests/specialization_bug), so
# build with --opt=size until a fixed compiler is pinned; then set this to "".
roc_build_opt := "--opt=size"

default:
    @just --list

# Download the pinned Roc compiler (and its source, for glue) into .tools/
setup:
    scripts/install_roc.sh --with-source

# Build the Rust host for the native target
build:
    ./build.sh

# Build the Rust host for every supported target
build-all:
    ./build.sh --all

# Regenerate src/roc_platform_abi.rs after changing hosted or provided functions
glue:
    roc glue {{glue}} ./src/ platform/main.roc

# List the examples
examples:
    @ls examples

# Type-check every example (or just one)
check example="":
    #!/usr/bin/env bash
    set -uo pipefail
    status=0
    for dir in examples/{{ if example == "" { "*" } else { example } }}/; do
        if roc check "$dir/main.roc" >/dev/null 2>&1; then
            echo "ok    $dir"
        else
            echo "FAIL  $dir"
            roc check "$dir/main.roc"
            status=1
        fi
    done
    exit $status

# Build the host, then run an example: just run tcp_client 127.0.0.1:8080 hi
run example *args: build
    shift && roc examples/{{example}}/main.roc -- "$@"

# Build an example to target/examples/<name>
build-example example: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} examples/{{example}}/main.roc --output={{bin_dir}}/{{example}}

# Build every example to target/examples/ (catches link errors that `check` can't)
build-examples: build
    #!/usr/bin/env bash
    set -uo pipefail
    mkdir -p {{bin_dir}}
    status=0
    for dir in examples/*/; do
        name=$(basename "$dir")
        out=$(roc build {{roc_build_opt}} "$dir/main.roc" --output={{bin_dir}}/$name 2>&1)
        # roc exits 2 when the build succeeded with warnings.
        case $? in
            0) echo "ok    $name" ;;
            2) echo "warn  $name" ;;
            *) echo "FAIL  $name"; echo "$out" | tail -15; status=1 ;;
        esac
    done
    exit $status

# Start the concurrent echo server and check that a client gets its message back
smoke: build (build-example "tcp_echo_concurrent") (build-example "tcp_client")
    #!/usr/bin/env bash
    set -euo pipefail
    {{bin_dir}}/tcp_echo_concurrent 127.0.0.1:9471 >/dev/null &
    server=$!
    trap 'kill $server 2>/dev/null' EXIT
    sleep 0.5
    reply=$({{bin_dir}}/tcp_client 127.0.0.1:9471 "smoke test")
    echo "$reply"
    [ "$reply" = "Received: smoke test" ]

# Build every release target's host, bundle the platform, and test the bundle
# as an app would use it (served over HTTP; see ci/test_bundle.sh)
test-bundle:
    #!/usr/bin/env bash
    set -euo pipefail
    ./build.sh --all
    rm -f ./*.tar.zst
    ./bundle.sh
    ci/test_bundle.sh ./*.tar.zst

# Publish a GitLab release: test the bundle (just test-bundle), upload it to
# the project's package registry, and create the release and its tag. Needs a
# clean tree pushed to GitLab, a CHANGELOG.md section for the version, and
# `glab auth login`. Asks before uploading anything.
release version: test-bundle
    #!/usr/bin/env bash
    set -euo pipefail
    version={{version}}
    project=86936101
    [ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first." >&2; exit 1; }
    grep -q "^version = \"$version\"$" Cargo.toml || { echo "Cargo.toml's version isn't $version." >&2; exit 1; }
    git fetch -q gitlab
    [ "$(git rev-parse HEAD)" = "$(git rev-parse gitlab/main)" ] || { echo "Push HEAD to gitlab/main first." >&2; exit 1; }
    notes=$(awk -v v="## $version" '$0 == v {on=1; next} /^## / {on=0} on' CHANGELOG.md)
    [ -n "$notes" ] || { echo "CHANGELOG.md has no '## $version' section." >&2; exit 1; }
    bundle=$(ls ./*.tar.zst)
    file=$(basename "$bundle")
    url="https://gitlab.com/api/v4/projects/$project/packages/generic/roc-net/$version/$file"
    roc_pin={{roc_pin}}
    echo "Release v$version: $file ($(du -h "$bundle" | cut -f1)), built for Roc $roc_pin"
    read -r -p "Upload it and create the release? [y/N] " answer
    [ "$answer" = y ] || exit 1
    glab api --method PUT "projects/$project/packages/generic/roc-net/$version/$file" --input "$bundle" > /dev/null
    # The platform URL must serve exactly the bundle, since Roc checks its hash.
    curl -fsSL "$url" | cmp -s - "$bundle" || { echo "Downloading $url didn't return the bundle." >&2; exit 1; }
    printf '%s\n\n## Using it\n\n```roc\napp [main!] { roc: "%s", pf: platform "%s" }\n```\n' \
        "$notes" "$roc_pin" "$url" > target/release-notes.md
    glab release create "v$version" --ref "$(git rev-parse HEAD)" --name "roc-net $version" \
        --notes-file target/release-notes.md \
        --assets-links "[{\"name\": \"$file\", \"url\": \"$url\", \"link_type\": \"package\"}]"
    echo "Released v$version. Platform URL: $url"

# Regenerate the third-party license notices for the host (after changing dependencies)
licenses:
    python3 scripts/rust_notices.py

# Release one package (packages/NAME) as its own bundle, versioned on its
# own: just release-package protobuf 0.1.0. See scripts/release_package.sh.
release-package name version:
    scripts/release_package.sh {{name}} {{version}}

# The resp package's checks against a real Valkey too (in docker).
interop-valkey:
    #!/usr/bin/env bash
    set -euo pipefail
    cid=$(docker run -d --rm -p 127.0.0.1::6379 valkey/valkey:8)
    trap 'docker stop "$cid" >/dev/null' EXIT
    port=$(docker port "$cid" 6379 | head -1 | sed 's/.*://')
    for _ in $(seq 1 50); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.2; done
    VALKEY_ADDRESS="127.0.0.1:$port" roc packages/resp/tests/main.roc

# Bundle a package and check the bundle, without uploading anything.
bundle-package name version:
    DRY_RUN=1 scripts/release_package.sh {{name}} {{version}}

# Run the network tests (see scripts/run_net_tests.sh), every example's
# `expect`s, then the smoke test
test: (build-example "net_tests") build-log-tests build-noise-tests build-stdin-tests build-select-idle-tests build-fd-reuse-tests build-signal-tests smoke
    #!/usr/bin/env bash
    set -uo pipefail
    scripts/run_net_tests.sh {{bin_dir}}/net_tests || exit 1
    for f in $(grep -lE '^expect' examples/*/*.roc | xargs -n1 dirname | sort -u); do roc test "$f/main.roc" || exit 1; done
    # Each package's own tests (packages/NAME/*.roc's `expect`s).
    for pkg in packages/*/main.roc; do echo "== $(dirname "$pkg")"; roc test "$pkg" || exit 1; done
    # Packages' tests that need the platform (packages/NAME/tests/main.roc).
    for app in packages/*/tests/main.roc; do echo "== $app"; roc "$app" || exit 1; done

linux_programs := "examples/net_tests examples/tcp_echo_concurrent examples/udp_echo_server examples/line_server examples/chat_server tests/e2e tests/resolve_deadline tests/log tests/noise tests/stdin tests/select_idle tests/fd_reuse tests/signals"

# Build the Noise test vectors' program (tests/noise) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-noise-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/noise/main.roc --output={{bin_dir}}/noise

# Build the stdin checks' program (tests/stdin) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-stdin-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/stdin/main.roc --output={{bin_dir}}/stdin

# Build the idle Select check's program (tests/select_idle) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-select-idle-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/select_idle/main.roc --output={{bin_dir}}/select_idle

# Build the descriptor reuse check's program (tests/fd_reuse) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-fd-reuse-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/fd_reuse/main.roc --output={{bin_dir}}/fd_reuse

# Build the signal checks' program (tests/signals) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-signal-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/signals/main.roc --output={{bin_dir}}/signals

# Run tests/specialization_bug in every build mode; fails while the compiler still has the bug
specialization-bug: build
    #!/usr/bin/env bash
    set -uo pipefail
    mkdir -p {{bin_dir}}
    out={{bin_dir}}/specialization_bug
    status=0
    for opt in "--opt=speed" "--opt=speed --specialize=no" "--opt=size" "--opt=dev" "--opt=interpreter"; do
        roc build $opt tests/specialization_bug/main.roc --output=$out >/dev/null 2>&1 || { echo "$opt: build failed"; status=1; continue; }
        if result=$($out 2>&1); then
            printf '%-30s ok\n' "$opt"
        else
            printf '%-30s %s\n' "$opt" "$result"
            status=1
        fi
    done
    exit $status

# The same, on tests/specialization_bug/standalone: a minimal platform with none of roc-net's code
specialization-bug-standalone:
    #!/usr/bin/env bash
    set -uo pipefail
    cd tests/specialization_bug/standalone
    ./build.sh >/dev/null || exit 1
    out=$(mktemp -d)/repro
    status=0
    for opt in "--opt=speed" "--opt=speed --specialize=no" "--opt=size" "--opt=dev" "--opt=interpreter"; do
        roc build $opt app/main.roc --output=$out >/dev/null 2>&1 || { echo "$opt: build failed"; status=1; continue; }
        if result=$($out 2>&1); then
            printf '%-30s ok\n' "$opt"
        else
            printf '%-30s %s\n' "$opt" "$result"
            status=1
        fi
    done
    rm -r "$(dirname "$out")"
    exit $status

# Build the `Log` test program (tests/log) next to net_tests, where
# scripts/run_net_tests.sh finds it
build-log-tests: build
    @mkdir -p {{bin_dir}}
    roc build {{roc_build_opt}} tests/log/main.roc --output={{bin_dir}}/log
compose := "docker compose -f tests/e2e/compose.yaml"
roc_linux := ".tools/linux-arm64/" + `ROC_OS=linux_arm64 scripts/install_roc.sh --print-dirs | cut -d' ' -f1` + "/roc"

# Build the test programs for Linux into target/linux/<target>: arm64musl, x64musl (static), arm64glibc, x64glibc
build-linux target="arm64musl":
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p target/linux/{{target}}
    case "{{target}}" in
    *glibc)
        # Roc only links glibc programs on Linux: use its Linux build in a
        # Rocky 8 container, against Rocky 8's glibc (2.28).
        [ -f platform/targets/{{target}}/libc.so.6 ] || scripts/fetch_glibc_inputs.sh {{target}}
        if [ ! -x "{{roc_linux}}" ]; then
            ROC_OS=linux_arm64 ROC_DEST=.tools/linux-arm64 scripts/install_roc.sh
        fi
        ./build.sh --target {{target}}
        docker run --rm --platform linux/arm64 -v "$PWD:/work" -w /work rockylinux/rockylinux:8-minimal sh -euc '
            for program in {{linux_programs}}; do
                {{roc_linux}} build {{roc_build_opt}} --target={{target}} "$program/main.roc" --output="target/linux/{{target}}/$(basename "$program")" >/dev/null
                echo "built target/linux/{{target}}/$(basename "$program")"
            done' ;;
    *)
        ./build.sh --target {{target}}
        for program in {{linux_programs}}; do
            roc build {{roc_build_opt}} --target={{target}} "$program/main.roc" --output="target/linux/{{target}}/$(basename "$program")" >/dev/null
            echo "built target/linux/{{target}}/$(basename "$program")"
        done ;;
    esac

# Run the suite and cross-container e2e checks for every Linux build: musl on Alpine, glibc on Rocky 8 and 9 (needs docker)
linux-test: (build-linux "arm64musl") (build-linux "arm64glibc") (build-linux "x64musl") (build-linux "x64glibc")
    #!/usr/bin/env bash
    set -uo pipefail
    status=0
    platform_of() { case "$1" in x64*) echo linux/amd64 ;; *) echo linux/arm64 ;; esac; }
    suite() {
        echo "== test suite: $1 on $2"
        # A stage that hangs fails after 10 minutes instead of blocking the run.
        # -T and </dev/null: timeout runs compose in the background, where
        # reading from the terminal would stop it (SIGTTIN) instead of timing out.
        out=$(ROC_TARGET=$1 ROC_IMAGE=$2 ROC_PLATFORM=$(platform_of "$1") timeout 600 {{compose}} run --rm -T net-tests </dev/null 2>&1)
        code=$?
        if [ $code = 0 ]; then
            echo "$out" | tail -1
        else
            # Enough to see which check failed, and how.
            echo "$out" | tail -30
            status=1
            echo "FAILED (exit $code; 124 means it timed out)"
        fi
        {{compose}} down -t 1 >/dev/null 2>&1
    }
    resolver() {
        echo "== resolver deadlines: $1 on $2"
        ROC_TARGET=$1 ROC_IMAGE=$2 ROC_PLATFORM=$(platform_of "$1") timeout 600 {{compose}} run --rm -T resolve-deadline </dev/null | tail -1
        code=${PIPESTATUS[0]}
        [ $code = 0 ] || { status=1; echo "FAILED (exit $code; 124 means it timed out)"; }
        {{compose}} down -t 1 >/dev/null 2>&1
    }
    e2e() {
        echo "== e2e: $1 on $2"
        # Fresh containers every run, so none keep running an older binary.
        {{compose}} down -t 1 >/dev/null 2>&1
        ROC_TARGET=$1 ROC_IMAGE=$2 ROC_PLATFORM=$(platform_of "$1") timeout 600 {{compose}} up --force-recreate --exit-code-from e2e echo udp lines chat e2e </dev/null 2>/dev/null \
            | sed -n 's/^e2e-1 *| //p' | tail -1
        code=${PIPESTATUS[0]}
        [ $code = 0 ] || { status=1; echo "FAILED (exit $code; 124 means it timed out)"; }
        {{compose}} down -t 1 >/dev/null 2>&1
    }
    for arch in arm64 x64; do
        suite ${arch}musl alpine:3
        suite ${arch}glibc rockylinux/rockylinux:8-minimal
        suite ${arch}glibc rockylinux/rockylinux:9-minimal
        resolver ${arch}musl alpine:3
        resolver ${arch}glibc rockylinux/rockylinux:9-minimal
        e2e ${arch}musl alpine:3
        e2e ${arch}glibc rockylinux/rockylinux:9-minimal
    done
    exit $status

# Benchmark against Rust baselines and record results: just bench --label "what changed"
bench *args:
    python3 bench/run.py "$@"

# Benchmark on Linux (arm64, in docker): roc-net's musl and glibc builds and the Rust baseline
bench-linux: (build-linux "arm64musl") (build-linux "arm64glibc")
    #!/usr/bin/env bash
    set -euo pipefail
    roc build {{roc_build_opt}} --target=arm64musl bench/roc-echo/main.roc --output=target/linux/arm64musl/roc-echo >/dev/null
    docker run --rm --platform linux/arm64 -v "$PWD:/work" -w /work rockylinux/rockylinux:8-minimal \
        {{roc_linux}} build {{roc_build_opt}} --target=arm64glibc bench/roc-echo/main.roc --output=target/linux/arm64glibc/roc-echo >/dev/null
    docker run --rm --platform linux/arm64 -v "$PWD/bench:/bench" -w /bench -e CARGO_TARGET_DIR=/bench/target-linux rust:1.95-bookworm sh -c '
        rustup target add aarch64-unknown-linux-musl >/dev/null 2>&1
        cargo build -q --release --bins --target aarch64-unknown-linux-musl
        cargo build -q --release --bin echo-threads --bin echo-tokio --target aarch64-unknown-linux-gnu'
    docker run --rm --platform linux/arm64 -v "$PWD:/work" rust:1.95-bookworm sh /work/bench/linux.sh

# Show roc-net's recorded benchmark results over time
bench-history *metrics:
    python3 bench/run.py history "$@"

# Generate API docs from the platform's doc comments into target/docs/
docs:
    roc docs platform/main.roc --output=target/docs --no-cache
    @echo "Open target/docs/index.html"

# Remove build output (keeps .tools/)
clean:
    cargo clean
    rm -rf platform/targets/*/libhost.a
