#!/usr/bin/env bash
# mirror-chart-images.sh: mirror the MongoDB VM chart images from registry.redhat.io
# to <QUAY_REGISTRY>/<QUAY_ORG>/<same path>:<same tag>. Details: sovcore-utils/scripts-index.md
#
# Usage: mirror-chart-images.sh [--dry-run] [IMAGE ...]
# Requires: skopeo; env QUAY_REGISTRY, QUAY_USER, QUAY_PASSWORD, REDHAT_USERNAME, REDHAT_PASSWORD
set -euo pipefail

# Keep in sync with the chart (grep registry.redhat.io chart/templates)
DEFAULT_IMAGES=(
  "registry.redhat.io/openshift4/ose-cli-rhel9:v4.20"
  "registry.redhat.io/openshift-logging/fluentd-rhel9:v1.16.2-2"
  "registry.redhat.io/ansible-automation-platform/ee-minimal-rhel9:2.18.9-3"
)

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

DRY_RUN=0
IMAGES=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '/^# Usage/,/^# Requires/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)        fail "unknown option: $arg (use --dry-run)" ;;
    *)         IMAGES+=("$arg") ;;
  esac
done
(( ${#IMAGES[@]} )) || IMAGES=("${DEFAULT_IMAGES[@]}")

command -v skopeo >/dev/null 2>&1 || fail "skopeo not found in PATH"

QUAY="${QUAY_REGISTRY:-}"; QUAY="${QUAY#https://}"; QUAY="${QUAY#http://}"; QUAY="${QUAY%/}"
ORG="${QUAY_ORG:-sovcloud}"
TLS_VERIFY="${TARGET_REGISTRY_TLS_VERIFY:-true}"
[[ -n "$QUAY" ]] || fail "QUAY_REGISTRY is not set"
[[ "$TLS_VERIFY" == "true" ]] || log "WARNING: TLS verification of Quay is disabled"

if (( ! DRY_RUN )); then
  [[ -n "${QUAY_USER:-}" ]]         || fail "QUAY_USER is not set"
  [[ -n "${QUAY_PASSWORD:-}" ]]     || fail "QUAY_PASSWORD is not set"
  [[ -n "${REDHAT_USERNAME:-}" ]]   || fail "REDHAT_USERNAME is not set"
  [[ -n "${REDHAT_PASSWORD:-}" ]]   || fail "REDHAT_PASSWORD is not set"

  AUTH_FILE="$(mktemp)"; chmod 600 "$AUTH_FILE"; echo '{"auths":{}}' > "$AUTH_FILE"
  trap 'rm -f "$AUTH_FILE"' EXIT

  login() {   # <registry> <user> <password> <tls-verify>
    printf '%s' "$3" | skopeo login --authfile "$AUTH_FILE" --tls-verify="$4" \
      --username "$2" --password-stdin "$1" >/dev/null || fail "login to $1 failed"
    log "Logged in to $1"
  }
  login registry.redhat.io "$REDHAT_USERNAME" "$REDHAT_PASSWORD" true
  login "$QUAY" "$QUAY_USER" "$QUAY_PASSWORD" "$TLS_VERIFY"
fi

FAILED=()
for src in "${IMAGES[@]}"; do
  [[ "$src" == registry.redhat.io/*:* ]] || { log "SKIP $src (expected registry.redhat.io/<path>:<tag>)"; FAILED+=("$src"); continue; }
  dst="${QUAY}/${ORG}/${src#registry.redhat.io/}"
  log "=== $src -> $dst"
  (( DRY_RUN )) && continue

  if ! skopeo copy --all --retry-times 5 --authfile "$AUTH_FILE" \
         --dest-tls-verify="$TLS_VERIFY" "docker://$src" "docker://$dst"; then
    log "copy FAILED: $src"; FAILED+=("$src"); continue
  fi

  # Verify the copy kept the same manifest digest (so tag and digest pulls both work)
  s_dig=$(skopeo inspect --raw --authfile "$AUTH_FILE" "docker://$src" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
  d_dig=$(skopeo inspect --raw --authfile "$AUTH_FILE" --tls-verify="$TLS_VERIFY" "docker://$dst" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
  if [[ "$s_dig" == "$d_dig" ]]; then
    log "OK sha256:${d_dig}"
  else
    log "DIGEST MISMATCH: $src (sha256:${s_dig}) vs $dst (sha256:${d_dig})"; FAILED+=("$src")
  fi
done

if (( DRY_RUN )); then
  log "Dry run finished; nothing was copied."
elif (( ${#FAILED[@]} )); then
  printf 'ERROR: failed: %s\n' "${FAILED[@]}" >&2; exit 1
else
  log "All images mirrored under ${QUAY}/${ORG}/"
fi
