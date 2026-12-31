# The one home of every command this project runs. A CI job and a local check are
#  the same string here rather than two copies that drift apart.

# `bash` on all three CI runners and on a developer machine, so a recipe behaves
#  the same everywhere. The default is `sh`, which on Windows is whatever Git
#  happens to have put on `PATH`.
set shell := ["bash", "-uc"]

# Named once so the recipe that writes the notices and the one that diffs them
#  cannot disagree about which file that is. `pyproject.toml` names it too, in
#  `license-files`, because a manifest cannot read a recipe.
notices := "THIRD-PARTY-NOTICES.md"

# The local tag of `docker/regenerate.Dockerfile`; the digests inside it are the pins.
regenerate_image := "shazamio-core-regenerate"

[doc("Show the recipes")]
default:
    @just --list

# Separate from `install` because the CI test matrix wants the environment and
#  nothing else: `cargo-about` and the hook environments cost minutes on each of
#  the three runners, and neither is used to run a test.
[group("setup")]
[doc("The environment the tests need: the dependencies and the built extension")]
install-test:
    uv sync

# `--install-hooks` builds the hook environments now instead of during whichever
#  commit happens to be the first, which otherwise stalls for a minute with no
#  indication that it is downloading rather than checking.

# Without `--features cli` the install builds no executable at all and says so
#  only in a warning, because the `cargo-about` binary sits behind that feature.
#  https://github.com/EmbarkStudios/cargo-about/blob/f7394d5c8f618623573072caadf6594821c789b6/Cargo.toml#L23-L26
[group("setup")]
[doc("Everything a checkout needs: the dependencies, `cargo-about` and the `pre-commit` hooks")]
install: install-test
    cargo install cargo-about --locked --features cli --version "=$(just _pin cargo-about)"
    uv run pre-commit install --install-hooks

# A recipe rather than a `:=` variable: `just` evaluates every backtick before any
#  recipe runs, and the source archive carries the `justfile` without `tools/`, so
#  the `sdist` job died with `sed: can't read tools/Cargo.toml: No such file or directory`.
[doc("Print the exact version `tools/Cargo.toml` pins a tool to")]
_pin crate:
    #!/usr/bin/env bash
    set -euo pipefail

    version="$(sed -n 's/^{{ crate }} = "=\(.*\)"$/\1/p' tools/Cargo.toml)"
    test -n "$version" || { echo "No exact pin for {{ crate }} in tools/Cargo.toml." >&2; exit 1; }
    echo "$version"

[group("check")]
[doc("Every check that reads and never writes")]
lint: lint-rust lint-harness

# `--all-targets` is what reaches the `#[cfg(test)]` modules. The default target
#  set stops at the library, so every unit test would go unlinted.
#  https://doc.rust-lang.org/cargo/commands/cargo-clippy.html#target-selection
[group("check")]
[doc("Check the formatting and run `clippy`")]
lint-rust:
    cargo fmt --all --check
    cargo clippy --all-targets -- -D warnings

# Both tools come from one environment because `actionlint` shells out to
#  `shellcheck` for every `run:` block and finds it on `PATH`.
#  https://github.com/rhysd/actionlint/blob/914e7df21a07ef503a81201c76d2b11c789d3fca/docs/checks.md#shellcheck-integration-for-run
#  Given no path it globs the workflows itself. Given one it reads that file as a
#  workflow, which `.github/actions/*/action.yml` is not: every key of a composite
#  action is then reported as unexpected.
[group("check")]
[doc("Lint the scripts and the workflows, and check what the gate and the filters cover")]
lint-harness:
    uv run --only-group harness shellcheck $(git ls-files '*.sh')
    uv run --only-group harness actionlint
    uv run --only-group harness python scripts/check_ci_gate.py
    uv run --only-group harness python scripts/check_ci_filters.py
    uv run --only-group harness python scripts/check_dependabot.py
    uv run --only-group harness python scripts/check_justfile.py

[group("check")]
[doc("Reformat the crate")]
format:
    cargo fmt --all

# Nothing else compares the hand-written `.pyi` with the extension, and it had
#  drifted: `Recognizer.__init__` declared a parameter the runtime carries on
#  `__new__`, and three classes claimed to be `@dataclass`.

# `stubtest` compares declarations and never reads a call site, so what a caller
#  may do with what the entry points return is checked by type-checking the suite,
#  which calls them.
[group("check")]
[doc("Check the type stub against the built extension, and the suite against the stub")]
typecheck:
    uv run python -m mypy.stubtest shazamio_core.shazamio_core
    uv run mypy --strict tests

[group("check")]
[doc("Everything CI gates on; the first run downloads the MSRV toolchain")]
ci: lint typecheck test msrv licenses-check docs-build

[group("test")]
[doc("Run both suites")]
test: test-rust test-python

[group("test")]
[doc("Run the Python suite; extra arguments reach `pytest`")]
[positional-arguments]
test-python *args:
    uv run pytest "$@"

[group("test")]
[doc("Run the Rust suite; extra arguments reach `cargo test`")]
[positional-arguments]
test-rust *args:
    cargo test "$@"

# The fixtures, then the golden URIs from them: only the tests comparing a golden
#  run, each rewriting its `.uri` rather than failing. Inside the image so the bytes
#  do not depend on the local `ffmpeg` or `libm`; why it pins both is in its header.
#  Cargo writes to `/tmp` so the host's `target` never mixes with the image's.
[group("test")]
[doc("Rewrite every fixture and golden URI in `tests/data`, inside the pinned image")]
regenerate directory=".":
    docker build --quiet --file docker/regenerate.Dockerfile --tag {{ regenerate_image }} docker
    docker run --rm --user "$(id -u):$(id -g)" --volume "$(realpath {{ quote(directory) }}):/src" \
      --workdir /src --env CARGO_HOME=/tmp/cargo --env CARGO_TARGET_DIR=/tmp/target \
      {{ regenerate_image }} bash -c 'tests/data/generate.sh && UPDATE_EXPECT=1 cargo test --lib golden_uri'

# Runs on a copy of the tracked tree as it stands, so the check never writes.
[group("test")]
[doc("Check `tests/data` is what `regenerate` writes")]
regenerate-check:
    #!/usr/bin/env bash
    set -euo pipefail

    copy="$(mktemp -d)"
    trap 'rm -rf "$copy"' EXIT

    git ls-files -z | tar --null --files-from - --create | tar --extract --directory "$copy"
    just regenerate "$copy"
    diff --recursive tests/data "$copy/tests/data"

# Everything else builds with current stable, so a `cargo update` can raise the
#  real floor and stay green. Whoever builds the sdist on a distro toolchain is
#  the one who finds out.
[group("release")]
[doc("Check the crate against the Rust version it declares")]
msrv:
    #!/usr/bin/env bash
    set -euo pipefail

    # Read from `Cargo.toml` rather than restated here: a second copy would drift
    #  and leave the check running against a floor the crate no longer declares.
    version="$(sed -n 's/^rust-version = "\(.*\)"/\1/p' Cargo.toml)"

    rustup toolchain install "$version" --profile minimal
    cargo "+$version" check --locked --all-targets

# What the wheel ships beside `LICENSE`. Some crates carry their licence with
#  CRLF or a trailing blank line, which the whitespace hooks rewrite: the diff
#  below then fails on a later commit with no dependency having moved.
[group("release")]
[doc("Regenerate the third-party licence notices from `Cargo.lock`")]
licenses output=notices:
    #!/usr/bin/env bash
    set -euo pipefail

    cargo about generate --config licenses/about.toml licenses/notices.hbs --output-file {{ output }}

    normalized="$(mktemp)"
    trap 'rm -f "$normalized"' EXIT

    # `$(...)` drops every trailing newline, so the `printf` leaves exactly one.
    printf '%s\n' "$(sed 's/[[:space:]]*$//' {{ output }})" > "$normalized"
    cp "$normalized" {{ output }}

[group("release")]
[doc("Check the committed notices still match `Cargo.lock`")]
licenses-check:
    #!/usr/bin/env bash
    set -euo pipefail

    generated="$(mktemp)"
    trap 'rm -f "$generated"' EXIT

    just licenses "$generated"
    diff -u {{ notices }} "$generated"

# Nothing else opens a release archive, and every way of getting one wrong is
#  silent: a wheel without the stub type-checks as `Any`, a source archive
#  without `licenses/` fails nothing until `licenses-check` runs inside it, and
#  a long description PyPI cannot render is reported at upload or not at all.
#  What ships is decided by `include` in `Cargo.toml`, `license-files` in
#  `pyproject.toml` and `maturin` itself, none of which can see the others.
[group("release")]
[doc("Check the built artifacts in a directory carry and declare what they should")]
dist-check directory="dist":
    uv run --no-project python scripts/check_dist.py {{ quote(directory) }}
    uv run --no-project --with twine twine check {{ quote(directory) }}/*

# What a user receives, as opposed to what a wheel contains: nothing else here
#  installs one, and nothing else loads the extension it carries.
[group("release")]
[doc("Install a built wheel outside the checkout and import what it carries")]
dist-smoketest directory="dist":
    uv run --no-project python scripts/smoketest_dist.py {{ quote(directory) }}

# The recipe above cannot answer for a musl wheel: `uv` resolves by platform tag, so
#  installing one on the glibc machine that built it fails, naming `musllinux_1_2_x86_64`.
#  The same script runs inside Alpine instead, in an image carrying `uv`, a `python`
#  and no compiler, pinned by digest like every `uses:` in the workflow. The wheels
#  mount apart from the checkout, which the script compares against, and `UV_PYTHON`
#  reaches the container when it is set, as it reaches the recipe above.
[group("release")]
[doc("Install a built musl wheel inside Alpine and import what it carries")]
dist-smoketest-musl directory="dist":
    docker run --rm \
        --env UV_PYTHON \
        --volume {{ quote(justfile_directory()) }}:/src:ro \
        --volume "$(cd {{ quote(directory) }} && pwd)":/wheels:ro \
        --workdir /src \
        ghcr.io/astral-sh/uv:python3.12-alpine@sha256:bba3bd4965901846f025ae7375402ba859862bb83181f19d7e4a82f0f1f8388e \
        python scripts/smoketest_dist.py /wheels

# No `uv` image is built for riscv64, so the script runs in the official Python image
#  of the wheel's libc, `gnu` or `musl`, with `uv` installed from PyPI first. An x86
#  machine runs it under the emulator `docker/setup-qemu-action` registers in CI.
#  `uv` downloads no CPython for musl riscv64, so there `UV_PYTHON` has nothing to name:
#  the recipe below covers the free-threaded wheels.
[group("release")]
[doc("Install a built riscv64 wheel in an emulated container and import what it carries")]
dist-smoketest-riscv64 libc directory="dist":
    docker run --rm --platform linux/riscv64 \
        --env UV_PYTHON \
        --volume {{ quote(justfile_directory()) }}:/src:ro \
        --volume "$(cd {{ quote(directory) }} && pwd)":/wheels:ro \
        --workdir /src \
        {{ if libc == "gnu" { "python:3.12-slim@sha256:5e2bdb1b0d542d5039cffb8181c65930093949194a65c365dfb1b0fe13a4fa5b" } else if libc == "musl" { "python:3.12-alpine@sha256:c5ba3deef00c7758561a0f03c26f44f10589263d40e732b8748e0d1f38f6dd89" } else { error("libc is `gnu` or `musl`, not " + libc) } }} \
        sh -ec 'pip install --quiet --disable-pip-version-check --root-user-action=ignore uv && python scripts/smoketest_dist.py /wheels'

# The free-threaded musl riscv64 wheels run under the interpreters the musl build image
#  ships instead, which carries `uv`, the way `dist-smoketest-pypy` runs PyPy. The
#  two interpreters are the ones `docker/build-wheels.sh` names; keep them in sync.
[group("release")]
[doc("Install each free-threaded musl riscv64 wheel under the build image's own interpreters")]
dist-smoketest-riscv64-musl-free-threaded directory="dist":
    docker build --quiet --load --platform linux/riscv64 --build-arg BASE_IMAGE=musllinux --target musllinux \
        --tag shazamio_core-musllinux-riscv64 --file docker/Dockerfile {{ quote(justfile_directory()) }}
    docker run --rm --platform linux/riscv64 \
        --volume {{ quote(justfile_directory()) }}:/src:ro \
        --volume "$(cd {{ quote(directory) }} && pwd)":/wheels:ro \
        --workdir /src \
        shazamio_core-musllinux-riscv64 \
        bash -ec 'for python in /opt/python/cp314-cp314t/bin/python /opt/python/cp315-cp315t/bin/python; do UV_PYTHON="$python" "$python" scripts/smoketest_dist.py /wheels; done'

# PyPy has no stable ABI, so `docker/build-wheels.sh` builds one wheel per PyPy the
#  manylinux image ships, and the runner's CPython installs none of them. The script
#  runs under each of them inside that image, which carries `uv` and is built from its
#  own stage so the tag stays in the `Dockerfile`; `UV_PYTHON` names the interpreter.
#  https://github.com/astral-sh/uv/blob/46776a95d6686ac0160c10611327ce491e6b202f/crates/uv-cli/src/lib.rs#L3465-L3474
[group("release")]
[doc("Install each PyPy wheel under the PyPy it was built for and import what it carries")]
dist-smoketest-pypy directory="dist":
    docker build --quiet --load --build-arg BASE_IMAGE=manylinux --target manylinux \
        --tag shazamio_core-manylinux --file docker/Dockerfile {{ quote(justfile_directory()) }}
    docker run --rm \
        --volume {{ quote(justfile_directory()) }}:/src:ro \
        --volume "$(cd {{ quote(directory) }} && pwd)":/wheels:ro \
        --workdir /src \
        shazamio_core-manylinux \
        bash -ec 'for python in /opt/python/pp*/bin/python; do UV_PYTHON="$python" "$python" scripts/smoketest_dist.py /wheels; done'

# `--only-group` leaves the extension unbuilt: the API page is read from the type
#  stub, so the site needs no Rust toolchain.
#  `--strict` passes a link to a file the site does not contain, such as a README
#  link to `CONTRIBUTING.md` inside an included section, so the loop checks every
#  relative link of the built pages.
[group("docs")]
[doc("Build the documentation site into `site/` and check its links")]
docs-build:
    #!/usr/bin/env bash
    set -euo pipefail

    uv run --only-group docs zensical build --clean --strict

    dead=0
    while IFS=: read -r page href; do
        target="$(dirname "$page")/${href%%[?#]*}"
        if [[ ! -e "$target" ]]; then
            echo "docs-build: \`$page\` links to \`$href\`, which the site does not contain" >&2
            dead=1
        fi
    done < <(grep --recursive --only-matching --extended-regexp --include='*.html' 'href="[^"#:/][^":]*"' site | sed -E 's/href="([^"]*)"$/\1/')

    exit "$dead"

[group("docs")]
[doc("Serve the documentation site with live reload")]
docs-serve:
    uv run --only-group docs zensical serve
