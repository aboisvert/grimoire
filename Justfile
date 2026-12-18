set shell := ["bash", "-euo", "pipefail", "-c"]

nim_flags := "-d:release -d:strip --opt:speed --path:src"
nim_image := "nimlang/nim:2.2.12"

default:
    @just --list

# Version string from grimoire.nimble (e.g. 0.1.0)
version:
    @grep -E '^version' grimoire.nimble | head -1 | sed -E 's/.*= *"([^"]+)".*/\1/'

# Build release binaries for macOS arm64 and Linux amd64 into dist/
build:
    #!/usr/bin/env bash
    set -euo pipefail
    v="$(just version)"
    just build-darwin "$v"
    just build-linux "$v"
    echo "Built dist/grim-${v}-darwin-arm64 and dist/grim-${v}-linux-amd64"

build-darwin version:
    mkdir -p dist
    nim c {{nim_flags}} -o:"dist/grim-{{version}}-darwin-arm64" src/grimoire.nim

build-linux version:
    #!/usr/bin/env bash
    set -euo pipefail
    v="{{version}}"
    out="grim-${v}-linux-amd64"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    rsync -a \
        --exclude .git \
        --exclude dist \
        --exclude grim \
        --exclude nimble.paths \
        --exclude nimcache \
        --exclude .cursor \
        ./ "$tmp/"
    mkdir -p "$tmp/dist"
    docker_user=()
    if docker version 2>/dev/null | grep -q 'Podman Engine'; then
        # Rootless Podman: explicit -u breaks bind-mount writes (Permission denied at link).
        docker_user=(--userns=keep-id)
    else
        docker_user=(-u "$(id -u):$(id -g)")
    fi
    docker run --rm --platform linux/amd64 \
        -v "$tmp:/work" \
        -w /work \
        "${docker_user[@]}" \
        -e HOME=/tmp/nimhome \
        -e NIMBLE_DIR=/tmp/nimhome/.nimble \
        {{nim_image}} \
        bash -c 'mkdir -p /tmp/nimhome/.nimble && nimble install -y --depsOnly && nim c {{nim_flags}} -o:"dist/'"$out"'" src/grimoire.nim'
    mkdir -p dist
    cp "$tmp/dist/$out" "dist/$out"

# Run tests, build, tag, and publish a GitHub release for the nimble version
release:
    #!/usr/bin/env bash
    set -euo pipefail
    v="$(just version)"
    just check-version
    just preflight "$v"
    nimble test
    just build-darwin "$v"
    just build-linux "$v"
    (
        cd dist
        shasum -a 256 "grim-${v}-darwin-arm64" "grim-${v}-linux-amd64" > SHA256SUMS
    )
    # Capture before tagging: describe would otherwise see the new tag.
    prev="$(git describe --tags --abbrev=0 2>/dev/null || true)"
    changes="$(just changelog)"
    git tag "v${v}"
    git push origin "v${v}"
    notes="$(mktemp)"
    trap 'rm -f "$notes"' EXIT
    {
        echo "## Changes"
        echo ""
        if [[ -n "$changes" ]]; then
            while IFS= read -r line; do
                echo "- ${line}"
            done <<< "$changes"
        else
            echo "_No changes since the previous release._"
        fi
        if [[ -n "$prev" ]]; then
            echo ""
            echo "Full changelog: https://github.com/aboisvert/grimoire/compare/${prev}...v${v}"
        fi
        echo ""
        echo "## Binaries"
        echo ""
        echo "- \`grim-${v}-darwin-arm64\` — macOS Apple Silicon"
        echo "- \`grim-${v}-linux-amd64\` — Linux x86_64 (glibc, dynamic; built in \`nimlang/nim:2.2.12\`)"
        echo ""
        echo "Verify with \`SHA256SUMS\` in this release."
    } > "$notes"
    gh release create "v${v}" \
        --title "v${v}" \
        --notes-file "$notes" \
        "dist/grim-${v}-darwin-arm64" \
        "dist/grim-${v}-linux-amd64" \
        "dist/SHA256SUMS"
    echo "Published https://github.com/aboisvert/grimoire/releases/tag/v${v}"
    next="$(just next-patch "$v")"
    just bump-version "$next"
    git add grimoire.nimble src/grimoire/cli.nim tests/topcompat.nim USAGE.md
    git commit -m "Bump version to ${next}"
    git push origin main
    echo "Development version is now ${next} (commit and push to main)"

# Commit subjects since the previous tag, omitting version-bump commits
changelog:
    #!/usr/bin/env bash
    set -euo pipefail
    if prev="$(git describe --tags --abbrev=0 2>/dev/null)"; then
        range="${prev}..HEAD"
    else
        range="HEAD"
    fi
    git log --format='%s' --invert-grep --grep='^Bump version to ' "$range"

# Print semver with patch incremented (e.g. 0.1.0 -> 0.1.1)
next-patch version:
    #!/usr/bin/env bash
    set -euo pipefail
    v="{{version}}"
    IFS='.' read -r major minor patch <<< "$v"
    if [[ -z "${major:-}" || -z "${minor:-}" || -z "${patch:-}" ]]; then
        echo "invalid semver: $v" >&2
        exit 1
    fi
    echo "${major}.${minor}.$((patch + 1))"

# Print the version embedded in each source file (one per line, with a label)
version-sources:
    #!/usr/bin/env bash
    set -euo pipefail
    nimble_v="$(grep -E '^version' grimoire.nimble | head -1 | sed -E 's/.*= *"([^"]+)".*/\1/')"
    cli_v="$(grep -E 'Version\* = ' src/grimoire/cli.nim | head -1 | sed -E 's/.*Version\* = *"([^"]+)".*/\1/')"
    usage_v="$(grep -F 'currently `' USAGE.md | head -1 | sed -E 's/.*currently `([^`]+)`.*/\1/')"
    printf 'grimoire.nimble\t%s\n' "$nimble_v"
    printf 'src/grimoire/cli.nim\t%s\n' "$cli_v"
    printf 'USAGE.md\t%s\n' "$usage_v"

# Fail unless every source reports the same version
check-version:
    #!/usr/bin/env bash
    set -euo pipefail
    v="$(just version)"
    echo "checking version strings against grimoire.nimble: ${v}"
    bad=0
    while IFS=$'\t' read -r file got; do
        if [[ "$got" != "$v" ]]; then
            echo "version mismatch in ${file}: expected ${v}, found ${got}" >&2
            bad=1
        fi
    done < <(just version-sources)
    if [[ "$bad" -ne 0 ]]; then
        echo "version strings are out of sync" >&2
        exit 1
    fi
    echo "all version strings agree on ${v}"

# Update version strings for the next development cycle.
# Uses temp-file substitution (not `sed -i`) so it works on both GNU/Linux and
# macOS, whose sed variants disagree on the `-i` syntax.
bump-version to:
    #!/usr/bin/env bash
    set -euo pipefail
    from="$(just version)"
    to="{{to}}"
    if [[ "$from" == "$to" ]]; then
        exit 0
    fi
    # Check the current strings agree before changing them, so we never
    # propagate a stale value into the substitutions.
    just check-version
    replace_in_file() {
        local file="$1" pattern="$2" replacement="$3"
        local tmp
        tmp="$(mktemp)"
        cp "$file" "$tmp"
        sed "s/${pattern}/${replacement}/g" "$tmp" > "${tmp}.out"
        mv "${tmp}.out" "$file"
        rm -f "$tmp"
    }
    replace_in_file grimoire.nimble "version       = \"${from}\"" "version       = \"${to}\""
    replace_in_file src/grimoire/cli.nim "Version\\* = \"${from}\"" "Version* = \"${to}\""
    replace_in_file USAGE.md "currently \`${from}\`" "currently \`${to}\`"
    echo "bumped version ${from} -> ${to}"
    just check-version

preflight version:
    #!/usr/bin/env bash
    set -euo pipefail
    v="{{version}}"
    just check-version
    command -v nim >/dev/null || { echo "nim not found"; exit 1; }
    command -v docker >/dev/null || { echo "docker not found"; exit 1; }
    command -v gh >/dev/null || { echo "gh not found"; exit 1; }
    if [[ -z "$v" ]]; then
        echo "empty version from grimoire.nimble"
        exit 1
    fi
    if [[ -n "$(git status --porcelain)" ]]; then
        echo "working tree is not clean"
        exit 1
    fi
    branch="$(git rev-parse --abbrev-ref HEAD)"
    if [[ "$branch" != "main" ]]; then
        echo "expected branch main, got $branch"
        exit 1
    fi
    git fetch origin main
    if [[ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]]; then
        echo "HEAD is not origin/main"
        exit 1
    fi
    if git rev-parse "v${v}" >/dev/null 2>&1; then
        echo "tag v${v} already exists locally"
        exit 1
    fi
    if git ls-remote --tags origin "refs/tags/v${v}" | grep -q .; then
        echo "tag v${v} already exists on origin"
        exit 1
    fi
    if gh release view "v${v}" >/dev/null 2>&1; then
        echo "GitHub release v${v} already exists"
        exit 1
    fi
