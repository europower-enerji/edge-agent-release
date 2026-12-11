#!/usr/bin/env bash
# Votech Edge Agent: upgrade with Docker, with a signature check first and an automatic return afterwards (EMS-609).
#
#   sudo ./update.sh                 upgrade to the newest version
#   sudo ./update.sh 4.18.0          upgrade (or go back) to that version
#   sudo ./update.sh --back          return to the version that ran before the last upgrade
#   sudo ./update.sh --check         only check the signature of the image in docker-compose.yml (before a first start)
#
# Run it in the agent folder (/opt/edge-agent on Linux), next to docker-compose.yml and .env. Only the image line of
# docker-compose.yml changes, so your own changes to that file and your .env are kept; the file as it was is kept as
# docker-compose.previous.yml.
#
#  1. Reads the image of the new version from its release (the image is named by its digest, so the image checked is
#     the image that runs).
#  2. Checks the image's signature with cosign: it must have been signed by Votech's release workflow for a version
#     tag. An unsigned or changed image is refused and nothing changes. cosign is downloaded once to .tools/ and checked
#     against its pinned SHA-256 when it is not installed.
#  3. Starts the new version and watches it for two minutes. If it stops or restarts in that time, the previous version
#     is started again and the script ends with RESULT: FAIL.
set -euo pipefail

RELEASES="https://github.com/europower-enerji/edge-agent-release/releases"
IMAGE="ghcr.io/europower-enerji/edge-agent"
CONTAINER="edge-agent"
# Who may sign: the release workflow of votech-agent, run for a version tag, through GitHub's OpenID Connect issuer
SIGNER='^https://github\.com/europower-enerji/edge-agent-release/\.github/workflows/release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
ISSUER="https://token.actions.githubusercontent.com"
COSIGN_VERSION="v3.1.6"
COSIGN_SHA256_AMD64="318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6"
COSIGN_SHA256_ARM64="bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334"
WATCH_SECONDS="${WATCH_SECONDS:-120}"

COMPOSE="docker-compose.yml"
PREVIOUS="docker-compose.previous.yml"

pass() { printf 'PASS  %s\n' "$*"; }
info() { printf 'INFO  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; }
stop_here() { fail "$*"; printf '\nRESULT: FAIL. Stopped here; the running agent was not changed.\n'; exit 1; }
step() { printf '\n== %s\n' "$*"; }

image_of() { sed -n 's/^[[:space:]]*image:[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$1" | head -n1; }

set_image() { # file, image reference
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    sed -E "s#^([[:space:]]*image:[[:space:]]*)[^[:space:]#]+#\1$2#" "$1" > "$tmp"
    [ "$(image_of "$tmp")" = "$2" ] || { rm -f "$tmp"; stop_here "could not set the image line of $1"; }
    cat "$tmp" > "$1"
    rm -f "$tmp"
}

cosign_bin() {
    if command -v cosign >/dev/null 2>&1; then command -v cosign; return; fi
    local arch sha file
    case "$(uname -m)" in
        x86_64) arch=amd64; sha=$COSIGN_SHA256_AMD64 ;;
        aarch64 | arm64) arch=arm64; sha=$COSIGN_SHA256_ARM64 ;;
        *) stop_here "no cosign for $(uname -m); install cosign $COSIGN_VERSION and run again" ;;
    esac
    file=".tools/cosign-$COSIGN_VERSION-linux-$arch"
    if [ ! -x "$file" ]; then
        mkdir -p .tools
        curl -fsSL --retry 3 -o "$file.part" \
            "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$arch" ||
            stop_here "could not download cosign; install cosign $COSIGN_VERSION and run again"
        echo "$sha  $file.part" | sha256sum -c --quiet - >/dev/null 2>&1 ||
            { rm -f "$file.part"; stop_here "the downloaded cosign does not match its pinned SHA-256"; }
        chmod +x "$file.part" && mv "$file.part" "$file"
    fi
    echo "$PWD/$file"
}

check_signature() { # image reference with a digest
    [[ "$1" == "$IMAGE":*@sha256:* ]] || stop_here "the release names $1, not $IMAGE with a digest; ask Votech"
    local cosign out
    cosign="$(cosign_bin)"
    if out="$("$cosign" verify --certificate-identity-regexp "$SIGNER" --certificate-oidc-issuer "$ISSUER" "$1" 2>&1)"; then
        pass "signature: signed by Votech's release workflow ($1)"
    else
        printf '%s\n' "$out" | tail -n 5
        stop_here "the signature of $1 is missing or not Votech's: do not install it, tell Votech"
    fi
}

# True when the container runs the expected image and neither stops nor restarts for WATCH_SECONDS
stays_up() {
    local want=$1 start running image restarts waited=0
    sleep 5
    start="$(docker inspect -f '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || echo x)"
    [ "$start" != x ] || { fail "no container $CONTAINER"; return 1; }
    while [ "$waited" -lt "$WATCH_SECONDS" ]; do
        running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || echo false)"
        image="$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || echo "")"
        restarts="$(docker inspect -f '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || echo 0)"
        if [ "$running" != true ] || [ "$restarts" != "$start" ]; then
            fail "the agent stopped or restarted after ${waited}s"
            docker logs --tail 15 "$CONTAINER" 2>&1 | sed 's/^/      /'
            return 1
        fi
        [ "$image" = "$want" ] || { fail "the container runs $image, not $want"; return 1; }
        sleep 5
        waited=$((waited + 5))
    done
    pass "the agent stayed up for ${WATCH_SECONDS}s"
}

start_with() { # image reference
    set_image "$COMPOSE" "$1"
    docker compose pull --quiet
    docker compose up -d --remove-orphans
}

if [ ! -f "$COMPOSE" ] || [ ! -f .env ]; then
    stop_here "run this in the agent folder, next to $COMPOSE and .env (Linux: cd /opt/edge-agent)"
fi
command -v docker >/dev/null || stop_here "docker is not installed"
current="$(image_of "$COMPOSE")"
[ -n "$current" ] || stop_here "no image line in $COMPOSE"

if [ "${1:-}" = "--check" ]; then
    step "Signature"
    check_signature "$current"
    printf '\nRESULT: PASS\n'
    exit 0
fi

step "Version"
if [ "${1:-}" = "--back" ]; then
    [ -f "$PREVIOUS" ] || stop_here "no $PREVIOUS: there was no upgrade with this script yet"
    target="$(image_of "$PREVIOUS")"
    info "back to $target"
else
    if [ -n "${1:-}" ]; then
        [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || stop_here "'$1' is not a version such as 4.18.0"
        url="$RELEASES/download/v$1/docker-compose.yml"
    else
        url="$RELEASES/latest/download/docker-compose.yml"
    fi
    release="$(mktemp)"
    trap 'rm -f "$release"' EXIT
    curl -fsSL --retry 3 -o "$release" "$url" || stop_here "could not download $url"
    target="$(image_of "$release")"
    [ -n "$target" ] || stop_here "no image line in $url"
    info "now:  $current"
    info "next: $target"
fi
if [ "$target" = "$current" ]; then
    pass "this version already runs"
    printf '\nRESULT: PASS\n'
    exit 0
fi

step "Signature"
check_signature "$target"

step "Start the new version"
cp "$COMPOSE" "$PREVIOUS"
start_with "$target"
info "watching it for ${WATCH_SECONDS}s"
if stays_up "$target"; then
    printf '\nRESULT: PASS. Upgraded to %s; the previous version is kept in %s (./update.sh --back).\n' "$target" "$PREVIOUS"
    exit 0
fi

step "Back to the previous version"
cp "$PREVIOUS" "$COMPOSE"
docker compose up -d --remove-orphans
if stays_up "$current"; then
    printf '\nRESULT: FAIL. %s did not stay up; %s runs again. Send the log lines above to Votech.\n' "$target" "$current"
else
    printf '\nRESULT: FAIL. Neither version stays up: send the log lines above to Votech (docker compose logs).\n'
fi
exit 1
