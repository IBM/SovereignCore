# MongoDB Sovereign Compliance: Concert setup

This folder loads the MongoDB compliance content into IBM Concert and produces the workflow file that you import into the Concert UI.

Run `concert_mongodb_setup.sh` once per imported cluster. It creates the shared catalog, mapping, and component definitions, creates a profile for the cluster, and writes `ISCF_MONGODB_Control_Workflow.json`.

## What the script creates

| Step | Item | Source |
|---|---|---|
| 1 | Catalog `MongoDB Catalog`  | `mongodb-catalog.json` |
| 2 | Catalog mapping (MongoDB to ISCF) | `mongodb-iscf-mapping.json` |
| 3 | Component definition `MongoDB Software` | `component-software-mongodb.json` |
| 4 | Component definition `MongoDB Validation` | `component-validation-mongodb.json` |
| 5 | Profile (linked to the cluster's application) | created by the script |
| 6 | Workflow file `ISCF_MONGODB_Control_Workflow.json` | generated from the template |

Steps 1 to 4 are shared across clusters. The script skips them if they already exist. Step 5 is per cluster.

## Requirements

- `bash`, `curl`, `jq`, `python3`
- `oc` (optional). Used to find the Concert URL and the MongoDB VM namespace when they are not set.
- Network access to the Concert route.
- A Concert API key with rights to create catalogs, upload files, and create profiles in that Concert instance.
- The target cluster must already be imported into Concert. The profile is linked to an application named `production_*`.

## Files

Keep these files together in `concert-files/`, and keep the script and template in this folder:

| File | Used for |
|---|---|
| `concert-files/mongodb-catalog.json` | Step 1 |
| `concert-files/mongodb-iscf-mapping.json` | Step 2 |
| `concert-files/component-software-mongodb.json` | Step 3, and the software UUID |
| `concert-files/component-validation-mongodb.json` | Step 4, and the validation UUID |
| `ISCF_MONGODB_Control_Workflow.template.json` | Template for step 6 (in this folder) |

## Inputs

### Required

| Input | How it is given | Notes |
|---|---|---|
| Concert URL | `CONCERT_URL`, or read from `oc get route concert -n concert`, or typed at the prompt | Example: `https://concert-concert.apps.<cluster>.<domain>` |
| Concert API key | `CONCERT_API_KEY`, or typed at the hidden prompt | Not stored. Do not paste it into chat or files. |

The script stops if the Concert URL or API key is missing.

### Optional (defaults)

| Variable | Default | Meaning |
|---|---|---|
| `FILES_DIR` | folder of the script | Folder that holds the four JSON files. 
| `CONCERT_INSTANCE_ID` | `0000-0000-0000-0000` | Concert instance ID |
| `CATALOG_FILE` | `mongodb-catalog.json` | Catalog file name |
| `MAPPING_FILE` | `mongodb-iscf-mapping.json` | Mapping file name |
| `SOFTWARE_FILE` | `component-software-mongodb.json` | Software component file name |
| `VALIDATION_FILE` | `component-validation-mongodb.json` | Validation component file name |
| `CATALOG_NAME` | `MongoDB Catalog` | Must match the title inside the catalog file |
| `APP_PREFIX` | `production_` | Prefix of the application the profile is linked to |
| `TENANT_NAMESPACE` | discovered | Namespace of the MongoDB VMs. See below. |
| `PROFILE_TITLE` | `MongoDB Sovereign Profile` | Letters, digits, space, `-`, `_`, `.`; max 128 characters |
| `PROFILE_DESCRIPTION` | `MongoDB sovereign compliance profile` | Same character rules as the title |
| `PROFILE_VERSION` | `1.0.0` | Profile version |
| `UPLOAD_RETRIES` | `6` | Attempts per component upload |
| `UPLOAD_WAIT` | `10` | Seconds between upload attempts |
| `ENVIRONMENT` | empty | Environment name written into the generated workflow. Set it to the target environment, for example `production_<cluster>`. |

### Chosen during the run

| Prompt | When | What to enter |
|---|---|---|
| Pick the MongoDB deployment | more than one MongoDB deployment exists on the control plane | The number corresponding to the tenant namespace, instance, and cluster |
| Pick the application | more than one `production_*` application exists in Concert | The number of the application for this cluster |

## Tenant namespace & instance discovery

The MongoDB VMs run in the tenant namespace, which is the tenant ID. When run on the **x86 control plane (Hub cluster)**, the script automatically queries **BYOP Service Broker Requests** (`oc get byoprequests.byop.cloud.ibm.com -A`):

- If **1 deployment** is found, it is automatically selected.
- If **multiple deployments** exist across spoke clusters, the script presents an interactive numbered picker.
- If none are found, the script prompts for the Tenant ID / Namespace.

To skip auto-discovery, export the variable beforehand:

```bash
export TENANT_NAMESPACE=<namespace>
```

## Run

From a machine with the requirements above:

```bash
cd Automation

export CONCERT_URL=https://concert-concert.apps.<cluster>.<domain>
FILES_DIR=./concert-files \
PROFILE_TITLE="MongoDB Sovereign Profile" \
ENVIRONMENT=production_<cluster> \
./concert_mongodb_setup.sh
```

The script asks for the API key if `CONCERT_API_KEY` is not set. Every line of the final check should read `[ok]`.

For each additional cluster, change `PROFILE_TITLE` so it is unique, for example `MongoDB Sovereign Profile - Cluster 2`. The script reuses an existing profile with the same title.

## Output

- `ISCF_MONGODB_Control_Workflow.json` is written in this folder.
- The file has the component UUIDs from the definition files, the `mongodb_namespace` set to the tenant namespace, and the `profile_name` and `environment` set from the run.

Import this file into Concert (**Workflows** > **IBM_Sovereign_Controls_Framework_Automation** > **Import**). Do not import the template.

## Set in the UI after import

The generated file does not contain these values. Check them in the UI before running the workflow:

- Cluster host and authentication references (`cluster_host`, `cluster_auth`, `ansible_auth`, `bearer_token`). These point to the template's cluster.
- The instance name and ID (`mongodb_instance_name`, `mongodb_instance_id`).
- The secret references, such as `compliance-center-system/..._bearer_...`. These must exist in Concert. The file holds references, not token values.


