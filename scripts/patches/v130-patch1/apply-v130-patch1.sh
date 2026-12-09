#!/usr/bin/env bash

set -e

INSTALL_FOLDER=$1
export WORKSPACE_DIR="./v130-patch1-mirror-workspace"
export VALUES_FILE_DYNAMIC="${INSTALL_FOLDER}/partner-install/mcsp/resources/charts/bootstrap-cd-pipeline/values-dynamic.yaml"
export SECRETS_FILE="${INSTALL_FOLDER}/partner-install/mcsp/resources/charts/bootstrap-cd-pipeline/secrets.yaml"

# Embedded Keycloak (Concert hub) coordinates
KEYCLOAK_NAMESPACE="${KEYCLOAK_NAMESPACE:-concert-hub}"
KEYCLOAK_DEPLOYMENT="${KEYCLOAK_DEPLOYMENT:-ibm-solis-embedded-keycloak}"
KEYCLOAK_IMAGE_NAME="keycloak-embedded"
# Set DRY_RUN=true to only report what would be done
DRY_RUN="${DRY_RUN:-false}"

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

function main() {

    # need to validate parameters
    if [ -z "$INSTALL_FOLDER" ]; then
        log_error "Install folder not specified. Please rerun script in format: ./apply-v130-patch1.sh <path to install-folder>"
        exit 1
    fi
    if [ ! -d "$INSTALL_FOLDER" ]; then
        log_error "Error: Install folder $INSTALL_FOLDER does not exist."
        exit 1
    fi
    
    if [ ! -f "$INSTALL_FOLDER/partner-install/mcsp/resources/charts/bootstrap-cd-pipeline/template.env" ]; then
        log_error "Make sure the install folder path points to the SovereignCore directory and re-run"
        exit 1
    fi
    log_info "Validations passed"

    #source necessary template.env values
    source ${INSTALL_FOLDER}/partner-install/mcsp/resources/charts/bootstrap-cd-pipeline/template.env

    # extract variables from values.yaml and secrets.yaml
    QUAY_REGISTRY=$(yq -r '.registry.domain // ""' "$VALUES_FILE_DYNAMIC")
    IMAGE_REGISTRY=$(yq -r '.imageRegistry // ""' "$VALUES_FILE_DYNAMIC")
    QUAY_ORGANIZATION="sovcloud"
    CLUSTER_NAME=$(yq -r '.clusterName // ""' "${INSTALL_FOLDER}/config/global.yaml")

    ROOT_DIR=$(yq '.workingDir' "${INSTALL_FOLDER}/config/global.yaml")
    export KUBECONFIG="${ROOT_DIR}/ocp-cluster/auth/kubeconfig"

    # Required tooling
    for tool in oc yq jq curl; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            log_error "Required tool '$tool' not found in PATH"
            exit 1
        fi
    done

    if [ "$DRY_RUN" = "true" ]; then
        log_warning "DRY_RUN=true: no changes will be made to the cluster, Quay or the nodes"
    fi

    # disable Keycloak
    disable_keycloak

    # remove Keycloak image(s) from Quay container registry
    remove_keycloak_images_from_quay

    # remove Keycloak image(s) from the local worker node cache
    remove_keycloak_images_from_nodes

    log_info "v1.3.0-patch1 completed: embedded Keycloak disabled and its images removed"
}


# Run a command, or only print it when DRY_RUN=true
run() {
    if [ "$DRY_RUN" = "true" ]; then
        log_info "[dry-run] $*"
        return 0
    fi
    "$@"
}

# Print the full image references (registry/repo:tag) of the embedded Keycloak,
# taken from the deployment itself and from any other workload using the image.
keycloak_images_in_cluster() {
    oc get deploy,statefulset,daemonset,cronjob,job,pod -A -o json 2>/dev/null |
        jq -r --arg n "/${KEYCLOAK_IMAGE_NAME}[:@]" '
            .items[]
            | [ (.spec.template.spec.containers[]?, .spec.template.spec.initContainers[]?,
                 .spec.jobTemplate.spec.template.spec.containers[]?,
                 .spec.containers[]?, .spec.initContainers[]?) | .image ]
            | .[] | select(test($n))' | sort -u
}

# Print the namespace/name of all running (non-terminated) pods using the Keycloak image
keycloak_running_pods() {
    oc get pods -A -o json |
        jq -r --arg n "/${KEYCLOAK_IMAGE_NAME}[:@]" '
            .items[]
            | select(.status.phase != "Succeeded" and .status.phase != "Failed")
            | select([.spec.containers[]?.image, .spec.initContainers[]?.image] | any(.[]?; test($n)))
            | .metadata.namespace + "/" + .metadata.name'
}

disable_keycloak() {
    log_info "Disabling embedded Keycloak ($KEYCLOAK_NAMESPACE/$KEYCLOAK_DEPLOYMENT)"

    if ! oc get deploy "$KEYCLOAK_DEPLOYMENT" -n "$KEYCLOAK_NAMESPACE" >/dev/null 2>&1; then
        log_warning "Deployment $KEYCLOAK_NAMESPACE/$KEYCLOAK_DEPLOYMENT not found, nothing to scale down"
        return 0
    fi

    run oc scale deploy "$KEYCLOAK_DEPLOYMENT" -n "$KEYCLOAK_NAMESPACE" --replicas=0

    if [ "$DRY_RUN" != "true" ]; then
        log_info "Waiting for Keycloak pods to terminate"
        oc wait --for=delete pod -l "component=${KEYCLOAK_DEPLOYMENT}" \
            -n "$KEYCLOAK_NAMESPACE" --timeout=180s >/dev/null 2>&1 || true
        local remaining
        remaining=$(keycloak_running_pods)
        if [ -n "$remaining" ]; then
            log_error "Pods still using the Keycloak image after scale down:"
            echo "$remaining" >&2
            exit 1
        fi
    fi
    log_info "Embedded Keycloak scaled down to 0 replicas"
}

# Resolve the repository paths (within Quay) of the Keycloak image(s)
keycloak_repositories() {
    local registry="$1" image repo
    local images
    images=$(keycloak_images_in_cluster)
    if [ -z "$images" ]; then
        # Deployment already gone; fall back to the default location
        echo "${QUAY_ORGANIZATION}/cp/sovereign-cloud-platform/cp/solis-hub/${KEYCLOAK_IMAGE_NAME}"
        return 0
    fi
    while IFS= read -r image; do
        repo="${image#${registry}/}"
        repo="${repo%%@*}"
        repo="${repo%:*}"
        echo "$repo"
    done <<< "$images" | sort -u
}

# Find the Quay OAuth token: QUAY_OAUTH_TOKEN env, else the quay-oauth-credentials secret
get_quay_token() {
    if [ -n "${QUAY_OAUTH_TOKEN:-}" ]; then
        echo "$QUAY_OAUTH_TOKEN"
        return 0
    fi
    local ns
    ns=$(oc get quayregistry -A -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)
    ns="${ns:-quay-enterprise}"
    oc get secret quay-oauth-credentials -n "$ns" -o jsonpath='{.data.access-token}' 2>/dev/null | base64 -d
}

remove_keycloak_images_from_quay() {
    log_info "Removing Keycloak image(s) from Quay (${QUAY_REGISTRY})"

    if [ -z "$QUAY_REGISTRY" ]; then
        log_error "Could not determine the Quay registry from $VALUES_FILE_DYNAMIC"
        exit 1
    fi

    local token
    token=$(get_quay_token)
    if [ -z "$token" ]; then
        log_error "No Quay OAuth token available. Set QUAY_OAUTH_TOKEN or ensure secret quay-oauth-credentials exists"
        exit 1
    fi

    local curl_tls=(-k)
    local ca_file=""
    local ca
    ca=$(yq -r '.registry.caBundleCrt // ""' "$SECRETS_FILE" 2>/dev/null || true)
    if [ -n "$ca" ] && [ "$ca" != "null" ]; then
        ca_file=$(mktemp)
        trap 'rm -f "$ca_file"' EXIT
        printf '%s\n' "$ca" > "$ca_file"
        curl_tls=(--cacert "$ca_file")
    else
        log_warning "No Quay CA bundle found in $SECRETS_FILE, skipping TLS verification"
    fi

    local repo url code
    for repo in $(keycloak_repositories "$QUAY_REGISTRY"); do
        url="https://${QUAY_REGISTRY}/api/v1/repository/${repo}"
        code=$(curl -s "${curl_tls[@]}" -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer ${token}" "$url")
        case "$code" in
            200) ;;
            404)
                log_info "Repository $repo not found in Quay, already removed"
                continue
                ;;
            *)
                log_error "Unable to query Quay repository $repo (HTTP $code)"
                exit 1
                ;;
        esac
        if [ "$DRY_RUN" = "true" ]; then
            log_info "[dry-run] DELETE $url"
            continue
        fi
        code=$(curl -s "${curl_tls[@]}" -X DELETE -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer ${token}" "$url")
        if [ "$code" != "204" ]; then
            log_error "Failed to delete Quay repository $repo (HTTP $code)"
            exit 1
        fi
        log_info "Deleted Quay repository $repo"
    done
}

# Remove the Keycloak image from one node's container storage
remove_image_on_node() {
    local node="$1"
    local remote_cmd="ids=\$(crictl images 2>/dev/null | grep '/${KEYCLOAK_IMAGE_NAME}[ ]' | awk '{print \$3}' | sort -u); \
[ -z \"\$ids\" ] && { echo 'no keycloak image cached'; exit 0; }; \
for id in \$ids; do crictl rmi \"\$id\" || exit 1; done"
    oc debug "$node" -n default -q -- chroot /host /bin/sh -c "$remote_cmd" 2>&1 | sed "s|^|[${node#node/}] |"
    return "${PIPESTATUS[0]}"
}

remove_keycloak_images_from_nodes() {
    log_info "Removing Keycloak image(s) from node image caches"

    local nodes node
    nodes=$(oc get nodes -o name)
    if [ -z "$nodes" ]; then
        log_error "No nodes found"
        exit 1
    fi

    if [ "$DRY_RUN" = "true" ]; then
        for node in $nodes; do
            log_info "[dry-run] crictl rmi (${KEYCLOAK_IMAGE_NAME}) on ${node#node/}"
        done
        return 0
    fi

    local tmpdir
    tmpdir=$(mktemp -d)
    local pids=()
    for node in $nodes; do
        ( remove_image_on_node "$node" > "$tmpdir/${node#node/}.log" 2>&1 ) &
        pids+=("$!:${node#node/}")
    done

    local entry failed=0
    for entry in "${pids[@]}"; do
        if wait "${entry%%:*}"; then
            :
        else
            log_error "Failed to remove Keycloak image on ${entry#*:}"
            failed=1
        fi
        grep -v "no keycloak image cached" "$tmpdir/${entry#*:}.log" || true
    done
    rm -rf "$tmpdir"

    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
    log_info "Keycloak image removed from all node caches"
}

# Function to print colored messages
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

main "$@"
