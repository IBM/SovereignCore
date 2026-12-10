# MongoDB EA VM on LinuxONE Tech Preview

## 1. Overview

> [!IMPORTANT]
> This document applies to IBM Sovereign Core 1.3.1. Deploying MongoDB Enterprise Advanced (EA) virtual machines on IBM LinuxONE is a technology preview.

This tech preview adds a hardened MongoDB EA virtual machine (VM) BYOP Implementation to the IBM Sovereign Core catalog and runs the VMs on an IBM LinuxONE cluster. The Sovereign Core control plane stays on x86_64. This document gives the procedure in outline; the step-by-step commands are in the [Deployment guide](./docs/deployment-guide.md).

![Architecture: MongoDB EA VMs on LinuxONE with IBM Sovereign Core](./docs/images/mongodb-linuxone-architecture.svg)

The Sovereign Core control plane runs on x86_64. Tenants deploy MongoDB EA instances from the catalog, and the VMs run on an OpenShift cluster on IBM LinuxONE, separately for each tenant account.

### 1.1 Components

- **Sovereign Core control plane (x86_64):** runs the platform tenant (tenant 0), the catalog, and the MongoDB EA VM catalog entry. It mirrors images to its internal Quay registry and manages the LinuxONE cluster through Red Hat Advanced Cluster Management (ACM).
- **LinuxONE cluster (s390x):** an OpenShift cluster on a LinuxONE LPAR, with OpenShift Virtualization and MetalLB. When a MongoDB EA instance is deployed from the catalog, its VMs run on this cluster.
- **External Red Hat Ceph Storage:** provides the block storage for the control plane and for the MongoDB VM disks.
- **Tenants 1 to n:** deploy MongoDB EA instances from the catalog. The VMs run on the LinuxONE cluster separately for each tenant account, using that account's storage class.

### 1.2 What the LinuxONE cluster is used for

The LinuxONE cluster is is not a normal tenant cluster. It is imported into Sovereign Core, reserved for the platform tenant, and claimed with the **VM Service** label, which marks it as a cluster that can run virtual machines. When a tenant deploys MongoDB EA from the catalog, its VMs run on this LinuxOne cluster under that tenant account.

## 2. Requirements

| Item | Requirement |
| --- | --- |
| LinuxONE LPAR | 8 IFLs |
| Control plane nodes | 3 nodes (4 vCPUs, 16 GB memory, 250 GB storage each) |
| Worker nodes | 3 or more nodes (12 vCPUs, 32 GB memory, 250 GB storage each) |
| OpenShift version | Same major and minor version as the x86_64 control plane |
| Network | Control plane and LinuxONE cluster on the same network, with DNS resolution in both directions |
| Operators and storage | OpenShift Virtualization (`openshift-cnv`), MetalLB (`metallb-system`), nested virtualization, and external Red Hat Ceph Storage |

## 3. Procedure

### 3.1 Prepare the platform

Details: [Deployment guide](./docs/deployment-guide.md#1-prepare-the-platform)

1. Install Sovereign Core on the x86_64 cluster. See [Installing IBM Sovereign Core](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=installing-sovereign-core).
2. Configure external Red Hat Ceph Storage. See [External Ceph storage for tenant clusters](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=overview-external-ceph-storage-tenant-clusters).
3. Create the OpenShift cluster on the LinuxONE LPAR and enable nested virtualization. See [Installing a cluster in an LPAR on IBM Z and IBM LinuxONE](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/installing_on_ibm_z_and_ibm_linuxone/user-provisioned-infrastructure#installing-ibm-z-lpar) and [Creating a nested virtual machine on IBM Z](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/configuring_and_managing_virtualization/creating-nested-virtual-machines_configuring-and-managing-virtualization#creating-a-nested-virtual-machine-on-ibm-z_creating-nested-virtual-machines).
4. Install the OpenShift Virtualization and MetalLB operators on the LinuxONE cluster.
5. Verify DNS resolution and network reachability in both directions between the control plane and the LinuxONE cluster.

### 3.2 Build and onboard the MongoDB VM catalog

Details: [Deployment guide](./docs/deployment-guide.md#2-build-and-onboard-the-mongodb-vm-catalog)

1. On an s390x builder host, build the hardened MongoDB VM image with [`securedimage`](./securedimage) and push it to your internal artifactory.
2. Package the MongoDB VM Helm chart from the [`chart`](./chart) folder and push it to your internal artifactory.
3. In the MongoDB s390x catalog entry in the [sovereign-core-catalog](https://github.com/IBM/sovereign-core-catalog) repository (`components/software/open-source/mongodb-s390x/catalog/metadata.yaml`), set the chart location and version, and the location of the MongoDB image in your internal artifactory.
4. On the landing zone, run [`mirror-chart-images.sh`](./mirror-chart-images.sh) to mirror the images that the MongoDB VM chart uses to the internal Quay registry.
5. Run `import.sh` to register the service in the catalog. See [Adding a custom service from the public catalog](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=services-adding-custom-service-from-public-catalog).

### 3.3 Set up the LinuxONE tenant cluster

Details: [Deployment guide](./docs/deployment-guide.md#3-set-up-the-linuxone-tenant-cluster)

1. Create the tenant and its Quay access token. See [Creating and managing tenant accounts](https://www.ibm.com/docs/en/sovereign-core/1.3.0?topic=started-creating-managing-tenant-accounts).
2. On the LinuxONE bastion node, run [`configure-tenant-cluster.sh`](./configure-tenant-cluster.sh) with the internal Quay registry details. Wait for the node rollout to finish.
3. Run `setup-storage.sh` to create the tenant's Ceph storage pool, then apply the configuration JSON file to the tenant with **Edit storage class**.

### 3.4 Import the LinuxONE tenant cluster

Details: [Deployment guide](./docs/deployment-guide.md#4-import-the-linuxone-tenant-cluster)

1. In the MSP UI, import the cluster and reserve it for the platform tenant.
2. Claim the cluster on the platform tenant as Cluster as a Service, with the **VM Service** platform account label.
3. Set up Vault on the LinuxONE cluster: install IBM Vault Self-Managed for Z and LinuxONE, create the PKI certificate authorities and the `mongodb-server` certificate role, and create the bootstrap and renewal AppRoles with a secret ID for each VM. Vault issues the certificates for MongoDB TLS, which is off by default. If TLS is off, the TLS compliance checks fail. You need your own Vault license. See [Set up Vault](./docs/deployment-guide.md#43-set-up-vault) in the deployment guide.
4. Optional: run [`deliver-tenant-storageclass.sh`](./deliver-tenant-storageclass.sh) to deliver the tenant's storage class (`ceph-rbd-<tenant-id>`) to the LinuxONE cluster, for the MongoDB VM disks. Run it once for each tenant that you create.
5. Make the MongoDB EA VM service public in the catalog.
6. On the LinuxONE cluster, create the MetalLB address pool for the MongoDB virtual IP addresses.

### 3.5 Deploy MongoDB

Details: [Deployment guide](./docs/deployment-guide.md#5-deploy-mongodb)

1. Log in to the tenant's account UI, create a workspace, and deploy **MongoDB EA on s390x VM** from the catalog.
2. Verify that the VMs are running, the persistent volume claims are bound, and the service has a MetalLB virtual IP address.

### 3.6 Verify compliance

Details: [Deployment guide](./docs/deployment-guide.md#6-verify-compliance)

1. One time only: run [`concert_mongodb_setup.sh`](./concert-setup-files/concert_mongodb_setup.sh) to load the MongoDB compliance content into Concert.
2. In Concert, run the `mongodb_iscf_orchestrator` workflow. It checks cluster-level controls through the OpenShift API and in-guest controls over SSH.
3. View the results in **Compliance > Postures**.

## 4. Scripts

- [`securedimage`](./securedimage) — builds the security-hardened MongoDB EA VM image (DISA STIG, FIPS 140-3, AIDE) and packages it as a KubeVirt ContainerDisk.
- [`mirror-chart-images.sh`](./mirror-chart-images.sh) — mirrors the images that the MongoDB VM chart uses (OSE CLI, Fluentd, and the Ansible Automation Platform minimal execution environment) to the internal Quay registry.
- [`configure-tenant-cluster.sh`](./configure-tenant-cluster.sh) — adds the internal Quay CA and pull secret to the LinuxONE cluster before import.
- [`deliver-tenant-storageclass.sh`](./deliver-tenant-storageclass.sh) — delivers a tenant's Ceph storage class to the LinuxONE cluster through ACM policies, with a tenant-isolation admission rule.
- [`concert_mongodb_setup.sh`](./concert-setup-files/concert_mongodb_setup.sh) — loads the MongoDB compliance catalog, mapping, component definitions, and profile into Concert.

## 5. Guides

- [Deployment guide](./docs/deployment-guide.md) — step-by-step commands, UI steps, and verification for every step in this document.
