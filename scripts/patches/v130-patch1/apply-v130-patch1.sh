#!/usr/bin/env bash

set -e

INSTALL_FOLDER=$1
VALUES_FILE_DYNAMIC=""
SECRETS_FILE=""

# Embedded Keycloak (Concert hub) coordinates
KEYCLOAK_NAMESPACE="${KEYCLOAK_NAMESPACE:-concert-hub}"
KEYCLOAK_DEPLOYMENT="${KEYCLOAK_DEPLOYMENT:-ibm-solis-embedded-keycloak}"
KEYCLOAK_IMAGE_NAME="keycloak-embedded"
# Set DRY_RUN=true to only report what would be done
DRY_RUN="${DRY_RUN:-false}"
# Node image removal: max nodes handled at the same time, and attempts per node
# when the debug helper pod cannot be started (e.g. slow image pull)
NODE_PARALLELISM="${NODE_PARALLELISM:-5}"
NODE_DEBUG_ATTEMPTS="${NODE_DEBUG_ATTEMPTS:-3}"
# Nodes whose cache could not be checked (helper pod never started)
UNVERIFIED_NODES=""
# Exit code when the patch finished but some nodes could not be checked
EXIT_INCOMPLETE=2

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
    
    # Required tooling
    for tool in oc yq jq curl; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            log_error "Required tool '$tool' not found in PATH"
            exit 1
        fi
    done

    local chart_dir="" candidate
    for candidate in "partner-install/mcsp" "mcsp"; do
        if [ -f "$INSTALL_FOLDER/$candidate/resources/charts/bootstrap-cd-pipeline/values-dynamic.yaml" ]; then
            chart_dir="$INSTALL_FOLDER/$candidate/resources/charts/bootstrap-cd-pipeline"
            break
        fi
    done
    if [ -z "$chart_dir" ]; then
        log_error "Make sure the install folder path points to the SovereignCore directory and re-run"
        exit 1
    fi
    VALUES_FILE_DYNAMIC="$chart_dir/values-dynamic.yaml"
    SECRETS_FILE="$chart_dir/secrets.yaml"
    export VALUES_FILE_DYNAMIC SECRETS_FILE
    log_info "Validations passed"

    # extract variables from values.yaml
    QUAY_REGISTRY=$(yq -r '.registry.domain // ""' "$VALUES_FILE_DYNAMIC")
    QUAY_ORGANIZATION="sovcloud"

    resolve_kubeconfig

    if [ "$DRY_RUN" = "true" ]; then
        log_warning "DRY_RUN=true: no changes will be made to the cluster, Quay or the nodes"
    fi

    # disable Keycloak
    disable_keycloak

    # remove Keycloak image(s) from Quay container registry
    remove_keycloak_images_from_quay

    # remove Keycloak image(s) from the local worker node cache
    remove_keycloak_images_from_nodes

    if [ -n "$UNVERIFIED_NODES" ]; then
        log_warning "v1.3.0-patch1 completed, but the image cache of these nodes could not be checked:${UNVERIFIED_NODES}"
        log_warning "Re-run this script when the cluster can pull the debug helper image; it is safe to re-run"
        log_warning "The patch is NOT fully complete. Exiting with code ${EXIT_INCOMPLETE}"
        exit "$EXIT_INCOMPLETE"
    else
        log_info "v1.3.0-patch1 completed: embedded Keycloak disabled and its images removed"
    fi
}


# Select the kubeconfig from the install itself: .kubeconfigPath in global.yaml,
# then <workingDir>/ocp-cluster/auth/kubeconfig (enclave), then
# <workingDir>/.kube/config (Fusion HCI / BYO OpenShift). Among the ones that
# exist, prefer one that can reach the cluster, else the first one.
# A KUBECONFIG from the environment is used only when none of those exists, so a
# stale shell setting cannot redirect this script to another cluster.
resolve_kubeconfig() {
    local global_config="${INSTALL_FOLDER}/config/global.yaml"
    local root_dir config_kc candidate
    local candidates=() existing=()
    root_dir=$(yq -r '.workingDir // ""' "$global_config" 2>/dev/null || true)
    config_kc=$(yq -r '.kubeconfigPath // ""' "$global_config" 2>/dev/null || true)
    [ "$root_dir" = "null" ] && root_dir=""
    [ "$config_kc" = "null" ] && config_kc=""

    [ -n "$config_kc" ] && candidates+=("$config_kc")
    if [ -n "$root_dir" ]; then
        candidates+=("$root_dir/ocp-cluster/auth/kubeconfig" "$root_dir/.kube/config")
    fi
    for candidate in "${candidates[@]}"; do
        [ -f "$candidate" ] && existing+=("$candidate")
    done

    if [ "${#existing[@]}" -gt 0 ]; then
        for candidate in "${existing[@]}"; do
            if oc --kubeconfig "$candidate" --request-timeout=15s whoami >/dev/null 2>&1; then
                export KUBECONFIG="$candidate"
                log_info "Using kubeconfig $KUBECONFIG"
                return 0
            fi
        done
        export KUBECONFIG="${existing[0]}"
        log_warning "No kubeconfig could authenticate with the cluster, using $KUBECONFIG"
        return 0
    fi
    if [ -n "${KUBECONFIG:-}" ] && [ -f "$KUBECONFIG" ]; then
        log_info "Using KUBECONFIG from the environment: $KUBECONFIG"
        return 0
    fi
    log_error "No kubeconfig found. Check kubeconfigPath and workingDir in ${global_config}, or set KUBECONFIG"
    exit 1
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
        local remaining waited=0
        remaining=$(keycloak_running_pods)
        while [ -n "$remaining" ] && [ "$waited" -lt 180 ]; do
            sleep 5
            waited=$((waited + 5))
            remaining=$(keycloak_running_pods)
        done
        if [ -n "$remaining" ]; then
            log_error "Pods still using the Keycloak image after scale down:"
            echo "$remaining" >&2
            exit 1
        fi
    fi
    log_info "Embedded Keycloak scaled down to 0 replicas"
}

# Resolve the repository paths (within Quay) of the Keycloak image(s).
# Images not hosted in the given registry are reported and skipped, so an empty
# result with images present in the cluster means none can be removed from Quay.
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
        case "$image" in
            "${registry}/"*) ;;
            *)
                log_warning "Image $image is not hosted in ${registry}, skipping it" >&2
                continue
                ;;
        esac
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

    local repo url code repos
    repos=$(keycloak_repositories "$QUAY_REGISTRY")
    if [ -z "$repos" ]; then
        log_error "Keycloak image(s) found in the cluster, but none is hosted in ${QUAY_REGISTRY}; cannot remove them from Quay"
        exit 1
    fi
    for repo in $repos; do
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
        # Confirm the repository is really gone
        code=$(curl -s "${curl_tls[@]}" -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer ${token}" "$url")
        if [ "$code" != "404" ]; then
            log_error "Quay repository $repo still present after delete (HTTP $code)"
            exit 1
        fi
        log_info "Deleted Quay repository $repo"
    done
}

# Remove the Keycloak image from one node's container storage.
# Return codes: 0 image removed or absent, 1 removal failed, 2 node could not be checked
# (the debug helper pod did not start on any attempt).
remove_image_on_node() {
    local node="$1" attempt out
    # Runs on the node (chroot /host); $1 is the image name.
    local remote_cmd
    remote_cmd=$(cat <<'EOF'
img="$1"
ids=$(crictl images 2>/dev/null | grep "/${img}[ ]" | awk '{print $3}' | sort -u)
if [ -z "$ids" ]; then
    echo "KEYCLOAK_IMAGE_ABSENT"
    exit 0
fi
for id in $ids; do
    # stopped containers of a deleted pod can still hold the image
    for c in $(crictl ps -a -q --image "$id" 2>/dev/null); do
        crictl rm "$c" >/dev/null 2>&1 || true
    done
    ok=1
    for i in 1 2 3 4 5 6; do
        crictl inspecti "$id" >/dev/null 2>&1 || { ok=0; break; }
        crictl rmi "$id" >/dev/null 2>&1 && { ok=0; break; }
        sleep 5
    done
    if [ "$ok" -ne 0 ]; then
        echo "KEYCLOAK_RMI_FAILED $id"
        crictl rmi "$id" 2>&1
        exit 1
    fi
done
echo "KEYCLOAK_IMAGE_REMOVED"
EOF
)
    for attempt in $(seq 1 "$NODE_DEBUG_ATTEMPTS"); do
        out=$(oc debug "$node" -n default -q -- chroot /host /bin/sh -c "$remote_cmd" sh "$KEYCLOAK_IMAGE_NAME" 2>&1) || true
        if echo "$out" | grep -q "KEYCLOAK_RMI_FAILED"; then
            echo "$out" | sed "s|^|[${node#node/}] |"
            return 1
        fi
        if echo "$out" | grep -q -e "KEYCLOAK_IMAGE_REMOVED" -e "KEYCLOAK_IMAGE_ABSENT"; then
            echo "$out" | grep -e "KEYCLOAK_IMAGE_REMOVED" -e "KEYCLOAK_IMAGE_ABSENT" | sed "s|^|[${node#node/}] |"
            return 0
        fi
        echo "[${node#node/}] attempt ${attempt}/${NODE_DEBUG_ATTEMPTS}: debug pod did not complete: $(echo "$out" | tail -n 1)"
        [ "$attempt" -lt "$NODE_DEBUG_ATTEMPTS" ] && sleep 10
    done
    return 2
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
    local names=() name count=0
    for node in $nodes; do
        name="${node#node/}"
        names+=("$name")
        (
            rc=0
            remove_image_on_node "$node" > "$tmpdir/${name}.log" 2>&1 || rc=$?
            echo "$rc" > "$tmpdir/${name}.rc"
        ) &
        count=$((count + 1))
        if [ $((count % NODE_PARALLELISM)) -eq 0 ]; then
            wait
        fi
    done
    wait

    local failed=0 rc
    for name in "${names[@]}"; do
        cat "$tmpdir/${name}.log"
        rc=$(cat "$tmpdir/${name}.rc" 2>/dev/null || echo 1)
        case "$rc" in
            0) ;;
            2)
                log_warning "Could not check the image cache of ${name}: debug helper pod did not start"
                UNVERIFIED_NODES="${UNVERIFIED_NODES} ${name}"
                ;;
            *)
                log_error "Failed to remove Keycloak image on ${name}"
                failed=1
                ;;
        esac
    done
    rm -rf "$tmpdir"

    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
    if [ -z "$UNVERIFIED_NODES" ]; then
        log_info "Keycloak image removed from all node caches"
    fi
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
