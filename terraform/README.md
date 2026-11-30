# EKS + Karpenter on Graviton and Spot

This Terraform code creates a new VPC, an EKS 1.37 cluster and Karpenter. Karpenter launches x86 or Graviton (arm64) nodes on demand, using Spot whenever possible.

## What gets created

| | |
|---|---|
| **VPC** | 3 AZs. Private subnets hold the nodes and pods. Public subnets hold the NAT gateway and load balancers. |
| **EKS 1.37** | Managed add-ons: VPC CNI, CoreDNS, kube-proxy, Pod Identity agent. |
| **`system` node group** | 2× `t4g.medium` on-demand Graviton nodes running Bottlerocket. Only Karpenter and CoreDNS run here: the group is tainted `CriticalAddonsOnly`. |
| **Karpenter 1.15** | Gets its AWS permissions through Pod Identity. An SQS queue receives Spot interruption notices so nodes are drained before AWS reclaims them. |
| **NodePool `default`** | amd64 + arm64. Spot, falling back to on-demand. c/m/r families, generation 6 and newer. Capped at 100 vCPU. |

| File | |
|---|---|
| `vpc.tf` | VPC and subnets |
| `eks.tf` | Cluster, add-ons, system node group |
| `karpenter.tf` | Karpenter IAM and SQS, Helm releases, NodePool |
| `manifests/` | NodePool and EC2NodeClass, as plain YAML |
| `charts/raw/` | Tiny local chart that applies `manifests/` (explained in `karpenter.tf`) |
| `examples/` | Sample deployments for x86 and Graviton |

## Prerequisites

- Terraform >= 1.5.7, AWS CLI v2, kubectl
- AWS credentials allowed to create IAM roles (admin, in practice)
- **Fresh AWS account only:** Spot needs its service-linked role. If the role already exists, this command fails, which is fine:
  ```sh
  aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
  ```

## Deploy

```sh
terraform init
terraform apply          # about 15-20 minutes

aws eks update-kubeconfig --region us-east-1 --name karpenter-poc   # also in `terraform output configure_kubectl`
kubectl get nodes                        # the two system nodes
kubectl get nodepools,ec2nodeclasses     # both should be Ready
```

The defaults live in `variables.tf`. To override them, use `-var region=eu-west-1` or a `terraform.tfvars` file. Before going past a POC:

- Set `endpoint_public_access_cidrs` to your own IPs.
- State is local. Shared use needs an S3 backend.

## Running a workload on x86 or Graviton

Pick the CPU architecture with the standard `kubernetes.io/arch` node label:

```yaml
spec:
  template:
    spec:
      nodeSelector:
        kubernetes.io/arch: arm64   # Graviton. Use amd64 for x86.
```

To try it, apply both examples and watch the nodes:

```sh
kubectl apply -f examples/x86.yaml -f examples/graviton.yaml

kubectl get nodes -w -L kubernetes.io/arch,karpenter.sh/capacity-type,node.kubernetes.io/instance-type
kubectl get pods -o wide
```

Within about a minute, Karpenter launches an `amd64` node and an `arm64` node, both Spot, and the pods start on them. Delete the deployments and the nodes are removed again about a minute later.

Things to know:

- **The image must support the chosen architecture.** Multi-arch images run on both:
  ```sh
  docker buildx build --platform linux/amd64,linux/arm64 -t <repo>:<tag> --push .
  ```
- **No `nodeSelector`?** Karpenter picks the cheapest fit, which is usually Graviton. Only leave it out for multi-arch images.
- **Spot is the default.** For pods that must not be interrupted, add `karpenter.sh/capacity-type: on-demand` to the `nodeSelector`.
- **Spot nodes can be reclaimed with 2 minutes' notice.** Karpenter drains them first. Run at least 2 replicas and add a PodDisruptionBudget for anything that matters.

## Clean up

```sh
kubectl delete -f examples/
terraform destroy
```

`destroy` waits until Karpenter has terminated the nodes it launched, and only then removes Karpenter. No orphaned EC2 instances are left behind.

## Cost

Idle cost is about **$0.22/hour** (around $5/day) in us-east-1:

- EKS control plane: $0.10
- NAT gateway: ~$0.05
- 2× `t4g.medium`: ~$0.07

Add whatever Karpenter launches for your workloads on top.

## Design choices

- **One NodePool for both architectures.** Developers choose with a standard Kubernetes label and never touch Karpenter config.
- **Karpenter runs on a small on-demand node group.** It can't run on nodes it manages, and Spot could take it down.
- **Bottlerocket everywhere.** It's a minimal, immutable, container-only OS with a smaller attack surface than a general-purpose distro.
- **One `terraform apply` builds everything.** The NodePool goes in through Helm rather than `kubernetes_manifest`, because `kubernetes_manifest` needs the Karpenter CRDs to exist at plan time.

## Not included (production next steps)

- Remote state with locking (S3)
- Private API endpoint behind a VPN
- One NAT gateway per AZ
- Pinned AMI versions instead of `@latest`
- Separate NodePools per workload class
- VPC flow logs and an observability stack
