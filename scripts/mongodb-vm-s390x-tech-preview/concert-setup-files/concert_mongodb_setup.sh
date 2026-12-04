#!/usr/bin/env bash
#
# concert_mongodb_setup.sh
#
# Loads the MongoDB sovereign-compliance content into IBM Concert, end to end:
#   1. Catalog                   (MongoDB Catalog)
#   2. Catalog mapping           (MongoDB -> ISCF control mapping)
#   3. Software component file   (compliance_component_definition)
#   4. Validation component file (compliance_component_definition)
#   5. Compliance profile        (linked to an application release)
# and then checks that everything is present in Concert.
#
# Requirements: bash, curl, jq, python3
#
# Authentication is by Concert API key. Username/password login is no longer
# supported by Concert (the login endpoint returns HTTP 410), so the script ASKS
# for an API key when it runs (input is hidden). Create one in the Concert UI.
# To run without a prompt: export CONCERT_API_KEY=<key>
# Nothing is stored in the script.
# The Concert URL is taken from the standard OpenShift route
# (oc get route concert -n concert), so run it where you are logged in with `oc`.
# If oc is not available, export CONCERT_URL or the script will ask for it.
#
# Optional environment variables (defaults in brackets):
#   CONCERT_INSTANCE_ID  [0000-0000-0000-0000]
#   FILES_DIR            folder holding the four JSON files [folder of this script]
#   CATALOG_FILE         [mongodb-catalog.json]
#   MAPPING_FILE         [mongodb-iscf-mapping.json]
#   SOFTWARE_FILE        [component-software-mongodb.json]
#   VALIDATION_FILE      [component-validation-mongodb.json]
#   CATALOG_NAME         [MongoDB Catalog]  must match the title inside the catalog file
#   APP_PREFIX           [production_]  the profile is linked to the application whose name starts
#                                       with this (created when the cluster is imported)
#   TENANT_NAMESPACE     [discovered] namespace of the MongoDB VMs (the tenant ID). Discovered
#                                       from BYOP service requests (byoprequests.byop.cloud.ibm.com).
#   MONGODB_INSTANCE_NAME [discovered] instance name (e.g. s390x-mongovm, vault-mongovm)
#   PROFILE_TITLE        [MongoDB Sovereign Profile]  letters, digits, space - _ . only, max 128
#   PROFILE_DESCRIPTION  [MongoDB sovereign compliance profile]
#   PROFILE_VERSION      [1.0.0]
#   UPLOAD_RETRIES       [6]   attempts per component upload
#   UPLOAD_WAIT          [10]  seconds between attempts
#
# Usage:
#   ./concert_mongodb_setup.sh
#
# Safe to re-run: an existing catalog, mapping or profile is detected and skipped.

set -uo pipefail

# ---------- settings ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IID="${CONCERT_INSTANCE_ID:-0000-0000-0000-0000}"
FILES_DIR="${FILES_DIR:-$SCRIPT_DIR}"
CATALOG_FILE="${CATALOG_FILE:-mongodb-catalog.json}"
MAPPING_FILE="${MAPPING_FILE:-mongodb-iscf-mapping.json}"
SOFTWARE_FILE="${SOFTWARE_FILE:-component-software-mongodb.json}"
VALIDATION_FILE="${VALIDATION_FILE:-component-validation-mongodb.json}"
CATALOG_NAME="${CATALOG_NAME:-MongoDB Catalog}"
APP_PREFIX="${APP_PREFIX:-production_}"
PROFILE_TITLE="${PROFILE_TITLE:-MongoDB Sovereign Profile}"
ENVIRONMENT="${ENVIRONMENT:-}"
PROFILE_DESCRIPTION="${PROFILE_DESCRIPTION:-MongoDB sovereign compliance profile}"
PROFILE_VERSION="${PROFILE_VERSION:-1.0.0}"
UPLOAD_RETRIES="${UPLOAD_RETRIES:-6}"
UPLOAD_WAIT="${UPLOAD_WAIT:-10}"

log()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '    [ok]   %s\n' "$*"; }
skip() { printf '    [skip] %s\n' "$*"; }
die()  { printf '\n[FAILED] %s\n' "$*" >&2; exit 1; }

# ---------- pre-checks ----------
for tool in curl jq python3; do
  command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but not installed"
done

for f in "$CATALOG_FILE" "$MAPPING_FILE" "$SOFTWARE_FILE" "$VALIDATION_FILE"; do
  [ -f "$FILES_DIR/$f" ] || die "file not found: $FILES_DIR/$f"
  jq -e . "$FILES_DIR/$f" >/dev/null 2>&1 || die "not valid JSON: $FILES_DIR/$f"
done

if ! printf '%s' "$PROFILE_TITLE" | grep -Eq '^[a-zA-Z0-9 _.-]+$' \
   || ! printf '%s' "$PROFILE_DESCRIPTION" | grep -Eq '^[a-zA-Z0-9 _.-]+$' \
   || [ "${#PROFILE_TITLE}" -gt 128 ] || [ "${#PROFILE_DESCRIPTION}" -gt 128 ]; then
  die "profile title/description: only letters, digits, space, - _ . allowed, max 128 chars"
fi

# ---------- Concert URL (standard route: "concert" in namespace "concert") ----------
H="${CONCERT_URL:-}"
if [ -z "$H" ] && command -v oc >/dev/null 2>&1; then
  ROUTE_HOST=$(oc get route concert -n concert -o jsonpath='{.spec.host}' 2>/dev/null)
  [ -n "$ROUTE_HOST" ] && H="https://$ROUTE_HOST"
fi
if [ -z "$H" ]; then
  read -r -p "Concert URL (e.g. https://concert-concert.apps.<cluster>.<domain>): " H
fi
H="${H%/}"
[ -n "$H" ] || die "Concert URL is required"

# ---------- ask for the API key ----------
if [ -z "${CONCERT_API_KEY:-}" ]; then
  read -r -s -p "Concert API key: " CONCERT_API_KEY; echo
fi
[ -n "$CONCERT_API_KEY" ] || die "an API key is required (create one in the Concert UI)"

cd "$FILES_DIR" || die "cannot cd to $FILES_DIR"

# ---------- tenant namespace & instance discovery ----------
# Discovers deployed MongoDB VM instances and tenant namespaces (tenant IDs)
# from BYOP service requests (byoprequests.byop.cloud.ibm.com).
# Set TENANT_NAMESPACE to skip discovery.

INSTANCE_NAME="${MONGODB_INSTANCE_NAME:-}"
INSTANCE_ID="${MONGODB_INSTANCE_ID:-}"
CLUSTER_TARGET="${CLUSTER_TARGET:-}"

if [ -z "${TENANT_NAMESPACE:-}" ]; then
  log "Discovering deployed MongoDB instances and tenant namespaces from BYOP service requests..."
  
  DISCOVERY_JSON=""
  if command -v oc >/dev/null 2>&1; then
    DISCOVERY_JSON=$(python3 - <<'PYEOF' 2>/dev/null || true
import json, subprocess

def run_cmd(cmd):
    try:
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=8)
        if res.returncode == 0:
            return res.stdout
    except Exception:
        pass
    return ""

results = []
seen = set()

# Query BYOP Request CRDs on Control Plane
byop_out = run_cmd(["oc", "get", "byoprequests.byop.cloud.ibm.com", "-A", "-o", "json"])
if not byop_out:
    byop_out = run_cmd(["oc", "get", "byoprequests", "-A", "-o", "json"])

if byop_out:
    try:
        data = json.loads(byop_out)
        for item in data.get("items", []):
            meta = item.get("metadata", {})
            spec = item.get("spec", {})
            overrides = spec.get("overrides", {}) or {}
            prod = spec.get("productId", "") or overrides.get("productId", "")
            name = meta.get("name", "")
            
            if "mongo" not in prod.lower() and "mongo" not in name.lower():
                continue
                
            ns = spec.get("tenantId") or spec.get("namespace") or overrides.get("tenantId") or overrides.get("namespaceOverride")
            inst_id = overrides.get("instanceId", name)
            inst_name = overrides.get("instanceName", inst_id)
            cluster = spec.get("clusterTarget") or overrides.get("clusterTarget", "")
            
            key = (ns, inst_name, cluster)
            if ns and key not in seen:
                seen.add(key)
                results.append({
                    "namespace": ns,
                    "instance_name": inst_name,
                    "instance_id": inst_id,
                    "cluster": cluster,
                    "app_name": f"byoprequest/{name}"
                })
    except Exception:
        pass

print(json.dumps(results))
PYEOF
)
  fi

  NDEPS=$(echo "$DISCOVERY_JSON" | jq 'length' 2>/dev/null || echo 0)

  if [ "$NDEPS" -eq 1 ]; then
    TENANT_NAMESPACE=$(echo "$DISCOVERY_JSON" | jq -r '.[0].namespace')
    [ -z "$INSTANCE_NAME" ] && INSTANCE_NAME=$(echo "$DISCOVERY_JSON" | jq -r '.[0].instance_name // empty')
    [ -z "$INSTANCE_ID" ] && INSTANCE_ID=$(echo "$DISCOVERY_JSON" | jq -r '.[0].instance_id // empty')
    [ -z "$CLUSTER_TARGET" ] && CLUSTER_TARGET=$(echo "$DISCOVERY_JSON" | jq -r '.[0].cluster // empty')
    ok "discovered MongoDB deployment: tenant '$TENANT_NAMESPACE', instance '$INSTANCE_NAME' on cluster '$CLUSTER_TARGET'"
  elif [ "$NDEPS" -gt 1 ]; then
    echo "    Several MongoDB VM deployments found on the control plane:"
    echo "$DISCOVERY_JSON" | jq -r 'to_entries[] | "      \(.key + 1)) Tenant: \(.value.namespace) | Instance: \(.value.instance_name) | Cluster: \(.value.cluster) (\(.value.app_name))"'
    read -r -p "    Pick the MongoDB deployment to use [1-$NDEPS]: " DCHOICE
    if [[ "$DCHOICE" =~ ^[0-9]+$ ]] && [ "$DCHOICE" -ge 1 ] && [ "$DCHOICE" -le "$NDEPS" ]; then
      IDX=$((DCHOICE - 1))
      TENANT_NAMESPACE=$(echo "$DISCOVERY_JSON" | jq -r ".[$IDX].namespace")
      [ -z "$INSTANCE_NAME" ] && INSTANCE_NAME=$(echo "$DISCOVERY_JSON" | jq -r ".[$IDX].instance_name // empty")
      [ -z "$INSTANCE_ID" ] && INSTANCE_ID=$(echo "$DISCOVERY_JSON" | jq -r ".[$IDX].instance_id // empty")
      [ -z "$CLUSTER_TARGET" ] && CLUSTER_TARGET=$(echo "$DISCOVERY_JSON" | jq -r ".[$IDX].cluster // empty")
      ok "selected deployment: tenant '$TENANT_NAMESPACE', instance '$INSTANCE_NAME' on cluster '$CLUSTER_TARGET'"
    else
      die "invalid choice '$DCHOICE'"
    fi
  else
    printf '    Could not auto-discover MongoDB VM deployment via oc.\n'
    read -r -p "    Enter the Tenant ID / Namespace for the MongoDB VMs: " TENANT_NAMESPACE
    [ -n "$TENANT_NAMESPACE" ] || die "tenant namespace cannot be empty"
  fi
fi

echo "Tenant namespace (MongoDB VMs): $TENANT_NAMESPACE"
[ -n "$INSTANCE_NAME" ] && echo "MongoDB instance name:         $INSTANCE_NAME"
[ -n "$CLUSTER_TARGET" ] && echo "Target spoke cluster:          $CLUSTER_TARGET"


# ---------- helpers ----------
fetch_catalogs() {   # prints the catalog list as a JSON array
  curl -sk "$H/concert/compliance/api/v1/fetch_all_catalogs" "${AUTH[@]}" \
    | jq -c 'if type=="array" then . else (.data // []) end' 2>/dev/null
}

catalog_field() {    # $1 = jq expression applied to the matching catalog
  fetch_catalogs | jq -r --arg t "$CATALOG_NAME" \
    "[.[] | select(.title==\$t)][0] | $1 // empty" 2>/dev/null
}

http_call() {        # runs curl, sets HTTP_CODE and BODY
  local out
  out=$(curl -sk -w '\n%{http_code}' "$@") || { HTTP_CODE=000; BODY="curl failed"; return; }
  HTTP_CODE=$(printf '%s' "$out" | tail -n1)
  BODY=$(printf '%s' "$out" | sed '$d')
}

is_2xx() { [[ "$1" =~ ^2[0-9][0-9]$ ]]; }

mapping_present() {
  curl -sk "$H/concert/compliance/api/v1/fetch_all_mapped_catalogs" "${AUTH[@]}" | grep -qF "$CATALOG_NAME"
}

find_profile_uuid() {
  curl -sk -G "$H/concert/compliance/api/v1/profiles" "${AUTH[@]}" \
    --data-urlencode "fetch_all=true" --data-urlencode "search=$PROFILE_TITLE" \
    | jq -r --arg t "$PROFILE_TITLE" \
        '[.. | objects | select(.title? == $t and has("uuid"))][0].uuid // empty' 2>/dev/null
}

# ---------- 0. authenticate ----------
KEY="$CONCERT_API_KEY"
unset CONCERT_API_KEY
AUTH=(-H "Authorization: C_API_KEY $KEY" -H "InstanceId: $IID")
log "Checking the API key against $H"
KEY_CODE=$(curl -sk -o /dev/null -w '%{http_code}' \
  "$H/concert/compliance/api/v1/catalogs?page_number=1&page_size=1" "${AUTH[@]}")
[ "$KEY_CODE" = "200" ] || die "API key rejected (HTTP $KEY_CODE) - check the key and the URL"
ok "API key accepted"

# ---------- 1. catalog ----------
log "1/5 Catalog: $CATALOG_NAME"
CID=$(catalog_field '.uuid')
if [ -n "$CID" ]; then
  skip "catalog already exists (uuid $CID)"
else
  http_call -X POST "$H/concert/compliance/api/v1/catalogs" "${AUTH[@]}" \
    -H 'Content-Type: application/json' -d @"$CATALOG_FILE"
  is_2xx "$HTTP_CODE" || die "catalog upload failed (HTTP $HTTP_CODE): $BODY"
  CID=$(catalog_field '.uuid')
  [ -n "$CID" ] || die "catalog uploaded but '$CATALOG_NAME' not found afterwards - does CATALOG_NAME match the title in $CATALOG_FILE?"
  ok "catalog created (uuid $CID)"
fi
ok "catalog has $(catalog_field '.controls | length') controls"

# ---------- 2. mapping ----------
log "2/5 Catalog mapping: $MAPPING_FILE"
if mapping_present; then
  skip "a mapping for '$CATALOG_NAME' already exists"
else
  http_call -X POST "$H/concert/ingestion/api/v1/upload_files" "${AUTH[@]}" \
    -F data_type=compliance_catalog_mapping -F "filename=@$MAPPING_FILE"
  is_2xx "$HTTP_CODE" || die "mapping upload failed (HTTP $HTTP_CODE): $BODY"
  ok "mapping uploaded (HTTP $HTTP_CODE)"
fi

# ---------- 3 + 4. component definitions (software first, then validation) ----------
META=$(jq -nc --arg n "$CATALOG_NAME" --arg id "$CID" '{catalog_name:$n,catalog_id:$id}')

upload_component() {   # $1 = file, $2 = label
  local attempt=1
  while :; do
    http_call -X POST "$H/concert/ingestion/api/v1/upload_files" "${AUTH[@]}" \
      -F data_type=compliance_component_definition -F "metadata=$META" -F "filename=@$1"
    if is_2xx "$HTTP_CODE" && ! printf '%s' "$BODY" | grep -q 'ERR_'; then
      ok "$2 uploaded (HTTP $HTTP_CODE)"
      return 0
    fi
    [ "$attempt" -lt "$UPLOAD_RETRIES" ] \
      || die "$2 upload failed after $attempt attempts (HTTP $HTTP_CODE): $BODY"
    printf '    [retry] %s not accepted (HTTP %s) - waiting %ss (%s/%s)\n' \
      "$2" "$HTTP_CODE" "$UPLOAD_WAIT" "$attempt" "$UPLOAD_RETRIES"
    sleep "$UPLOAD_WAIT"
    attempt=$((attempt + 1))
  done
}

log "3/5 Software component definition: $SOFTWARE_FILE"
upload_component "$SOFTWARE_FILE" "software component"

log "4/5 Validation component definition: $VALIDATION_FILE"
# The validation file refers to the software component, so it must be uploaded second.
upload_component "$VALIDATION_FILE" "validation component"

# ---------- 5. profile ----------
log "5/5 Profile: $PROFILE_TITLE"
PID=$(find_profile_uuid)
if [ -n "$PID" ]; then
  skip "profile already exists (uuid $PID)"
else
  # Importing a cluster creates an application named "<APP_PREFIX>..." (default "production_...").
  APPS=$(curl -sk "$H/concert/core/api/v2/applications" "${AUTH[@]}" \
    | jq -r --arg p "$APP_PREFIX" '
        [.. | objects | select((.name? | type) == "string" and (.name | startswith($p)) and has("id"))]
        | unique_by(.id) | .[] | "\(.id)\t\(.name)"' 2>/dev/null)
  NAPPS=$(printf '%s\n' "$APPS" | grep -c .)
  [ "$NAPPS" -gt 0 ] || die "no application named '${APP_PREFIX}*' found in Concert - import the cluster first, or set APP_PREFIX"

  if [ "$NAPPS" -eq 1 ]; then
    APP=$(printf '%s' "$APPS" | cut -f1); APP_NAME=$(printf '%s' "$APPS" | cut -f2)
  else
    echo "    Several applications match '${APP_PREFIX}*':"
    printf '%s\n' "$APPS" | awk -F'\t' '{printf "      %d) %s\n", NR, $2}'
    read -r -p "    Pick the application to link the profile to [1-$NAPPS]: " CHOICE
    [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "$NAPPS" ] || die "invalid choice '$CHOICE'"
    LINE=$(printf '%s\n' "$APPS" | sed -n "${CHOICE}p")
    APP=$(printf '%s' "$LINE" | cut -f1); APP_NAME=$(printf '%s' "$LINE" | cut -f2)
  fi
  ok "using application '$APP_NAME' ($APP)"

  REL=$(curl -sk "$H/concert/core/api/v2/applications/$APP/versions" "${AUTH[@]}" \
    | jq -r '[.. | objects | (.application_release_id // .id)? | select(type=="string")][0] // empty' 2>/dev/null)
  [ -n "$REL" ] || die "no release/version found for application '$APP_NAME'"

  CTRLS=$(catalog_field '[.controls[].uuid]')
  [ -n "$CTRLS" ] && [ "$(printf '%s' "$CTRLS" | jq 'length')" -gt 0 ] \
    || die "catalog '$CATALOG_NAME' has no controls to put in the profile"

  PID=$(python3 -c 'import uuid;print(uuid.uuid4())')
  PROFILE_JSON=$(jq -nc --arg id "$PID" --arg cid "$CID" --arg rel "$REL" \
      --arg t "$PROFILE_TITLE" --arg d "$PROFILE_DESCRIPTION" --arg v "$PROFILE_VERSION" \
      --argjson c "$CTRLS" '{
        uuid:$id, title:$t, description:$d, version:$v, allow_manual_assessment:true,
        controls:[{catalog_id:$cid, control_ids:$c}],
        application_releases_ids:[$rel]}')
  http_call -X POST "$H/concert/compliance/api/v1/profiles" "${AUTH[@]}" \
    -H 'Content-Type: application/json' -d "$PROFILE_JSON"
  is_2xx "$HTTP_CODE" || die "profile creation failed (HTTP $HTTP_CODE): $BODY"
  ok "profile created (uuid $PID), linked to application '$APP_NAME'"
fi

# ---------- verification ----------
log "Verifying what is now in Concert"
FAIL=0
present() { printf '    [ok]      %s\n' "$1"; }
missing() { printf '    [MISSING] %s\n' "$1"; FAIL=1; }

if [ -n "$(catalog_field '.uuid')" ]; then present "catalog '$CATALOG_NAME'"; else missing "catalog '$CATALOG_NAME'"; fi
if mapping_present; then present "catalog mapping"; else missing "catalog mapping"; fi
if [ -n "$(find_profile_uuid)" ]; then present "profile '$PROFILE_TITLE'"; else missing "profile '$PROFILE_TITLE'"; fi
present "software and validation components (accepted by the upload API)"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "Done. Catalog, mapping, both component definitions and the profile are in Concert."
  echo "Check them in the UI: $H  ->  Compliance"
else
  die "some items are missing - see above"
fi

# ---------- 6. generate the workflow for the UI ----------
# Reads the component UUIDs from the definition files that were just uploaded and
# writes ISCF_MONGODB_Control_Workflow.json with them, so the customer can import
# it into Concert without any manual UUID entry.
log "6/6 Generating the workflow file for the Concert UI"
WF_TEMPLATE="$SCRIPT_DIR/ISCF_MONGODB_Control_Workflow.template.json"
WF_OUT="$SCRIPT_DIR/ISCF_MONGODB_Control_Workflow.json"
[ -f "$WF_TEMPLATE" ] || die "workflow template not found: $WF_TEMPLATE"

SW_UUID=$(jq -r '."component-definition".components[0].uuid' "$FILES_DIR/$SOFTWARE_FILE")
VAL_UUID=$(jq -r '."component-definition".components[0].uuid' "$FILES_DIR/$VALIDATION_FILE")
[ -n "$SW_UUID" ] && [ "$SW_UUID" != null ] || die "no component uuid found in $SOFTWARE_FILE"
[ -n "$VAL_UUID" ] && [ "$VAL_UUID" != null ] || die "no component uuid found in $VALIDATION_FILE"

python3 - "$WF_TEMPLATE" "$WF_OUT" "$SW_UUID" "$VAL_UUID" "$TENANT_NAMESPACE" "$PROFILE_TITLE" "$ENVIRONMENT" "$INSTANCE_NAME" <<'PYEOF' || die "could not generate workflow file"
import json, sys
src, dst, sw, val, ns, profile, env = sys.argv[1:8]
inst_name = sys.argv[8] if len(sys.argv) > 8 else ""

raw = open(src).read().replace("__SOFTWARE_UUID__", sw).replace("__VALIDATION_UUID__", val)
if inst_name:
    raw = raw.replace("__MONGODB_INSTANCE_NAME__", inst_name)
wf = json.loads(raw)
inputs = {v["name"]: v for v in wf["variables"] if v.get("isInput")}
if "mongodb_namespace" in inputs:
    inputs["mongodb_namespace"]["value"] = json.dumps(ns)
if "profile_name" in inputs:
    inputs["profile_name"]["value"] = json.dumps(profile)
if "environment" in inputs:
    inputs["environment"]["value"] = json.dumps(env)
if inst_name and "mongodb_instance_name" in inputs:
    inputs["mongodb_instance_name"]["value"] = json.dumps(inst_name)
with open(dst, "w") as f:
    json.dump(wf, f, indent=2)
PYEOF
ok "workflow written: $WF_OUT"
ok "software component uuid:   $SW_UUID"
ok "validation component uuid: $VAL_UUID"
echo "    Import this file into Concert: Workflows -> Import"

