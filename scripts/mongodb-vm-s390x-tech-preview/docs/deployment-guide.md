# MongoDB EA VM on LinuxONE: Deployment guide

This guide gives the detailed steps for the [MongoDB EA VM on LinuxONE Tech Preview](../README.md).

## Contents

- [1. Prepare the platform](#1-prepare-the-platform)
   - [1.1 Install the Sovereign Core control plane](#11-install-the-sovereign-core-control-plane)
   - [1.2 Configure external storage](#12-configure-external-storage)
   - [1.3 Enable nested virtualization](#13-enable-nested-virtualization)
   - [1.4 Create the LinuxONE cluster](#14-create-the-linuxone-cluster)
   - [1.5 Install OpenShift Virtualization](#15-install-openshift-virtualization)
   - [1.6 Verify connectivity](#16-verify-connectivity)
- [2. Build and onboard the MongoDB VM catalog](#2-build-and-onboard-the-mongodb-vm-catalog)
   - [2.1 Build and push the hardened MongoDB VM image](#21-build-and-push-the-hardened-mongodb-vm-image)
   - [2.2 Package and push the Helm chart](#22-package-and-push-the-helm-chart)
   - [2.3 Set the chart and image locations in metadata.yaml](#23-set-the-chart-and-image-locations-in-metadatayaml)
   - [2.4 Mirror the images](#24-mirror-the-images)
   - [2.5 Onboard the catalog](#25-onboard-the-catalog)
- [3. Set up the LinuxONE tenant cluster](#3-set-up-the-linuxone-tenant-cluster)
   - [3.1 Create the tenant](#31-create-the-tenant)
   - [3.2 Prepare the LinuxONE cluster](#32-prepare-the-linuxone-cluster)
   - [3.3 Create the tenant storage pool and set the storage class](#33-create-the-tenant-storage-pool-and-set-the-storage-class)
- [4. Import the LinuxONE tenant cluster](#4-import-the-linuxone-tenant-cluster)
   - [4.1 Import the cluster](#41-import-the-cluster)
   - [4.2 Claim the cluster](#42-claim-the-cluster)
   - [4.3 Set up Vault](#43-set-up-vault)
   - [4.4 (Optional) Deliver the tenant storage class to the LinuxONE cluster](#44-optional-deliver-the-tenant-storage-class-to-the-linuxone-cluster)
   - [4.5 Make the service public](#45-make-the-service-public)
   - [4.6 Create the MetalLB address pool](#46-create-the-metallb-address-pool)
- [5. Deploy MongoDB](#5-deploy-mongodb)
- [6. Verify compliance](#6-verify-compliance)
   - [6.1 Load the compliance content (one time only)](#61-load-the-compliance-content-one-time-only)
   - [6.2 Run the assessment](#62-run-the-assessment)
   - [6.3 View the results](#63-view-the-results)

## 1. Prepare the platform

### 1.1 Install the Sovereign Core control plane

Install Sovereign Core on the x86_64 cluster. See [Installing IBM Sovereign Core](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=installing-sovereign-core) and [Planning and configuration](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=planning-configuration).

### 1.2 Configure external storage

Set up Red Hat Ceph Storage as external storage for the control plane and the LinuxONE cluster. See [External Ceph storage for tenant clusters](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=overview-external-ceph-storage-tenant-clusters), then follow [Planning storage](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-planning-storage), [Configuring storage](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-configuring-storage), and [Verify storage configuration](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-verify-storage-configuration).

### 1.3 Enable nested virtualization

Enable nested virtualization so that OpenShift Virtualization can run VMs on the LinuxONE cluster. See [Creating a nested virtual machine on IBM Z](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/configuring_and_managing_virtualization/creating-nested-virtual-machines_configuring-and-managing-virtualization#creating-a-nested-virtual-machine-on-ibm-z_creating-nested-virtual-machines).

### 1.4 Create the LinuxONE cluster

Create an OpenShift cluster on the LinuxONE LPAR. See [Installing a cluster in an LPAR on IBM Z and IBM LinuxONE](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/installing_on_ibm_z_and_ibm_linuxone/user-provisioned-infrastructure#installing-ibm-z-lpar).

| Item | Requirement |
| --- | --- |
| LPAR | 8 IFLs |
| Control plane nodes | 3 nodes (4 vCPUs, 16 GB memory, 250 GB storage each) |
| Worker nodes | 3 or more nodes (12 vCPUs, 32 GB memory, 250 GB storage each) |
| OpenShift version | Same major and minor version as the x86_64 control plane |
| Network | Control plane and LinuxONE cluster on the same network |

### 1.5 Install OpenShift Virtualization

In the OpenShift web console of the LinuxONE cluster:

1. Go to **Operators > OperatorHub**, search for **OpenShift Virtualization**, and select the Red Hat operator.
2. Click **Install**. Select the `stable` channel and the `openshift-cnv` namespace, then click **Install**.
3. Go to **Operators > Installed Operators** and wait until the operator status is **Succeeded**.
4. Open the operator, go to the **HyperConverged** tab, and click **Create HyperConverged**. Accept the defaults.
5. Wait until the HyperConverged resource shows **Phase: Deployed**.

Verify:

```bash
oc get hyperconverged -n openshift-cnv kubevirt-hyperconverged
oc get pods -n openshift-cnv
```

Also install the MetalLB Operator in the `metallb-system` namespace.

### 1.6 Verify connectivity

Before you import the cluster, check DNS and network reachability in both directions. The x86_64 control plane must resolve and reach the LinuxONE cluster API, and the LinuxONE cluster must resolve the control plane host names.

## 2. Build and onboard the MongoDB VM catalog

### 2.1 Build and push the hardened MongoDB VM image

On an s390x builder host, use [`securedimage`](../securedimage) to build the security-hardened MongoDB VM image and push it to your Artifactory:

```bash
# 1. Go to the securedimage folder
cd scripts/mongodb-vm-s390x-tech-preview/securedimage

# 2. (Optional) Override defaults such as IMAGE_NAME, IMAGE_TAG, BASE_IMAGE, OUTPUT_DIR
cp config.env.example config.env
vi config.env

# 3. One-time host preparation (installs tools, pulls bootc-image-builder)
sudo make setup

# 4. Build the OCI image and convert it to qcow2
sudo make build

# 5. Log in to your Artifactory
sudo podman login <custom-artifactory-host>

# 6. Push (requires a completed build)
sudo make push REGISTRY=<custom-artifactory-host> REGISTRY_NAMESPACE=<namespace>
```

### 2.2 Package and push the Helm chart

The MongoDB VM Helm chart is in the [`chart`](../chart) folder of this repository. Package the chart and push it to your Artifactory. You need Helm 3.8 or later.

```bash
cd scripts/mongodb-vm-s390x-tech-preview

# 1. Package the chart (name and version come from chart/Chart.yaml)
rm -f chart/mongodb-vm-*.tgz
helm package chart --destination chart

# 2. Set the registry details
export REGISTRY=<custom-artifactory-host>
export NAMESPACE=<org>/<path>
export REGISTRY_USERNAME=<username>
export REGISTRY_PASSWORD=<password-or-token>
export CHART_VERSION=<chart-version>   # version in chart/Chart.yaml

# 3. Log in
echo "$REGISTRY_PASSWORD" | helm registry login "$REGISTRY" \
  --username "$REGISTRY_USERNAME" --password-stdin

# 4. Push (Helm appends the chart name: oci://$REGISTRY/$NAMESPACE/mongodb-vm:$CHART_VERSION)
#    Any OCI-compliant registry works; REGISTRY and NAMESPACE are placeholders.
helm push chart/mongodb-vm-$CHART_VERSION.tgz "oci://$REGISTRY/$NAMESPACE"

# 5. Verify
helm show chart "oci://$REGISTRY/$NAMESPACE/mongodb-vm" --version $CHART_VERSION
```

If the registry uses a self-signed certificate, add `--ca-file` to the `helm registry login` and `helm push` commands.

### 2.3 Set the chart and image locations in metadata.yaml

The catalog entry for the service is in `components/software/open-source/mongodb-s390x` in the [sovereign-core-catalog](https://github.com/IBM/sovereign-core-catalog) repository. The chart itself is not stored there; the entry refers to the chart that you pushed in 2.2.

In `components/software/open-source/mongodb-s390x/catalog/metadata.yaml`, set:

- `sourceRepo`: the registry location of the chart that you pushed (for example, `oci://$REGISTRY/$NAMESPACE/mongodb-vm`)
- `sourceVersion`: the chart version (`version` in `chart/Chart.yaml`)
- `images[].source`: the location of the MongoDB ContainerDisk image that you pushed in 2.1

Leave `images[].destination` as it is. It is the reference path under which the image is mirrored into the internal Quay registry (`<internal-quay>/sovcloud/<destination>`) when the service is onboarded.

```yaml
sourceType: helm-registry
sourceRepo: oci://<custom-artifactory>/<org>/<path>/mongodb-vm
sourceVersion: "<chart-version>"
name: mongodbvm
images:
  - source: "<custom-artifactory>/<org>/<path>/mongodb-ea-bootc-containerdisk:8.0-s390x"
    destination: "<internal-quay>/mongodb-ea-bootc/mongodb-ea-bootc-containerdisk:8.0-s390x"
```

### 2.4 Mirror the images

On the landing zone, run [`mirror-chart-images.sh`](../mirror-chart-images.sh) to mirror the images that the MongoDB VM chart uses to the internal Quay registry on the x86_64 control plane. By default, the script mirrors these images:

| Image | Tag |
| --- | --- |
| `registry.redhat.io/openshift4/ose-cli-rhel9` | `v4.20` |
| `registry.redhat.io/openshift-logging/fluentd-rhel9` | `v1.16.2-2` |
| `registry.redhat.io/ansible-automation-platform/ee-minimal-rhel9` | `2.18.9-3` |

### 2.5 Onboard the catalog

Download `import.sh` and `import.env.example` from the [scripts](https://github.com/IBM/sovereign-core-catalog/tree/main/scripts) folder of the sovereign-core-catalog repository. Log in to the control plane and follow [Adding a custom service from the public catalog](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=services-adding-custom-service-from-public-catalog). In `import.env`, set:

| Variable | Value for MongoDB |
| --- | --- |
| `EXT_CATALOG_REPO`, `EXT_CATALOG_BRANCH`, `EXT_CATALOG_PREFIX` | Catalog repository, branch, and subdirectory that contain the MongoDB VM service |
| `PRODUCT_SOURCE_KEY` | `username:password` for the Artifactory that hosts the Helm chart |
| `PRODUCT_REGISTRY_KEY` | `username:password` for pulling the MongoDB image from the Artifactory |
| `QUAY_USERNAME`, `QUAY_PASSWORD` | Internal Quay registry credentials |
| `SOVEREIGN_CORE_APIKEY` | Platform account owner API key. See [Generating API keys](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=started-generating-api-keys). |

The script fetches the chart and `schema.json`, mirrors the s390x ContainerDisk into the internal Quay registry, creates the `BYOPTemplate` in `byop-service-broker`, registers the service in the catalog with its Vault secrets, and sets up GitOps (`byop-gitops-ssh`) and ACM placement (`byop-image-mirror-placement`).

## 3. Set up the LinuxONE tenant cluster

### 3.1 Create the tenant

Create the tenant. See [Creating and managing tenant accounts](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=started-creating-managing-tenant-accounts). Then set up a Quay access token for the tenant owner. See [Setting up a container registry for tenants](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=started-setting-up-container-registry-tenants).

### 3.2 Prepare the LinuxONE cluster

On the x86_64 control plane, get the internal Quay username and route:

```bash
# Internal Quay username
export QUAY_USER=$(oc get secret -n registry-quay $(oc get secrets -n registry-quay -o jsonpath='{.items[?(@.metadata.annotations.quay-enterprise/user=="superuser")].metadata.name}') -o jsonpath='{.data.username}' | base64 -d)

# Internal Quay route
export QUAY_REGISTRY=$(oc get route registry-quay -n quay-enterprise -o jsonpath='{.spec.host}')

echo "$QUAY_USER $QUAY_REGISTRY"
```

On the LinuxONE bastion node, set `QUAY_USER` and `QUAY_REGISTRY` to the values printed above. The script runs against the LinuxONE cluster, so either log in to that cluster with `oc login`, or set `SPOKE_KUBECONFIG` to its kubeconfig file. Then run [`configure-tenant-cluster.sh`](../configure-tenant-cluster.sh):

```bash
# Either log in to the LinuxONE cluster
oc login <linuxone-api-url> -u <admin-user>
# or point the script at its kubeconfig
export SPOKE_KUBECONFIG=<path-to-linuxone-kubeconfig>

bash configure-tenant-cluster.sh --registry "$QUAY_REGISTRY" --user "$QUAY_USER" --password <QUAY_PASSWORD>
```

The script appends the Quay CA to `openshift-config/user-ca-bundle` (keeping the public Red Hat CAs) and merges the Quay credentials into `openshift-config/pull-secret`. It also creates a CDI-format `quay-pull-secret` and a `quay-ca-bundle` ConfigMap across tenant namespaces.

> [!NOTE]
> The script creates an ImageDigestMirrorSet (IDMS), which starts a MachineConfigPool rollout. The nodes restart one at a time. Monitor the rollout:
>
> ```bash
> oc get co
> oc get mcp
> ```
>
> The rollout is finished when every MCP shows `UPDATED=True`, `UPDATING=False`, and `DEGRADED=False`, and every cluster operator is `AVAILABLE=True` and not progressing or degraded.

### 3.3 Create the tenant storage pool and set the storage class

1. On the Ceph Storage administration node, download `setup-storage.sh` and check the prerequisites. See [Planning storage](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-planning-storage).
2. Create the block storage pool and quota for the tenant. See [Configuring block and object storage](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-configuring-storage).

   ```bash
   cd ~/storage-configs
   ./setup-storage.sh --tenant <tenant-id> --rbd-quota <size> --output-dir ~/odf-configs --mode native
   ```

   If the tenant also needs object storage, add `--rgw-user-quota <size>`.

3. Verify the configuration. See [Verify storage configuration](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-verify-storage-configuration).
4. On the system account home page, select the tenant account, click **Edit storage class**, and apply the configuration JSON file. See [Hand over the configuration files](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=clusters-hand-over-configuration-files).

## 4. Import the LinuxONE tenant cluster

### 4.1 Import the cluster

1. On the LinuxONE cluster, with the current context set to the cluster admin, export the kubeconfig:

   ```bash
   oc config view --raw > spoke-cluster-kubeconfig.yaml
   ```

   Verify that the exported kubeconfig uses the admin context:

   ```bash
   grep current-context spoke-cluster-kubeconfig.yaml
   ```

   The output must be `current-context: admin`. If it is not, switch to the admin context with `oc config use-context admin`, then export the kubeconfig again.

2. In the MSP UI, go to **Platform capabilities**. On the **Clusters** tile, click **Import clusters**.
3. **Upload & validate:** upload the kubeconfig file. Sovereign Core lists the detected cluster and its OpenShift version. Wait for **All versions supported**, then click **Next**.
4. **Configure:** check the cluster name and distribution. Under **Reserved for**, select **Open pool** or **Platform**. The cluster stays in the shared pool until a tenant claims it; ownership is assigned when the cluster is claimed.
5. Click **Review**, then **Import**. When the status changes to **Healthy**, click **Close**. The cluster appears on the **Unassigned** tile.

Verify. On the LinuxONE cluster, the klusterlet registration and work agent pods are running:

```bash
oc get all -n open-cluster-management-agent
```

On the x86_64 control plane, verify that the spoke cluster is listed under managed clusters:

```bash
oc get managedcluster <cluster-name>
```

### 4.2 Claim the cluster

1. On the **Add service offering to catalog** tile, click **Claim cluster**. The **Deploy instance** wizard for Cluster as a Service opens.
2. Enter a cluster name (for example, `linuxone-cluster`) and a description.
3. Turn on **Enable observability**.
4. Set **Platform account label** to **VM Service**. The cluster gets the label `vm.sovereign.cloud.ibm.com/virtualization-enabled=true`.
5. Select the OpenShift version.
6. On **Review & deploy**, check the values, then click **Deploy**. The cluster moves to the **Assigned** tile.

### 4.3 Set up Vault

Set up Vault on the LinuxONE cluster after you import the cluster. Vault issues the certificates for MongoDB TLS. TLS is disabled by default (`compliance.tls.enabled: false`). When TLS is enabled, MongoDB runs with `requireTLS`, using certificates issued by a Vault PKI on the LinuxONE cluster. Each VM fetches its certificate at first boot, before `mongod` starts, and a daily timer renews it when 7 or fewer days of validity remain.

> [!IMPORTANT]
> If TLS is disabled, the TLS compliance checks fail when you run the compliance assessment (section 6).

1. Pull the IBM Vault Self-Managed for Z and LinuxONE image from the IBM Entitled Registry (`cp.icr.io`). Log in with your IBM entitlement key:

   ```bash
   podman login cp.icr.io --username cp --password <entitlement-key>
   podman pull cp.icr.io/cp/ibm-self-managed-vault-on-z-and-linuxone/ibm-vault-for-z:<tag>
   ```

2. Install IBM Vault Self-Managed for Z and LinuxONE in its own namespace (default `vault`) on the LinuxONE cluster. See [Deploying Vault on Red Hat OpenShift Container Platform](https://www.ibm.com/docs/en/vault-z-linuxone/2.0.0?topic=deployment-deploying-vault-openshift-container-platform). You need your own Vault license.
3. Configure Vault to issue the MongoDB certificates:
   - a PKI mount (default `pki_int`) with a role for the MongoDB servers (default `mongodb-server`)
   - two AppRoles: a bootstrap AppRole for the first certificate and a renewal AppRole for the daily renewal
   - for each VM, in replica-set member order, a single-use wrapped secret ID for the bootstrap AppRole and a renewal secret ID. Mint the wrapped secret IDs for each deployment, with a wrapping TTL of 1 to 2 hours so that they are still valid when the VMs first boot.

   <!-- TODO: add the Vault commands for the PKI mount, role, AppRoles, and secret IDs once the setup is tested. -->

4. When you deploy MongoDB (section 5), add the TLS and Vault values to the JSON template:

   ```json
   "compliance.tls.enabled": true,
   "compliance.tls.externalHostname": "<hostname that clients use through the VIP>",
   "vault.address": "<Vault service address reachable from the VMs>",
   "vault.namespace": "vault",
   "vault.port": 8200,
   "vault.pkiMount": "pki_int",
   "vault.pkiRole": "mongodb-server",
   "vault.roleId": "<bootstrap AppRole role ID>",
   "vault.renewalRoleId": "<renewal AppRole role ID>",
   "vault.wrappedSecretIds": ["<VM 1>", "<VM 2>", "<VM 3>"],
   "vault.renewalSecretIds": ["<VM 1>", "<VM 2>", "<VM 3>"],
   "vault.caCert": "<PEM of the CA that signed the Vault HTTPS listener>"
   ```

   If TLS is enabled and any Vault value is missing, the chart stops the deployment rather than deploying without TLS.

Changing these values later does not update existing VMs. To rotate the Vault credentials, re-create the VMs.

### 4.4 (Optional) Deliver the tenant storage class to the LinuxONE cluster

Run this script once for each tenant that you create. On the x86_64 bastion node, logged in to the control plane, run [`deliver-tenant-storageclass.sh`](../deliver-tenant-storageclass.sh):

```bash
./deliver-tenant-storageclass.sh --tenant <account> --cluster <managedcluster>
```

- `<account>` is the account ID of the tenant whose storage class to deliver. To find it, open the tenant in the MSP UI: the account ID is the UUID at the end of the tenant account URL.
- `<managedcluster>` is the ManagedCluster name of the LinuxONE cluster (see `oc get managedcluster`).

Add `--wait` to wait until the policies are compliant, or `--dry-run` to preview the manifests.

Verify. On the LinuxONE cluster, the tenant's storage class `ceph-rbd-<tenant-id>` is listed:

```bash
oc get sc
```

### 4.5 Make the service public

In **Platform capabilities**, click **Manage service** for **MongoDB Enterprise Advanced (VM - s390x)**, set **Show service globally**, and click **Finish**. See [Adding a custom service](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=services-adding-custom-service).

### 4.6 Create the MetalLB address pool

On the LinuxONE cluster, save the following as `metallb-pool.yaml`, with an IP range reserved for MongoDB virtual IP addresses:

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: gori-metallb-ip-address-pool
  namespace: metallb-system
spec:
  addresses:
    - 10.x.x.50-10.x.x.60   # IP range allocated for MongoDB VIPs
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: gori-metallb-l2-adv
  namespace: metallb-system
spec:
  ipAddressPools:
    - gori-metallb-ip-address-pool
```

Apply it:

```bash
oc apply -f metallb-pool.yaml
```

## 5. Deploy MongoDB

1. Log in to the account UI of the tenant that you created (section 3.1). Create a workspace and give it a name, or open an existing workspace. See [Deploying a service instance](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=started-deploying-service-instance).
2. Open the **Catalog** tab. Under **Databases**, find **MongoDB EA on s390x VM** and click **Deploy**.
3. **JSON deploy:** fill in the template. The **Validation status** panel checks each field against the service schema.

   ```json
   {
     "clusterTarget": "<target cluster name>",
     "namespace": "<target namespace>",
     "instanceName": "<instance name>",
     "diskImage.sourceContainerDisk": "<ContainerDisk image path>",
     "diskImage.pullSecret": "quay-pull-secret",
     "diskImage.certConfigMap": "quay-ca-bundle",
     "diskImage.storageClassName": "ceph-rbd-<tenant-id>",
     "diskImage.diskSizeGi": <disk size>,
     "vm.cpuCores": <vCPUs per VM>,
     "vm.memoryGi": <memory per VM>,
     "mongodb.databaseName": "<database name>",
     "mongodb.databaseUser": "<database user>",
     "ha.enabled": <true or false>,
     "ha.replicaCount": <3 or more>,
     "ha.replicaSetName": "<replica set name>",
     "vip.enabled": <true or false>,
     "vip.lb_type": "<local or external>",
     "vip.metallbAddressPool": "<MetalLB IP address pool name>"
   }
   ```

4. On **Review & deploy**, check the values and deploy. The instance shows as **Provisioning**.
5. Open the instance. When **Instance status** shows **provisioned successfully**, the VMs are ready.

Verify. In the OpenShift console of the LinuxONE cluster, **Virtualization > VirtualMachines** shows the MongoDB VMs as **Running** (three VMs for an HA replica set of 3). From the CLI:

```bash
oc get vm,vmi -n <tenant-namespace> -o wide                              # VMs running and ready
oc get pvc -n <tenant-namespace>                                         # Ceph RBD PVCs bound
oc get svc -n <tenant-namespace> -l app.kubernetes.io/name=mongodb-vm    # MetalLB VIP assigned
```

## 6. Verify compliance

### 6.1 Load the compliance content (one time only)

[`concert_mongodb_setup.sh`](../concert-setup-files/concert_mongodb_setup.sh) uploads the MongoDB compliance catalog, the ISCF mapping, and the software and validation component definitions to Concert, and creates the profile.

The Concert application that the profile is linked to must already exist. Before you run the script, choose it as `APP_NAME` from the list of applications.

1. Put `concert_mongodb_setup.sh` and its four JSON files in one folder: `mongodb-catalog.json`, `mongodb-iscf-mapping.json`, `component-software-mongodb.json`, and `component-validation-mongodb.json`.
2. Log in to the control plane OpenShift cluster with `oc`, then run:

   ```bash
   ./concert_mongodb_setup.sh
   ```

3. Enter your Concert username and API key when prompted. The script finds the Concert URL itself.

Check the final summary. Under **Compliance > Catalogs**, the catalog shows 21 controls, its mapping, and the profile.

### 6.2 Run the assessment

The `mongodb_iscf_orchestrator` workflow runs the cluster-level and VM-level checks in one run.

1. In Concert, open **Workflows** and import the `mongodb_iscf_orchestrator` workflow into **Concert Dashboard > Workflows > Create Workflow > Shared > compliance-center-system > User > IBM_Sovereign_Controls_Framework_Automation**. Keep the orchestrator in the same folder as the control workflow folders.
2. Set the workflow inputs:

   <!-- TODO: verify these inputs against the new workflow before publishing. -->

   | Group | Inputs |
   | --- | --- |
   | Cluster access | `cluster_host`, `cluster_auth`, `bearer_token` |
   | Workload | `mongodb_instance_name`, `mongodb_instance_id` |

3. Run `mongodb_iscf_orchestrator`.

### 6.3 View the results

Open **Compliance > Postures**, then open the posture for the environment and profile. **Control summary** shows the score and trend, with each control's state, status, and evidence. **Assessment history** lists the runs. Failed controls appear under **Recommended actions**.
