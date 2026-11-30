# Innovate Inc. Cloud Architecture

Proposed AWS setup for Innovate Inc.'s web application: a React single-page app, a Flask REST API and PostgreSQL.

**In short:**

- **Front door:** CloudFront with AWS WAF. It serves the React build from S3 and passes `/api` calls to a private load balancer.
- **API:** Flask runs on Amazon EKS. Karpenter adds and removes nodes as load changes, mostly cheap Graviton and Spot instances.
- **Data:** stored in Aurora PostgreSQL.
- **Accounts:** production and staging get separate AWS accounts under AWS Organizations.
- **Access:** engineers reach anything internal through Tailscale. There's no public cluster API, VPN or bastion.
- **Deploys:** GitHub Actions builds and tests, Argo CD deploys.

Day 1 is sized for a few hundred users a day, at about **$660/month for both environments** (see [Cost](#cost)). Every part has a known upgrade path, listed in [Scaling path](#scaling-path). Most upgrades are a setting; a few are small migrations.

## High-level diagram

```mermaid
flowchart TB
    users(["Users"])

    subgraph prod["Production account"]
        cf["CloudFront + AWS WAF<br/>TLS, caching, DDoS protection"]
        s3[("S3<br/>React build")]
        subgraph vpc["VPC 10.100.0.0/16, 3 AZs"]
            subgraph public["Public subnets"]
                nat["NAT gateway"]
            end
            subgraph private["Private subnets"]
                alb["Internal ALB"]
                subgraph eks["EKS cluster, private API"]
                    api["Flask API pods<br/>autoscaled by HPA"]
                    system["System nodes<br/>Karpenter, Argo CD, Tailscale operator"]
                end
            end
            subgraph dbnet["Database subnets, no internet route"]
                aurora[("Aurora PostgreSQL<br/>writer + reader in 2 AZs")]
            end
        end
        secrets["Secrets Manager + KMS"]
    end

    subgraph shared["Shared Services account"]
        ecr["ECR<br/>container images"]
    end

    users --> cf
    cf -->|"/*"| s3
    cf -->|"/api/* via VPC origin"| alb
    alb --> api
    api --> aurora
    api -.->|"Pod Identity"| secrets
    eks -.->|"pull images"| ecr
    eks -.->|"outbound only"| nat
```

## 1. Cloud environment structure

Use AWS Organizations with one AWS account per purpose. An account is the strongest isolation AWS offers: IAM, quotas, billing and blast radius all stop at its boundary. Accounts themselves are free.

```mermaid
flowchart TB
    mgmt["Management<br/>Organizations, billing, IAM Identity Center, SCPs"]
    mgmt --> infra["Infrastructure OU"]
    mgmt --> workloads["Workloads OU"]
    infra --> shared["Shared Services<br/>ECR, CI roles, Terraform state, audit logs"]
    workloads --> staging["Staging"]
    workloads --> production["Production"]
```

| Account | Purpose |
|---|---|
| Management | Organizations, consolidated billing, IAM Identity Center (SSO), SCPs. No workloads. |
| Shared Services | ECR, CI/CD deploy roles, Terraform state, and the organization CloudTrail logs (S3 with Object Lock). GuardDuty is administered from here. |
| Staging | Same shape as production at small scale. Every merge lands here first. Developers' own environments live here too, as namespaces. |
| Production | The live app and the only place real user data exists. |

**Why this split:**

- **Four accounts is the cheapest setup that still walls production data off from everything else.** A mistake or a leaked credential in staging can't reach production.
- **People sign in once, through IAM Identity Center.** Each person gets a role per account, for example `Developer` in staging and `ReadOnly` in production. Nobody has IAM users or long-lived access keys.
- **SCPs set organization-wide guardrails.** Only approved regions are allowed. Nobody can disable CloudTrail or GuardDuty. The root user is blocked.
- **Each account shows its own cost on the bill**, with AWS Budgets alerts per account.

Control Tower, with dedicated Log Archive and Audit accounts, comes later when a compliance audit asks for it. It's left out of day 1 because the AWS Config recording it switches on charges per resource change, and Karpenter changes a lot of resources.

## 2. Network design

### VPC architecture

There is one VPC per environment: production `10.100.0.0/16`, staging `10.101.0.0/16`. These ranges don't overlap each other, and they're unlikely to clash with the home and office networks engineers connect from over Tailscale. Each VPC spans 3 Availability Zones:

| Tier | Contains | Internet access |
|---|---|---|
| Public (`/24` per AZ) | NAT gateway | Yes, through the internet gateway |
| Private (`/19` per AZ) | Internal ALB, EKS nodes and pods | Outbound only, through NAT |
| Control plane (`/28` per AZ) | The EKS API's private endpoints | None |
| Database (`/24` per AZ) | Aurora | None |

- **Large private subnets.** The VPC CNI gives every pod a real VPC IP address.
- **Tiny control-plane subnets.** Tailscale only needs a route to these small ranges, not the whole VPC, to reach the cluster API. EKS can move its endpoints around during upgrades, but always within these subnets.
- **One NAT gateway per VPC to start.** If its AZ fails, pods in the other AZs lose outbound internet until it recovers. User traffic coming in isn't affected. Moving to one NAT per AZ is a one-line Terraform change.
- **Free gateway endpoints for S3 and DynamoDB.** ECR stores image layers in S3, so most image pulls skip the NAT gateway and its data charge.

### Network security

- **CloudFront is the only public entry point.**
  - **AWS WAF** on CloudFront runs AWS managed rules (OWASP top 10, known bad inputs, IP reputation) and per-IP rate limits. At CloudFront, WAF sees each user's real IP address.
  - **Shield Standard** (free) covers DDoS attacks.
  - The S3 bucket is private. Only this CloudFront distribution can read it, through Origin Access Control.
- **The ALB is internal.** CloudFront reaches it through a **VPC origin**, which costs nothing extra.
  - The ALB's security group allows only the security group AWS creates for the VPC origin. That is one rule, and only our own distributions match it.
  - The common alternative, the CloudFront managed prefix list, counts as 55 of a security group's 60 rules.
- **TLS** via ACM certificates on CloudFront and the ALB. HTTP redirects to HTTPS.
- **Security groups:** nodes accept app traffic only from the ALB. Aurora accepts 5432 only from the EKS nodes.
- **Kubernetes NetworkPolicies** narrow it down per pod. Every namespace denies all traffic by default. Only the API pods, and the Tailscale connector for engineers, may reach the database subnets. The VPC CNI enforces these natively.
- **The EKS API is private only.** There's no public endpoint, and no SSH: node access, when needed at all, goes through SSM Session Manager.
- **Detection:**
  - CloudTrail runs in every account, and GuardDuty findings are collected in Shared Services.
  - VPC flow logs go to S3, in production from day 1.

### Access for people: zero trust with Tailscale

Engineers and CI reach internal systems over **Tailscale**. That replaces a client VPN, bastion hosts and the public cluster API. Tailscale only provides the network path. Every system still checks its own login: `kubectl` uses IAM, the database uses its own roles.

```mermaid
flowchart LR
    eng(["Engineers<br/>Tailscale client, SSO"])
    ci(["GitHub Actions<br/>ephemeral node"])

    subgraph clusters["Inside the VPCs"]
        conn["Connector, 2 replicas<br/>routes to private subnets"]
        appc["App connector<br/>staging domains"]
        ui["Argo CD, Grafana,<br/>dev environments"]
    end

    eksapi["Private EKS API"]
    db[("Aurora<br/>read-only role")]
    stg["Staging CloudFront<br/>WAF allows the NAT IP only"]

    eng --> conn
    ci --> conn
    conn -->|"tcp/443, IAM auth"| eksapi
    conn -->|"tcp/5432"| db
    eng -->|"tailnet-only services"| ui
    eng --> appc -->|"exits via staging NAT IP"| stg
```

- **Tailscale Kubernetes operator in each cluster,** installed by Argo CD. Its OAuth client secret comes from Secrets Manager through External Secrets, so it never sits in Git.
- **Connector with 2 replicas, for high availability.** It advertises only the control-plane and database subnets. The operator's own API-server proxy stays off, so `kubectl` keeps using plain IAM authentication.
- **Internal UIs are reachable only on the tailnet.** Argo CD and Grafana get tailnet-only addresses from the operator. So do **dev environments**, which are developer namespaces in the staging cluster. None of them is exposed to the internet.
- **Staging is public in shape but closed to the internet.**
  - Staging uses exactly production's CloudFront setup, so the CloudFront config gets tested before it ships.
  - Its WAF allows only the staging NAT gateway's IP.
  - A Tailscale **app connector** in the staging cluster sends engineers' traffic for the staging domains out through that NAT gateway.
- **Database access for people.**
  - By default it's a read-only database role, with a short statement timeout.
  - Write access is break-glass only.
  - Production access is limited to a named group, and only from devices that pass the posture check.
- **Identity:** the same identity provider (Google Workspace, Entra ID or similar) signs people into Tailscale and IAM Identity Center. Offboarding is one step.
- **Policy as code.** The tailnet policy (groups, tags, grants) lives in Git, and `tailscale/gitops-acl-action` tests it on every pull request and applies it on merge.
  - Grants are explicit per group and port. There is no allow-all rule.
  - A **device posture** rule requires a minimum Tailscale client version, so a known-vulnerable client is shut out until it's updated.
- **CI** joins the tailnet as a short-lived ephemeral node, only for Terraform runs that touch the cluster. Normal deploys don't need it, because Argo CD pulls from Git.
- **Break-glass access:**
  - The platform team's grant skips the posture check, so a broken client can't lock everyone out.
  - If Tailscale itself is down, an SSO admin role can open the EKS public endpoint to one IP address. CloudTrail logs it, and the next Terraform apply closes it again.

## 3. Compute platform

### Kubernetes on EKS

- **One cluster per environment** (staging, production), built with Terraform from the same code. The [`terraform/`](../terraform) folder in this repo is the starting point. Applications get their own namespaces.
- **Upgrades.** EKS managed add-ons keep the CNI, CoreDNS and kube-proxy patched. Kubernetes versions are upgraded staging first, then production, roughly every 4 months, well inside EKS's 14-month standard support.
- **Platform add-ons are installed by Argo CD from Git**, like the app. They are:
  - Karpenter
  - AWS Load Balancer Controller
  - External Secrets Operator (copies values from Secrets Manager into Kubernetes Secrets)
  - Tailscale operator
  - metrics-server
  - the CloudWatch Observability add-on (Container Insights metrics, plus logs to CloudWatch with 30-day retention)
- **Access:**
  - **People** get in through EKS access entries mapped to IAM Identity Center roles, over Tailscale. Kubernetes RBAC then limits each team to its namespaces.
  - **Pods** get AWS permissions through **EKS Pod Identity**. Each service has its own minimal IAM role and there are no static keys.
- **Policy.** Application namespaces enforce the Pod Security Standard `restricted`: non-root, no privilege escalation. Kyverno adds three rules:
  - images only from our ECR
  - resource requests are mandatory
  - no `:latest` tags

### Node groups, scaling and resource allocation

**Nodes:**

- **System node group:** 2 small on-demand Graviton nodes. They run Karpenter, CoreDNS and controllers, and are tainted so application pods can't land there.
- **Karpenter NodePools** for everything else:
  - **Graviton first.** Python runs on arm64 unchanged, and Graviton is around 20-40% cheaper for the same performance. x86 stays available for any dependency that needs it.
  - **Spot** in staging and for burst capacity in production.
  - **Production API replicas** are spread across Spot and on-demand with a topology spread on `karpenter.sh/capacity-type`. A wave of Spot reclaims can never take out more than half of the API.
  - **Consolidation** repacks pods onto fewer, cheaper nodes when load drops.

**Scaling:**

- **Pods:** the HPA scales the API on CPU.
- **Nodes:** Karpenter launches a right-sized node within about a minute of pods going `Pending`, and removes it when it's no longer needed. There are no node group sizes to tune.

**Resource allocation:**

- Every container sets CPU and memory **requests**. Memory **limit equals request**, so pods are never killed because a neighbour used extra memory.
- A `LimitRange` provides defaults and a `ResourceQuota` caps each namespace.
- Topology spread runs API replicas across all 3 AZs.
- Every service has a `PodDisruptionBudget` and readiness/liveness probes.
- `PriorityClass`es make system components preempt applications, never the reverse.

### Containerization and delivery

**Images:**

- **Backend:** a multi-stage Dockerfile. The final stage is a slim Python image running gunicorn, as a non-root user, with a read-only root filesystem. Built for **both `linux/arm64` and `linux/amd64`** with `docker buildx`, so it runs on Graviton or x86.
- **Frontend:** CI builds React into static files and uploads them to S3, and CloudFront serves them. There are no servers to run or scale, and at this traffic it fits in CloudFront's free tier. The SPA calls `/api` on the same domain, so there's no CORS setup and no API URL baked into the build.
- **Registry:** ECR in the Shared Services account. Staging and production get pull-only access.
  - Tags are immutable (the git commit SHA).
  - Amazon Inspector scans every pushed image.
  - Lifecycle rules expire old non-release images.

**Pipeline:**

```mermaid
flowchart LR
    dev(["Developer"]) -->|"pull request, merge"| gh["GitHub"]
    gh --> ci["GitHub Actions<br/>test, build arm64+amd64, scan"]
    ci -->|"image tagged with git SHA"| ecr["ECR"]
    ci -->|"SPA build"| s3["S3 + CloudFront"]
    ci -->|"bump image tag"| gitops["GitOps repo"]
    gitops -->|"auto sync"| stg["Argo CD<br/>staging"]
    gitops -->|"approved promotion PR"| prd["Argo CD<br/>production"]
```

- **CI (GitHub Actions):** every pull request runs lint, unit tests and an image build. Merging to `main` pushes the image to ECR and the SPA build to the staging bucket. GitHub authenticates to AWS with **OIDC**, so there are no AWS keys stored in GitHub.
- **CD (Argo CD, GitOps):** each cluster's Argo CD pulls Helm charts and values from a GitOps repo.
  - Staging deploys automatically on every merge.
  - Production deploys the **same image digest and SPA build** once a promotion pull request is approved.
  - Rollback is `git revert`. Git is the record of what runs where.
- **Database migrations (Alembic)** run as an Argo CD pre-sync Job. They're written to be backward compatible (expand, then contract), so old and new pods can run side by side during a rollout.

## 4. Database

### Service: Amazon Aurora PostgreSQL, provisioned instances

- **Fully managed:** patching, backups, failover and monitoring. Flask/SQLAlchemy work unchanged against standard PostgreSQL.
- **Resilient by design:**
  - Storage keeps 6 copies across 3 AZs and grows automatically.
  - A reader in another AZ takes over in well under a minute if the writer fails.
  - The cluster can grow to 15 readers.
  - Global Database is available for cross-region DR.
- **Provisioned, not Serverless v2.** Load will be low and steady at first, so a fixed instance gives a predictable bill. A `db.t4g.medium` (4 GiB of memory) costs about a third of Serverless v2 at the same memory (2 ACUs).

**Sizing:**

| | Instances | ≈ $/month |
|---|---|---|
| Production | Writer + reader, `db.t4g.medium` (Graviton), in different AZs | ~$107 + storage |
| Staging | Writer only, `db.t4g.medium` | ~$53 + storage |

- **The `t4g` instances are burstable.** They run in Unlimited mode, so sustained high CPU costs extra. When the CPU credit balance keeps draining, or memory gets tight, change both instances to `db.r8g.large`, which takes effect through one failover.
- **Storage:** Aurora Standard. I/O-Optimized only pays off once I/O is heavy.

**Alternatives considered:**

- **RDS for PostgreSQL Multi-AZ:** cheaper still, but failover takes 1-2 minutes, the standby can't serve reads, and the path to cross-region DR is weaker.
- **Aurora Serverless v2:** convenient, but more expensive for steady load. It's worth revisiting if traffic turns very spiky.
- **PostgreSQL on Kubernetes (CloudNativePG):** too much operational burden for a team new to the cloud, holding sensitive data.

**Connections:**

- The app uses SQLAlchemy's connection pool with `pool_pre_ping`, sized so all pods together stay well under the instance's connection limit. Reads go to the reader endpoint.
- **RDS Proxy** comes in once pods × gunicorn workers approach that limit. It pools connections to both the writer and the reader, and hides failovers from the app.

**Security:**

- Database subnets have no internet route. Only the EKS nodes are allowed in, and NetworkPolicies narrow that to the API pods and the Tailscale connector.
- Data is encrypted at rest with a KMS key, and TLS is enforced in transit (`rds.force_ssl`).
- The master password is managed by RDS in Secrets Manager, with rotation. The app has its own least-privilege database user, delivered to pods by External Secrets.
- pgaudit logs access to sensitive tables.
- Deletion protection is on.

### Backups, high availability, disaster recovery

**Backups:**

- **Point-in-time recovery:** continuous backups allow restoring to any second in the last **35 days**.
- **AWS Backup:**
  - Takes daily snapshots and copies them to a **second region**.
  - **Vault Lock** stops anyone, including a compromised admin, from deleting them early.
- **Restore drills:** every quarter, a restore runs into an isolated account and gets checked. Production data is never restored into staging.

**High availability:**

- The reader in a second AZ is promoted automatically if the writer or its AZ fails.
- The cluster endpoint follows the new writer, and the app's pool reconnects on its own.

**Disaster recovery:**

| Failure | Recovery | RPO | RTO |
|---|---|---|---|
| Instance or AZ | Reader promoted automatically | ~0 | < 1 min |
| Bad deploy or deleted data | Point-in-time restore to a new cluster | Seconds | < 1 hour |
| Region outage (day 1) | Restore the cross-region copy and rebuild the stack with Terraform | ≤ 24 hours | A few hours |
| Region outage (later) | Aurora Global Database, promote the secondary region | ~1 second | Minutes |

## Cost

Rough monthly cost at day-1 traffic (us-east-1 list prices, excluding data transfer):

| | Production | Staging |
|---|---|---|
| EKS control plane | $73 | $73 |
| System nodes + Karpenter nodes (mostly Spot Graviton) | ~$100 | ~$45 |
| Internal ALB + WAF | ~$30 | ~$30 |
| CloudFront + S3 (free tier) | ~$1 | ~$0 |
| NAT gateway | ~$40 | ~$40 |
| Aurora | ~$115 | ~$55 |
| CloudWatch, Secrets Manager, KMS, ECR, GuardDuty, backups | ~$40 | ~$15 |
| **Total** | **~$400** | **~$260** |

Add Tailscale Standard at **$8 per engineer per month**. For comparison, AWS Client VPN costs about $73/month per subnet before any connection charges.

**How it stays cheap:**

- **Compute:** Graviton and Spot, with Karpenter consolidation removing idle nodes. Staging scales its apps to zero at night, and Karpenter then removes the nodes.
- **No servers for the SPA:** CloudFront and S3 serve the frontend.
- **Networking:** one NAT gateway per VPC, and free gateway endpoints instead of paid interface endpoints.
- **Later:** once usage is steady, Compute Savings Plans and Aurora Reserved Instances take roughly a third off.
- **Alerts:** AWS Budgets and Cost Anomaly Detection per account. AWS Activate startup credits are worth applying for.

## Scaling path

| Day 1 | Move on when | Next step | Effort |
|---|---|---|---|
| 1 NAT gateway per VPC | Uptime targets tighten | NAT gateway per AZ | Terraform flag |
| Gateway endpoints only | NAT data charges grow | Interface endpoints for ECR, STS, Secrets Manager, Logs | Terraform |
| Aurora `t4g.medium` × 2 | CPU credits drain or memory is tight | `r8g.large` or bigger | Instance change, one failover |
| App-side connection pooling | Connections near the limit | RDS Proxy | New endpoint in app config |
| One reader, no cache | Read-heavy traffic | More readers, ElastiCache (Redis) | Settings and small app change |
| Snapshot copies for region DR | The business needs a region RPO in seconds | Aurora Global Database | Config plus failover runbook |
| HPA on CPU | Traffic gets spiky | KEDA on requests per second | Small |
| CloudWatch | Custom metrics and dashboards at scale | Amazon Managed Prometheus + Grafana | Small |
| 4 accounts | A compliance audit (e.g. SOC 2) | Control Tower, Log Archive and Audit accounts, Security Hub, separate backup account | Medium |

## Notes for implementation

- **Terraform owns the ALB and its target groups.** The AWS Load Balancer Controller only registers pods into them (`TargetGroupBinding`). The CloudFront VPC origin needs a stable ALB ARN, which an ALB created from an Ingress doesn't guarantee.
- **The VPC-origin security group (`CloudFront-VPCOrigins-Service-SG`) appears only after the VPC origin is created.** Terraform looks it up after that step to write the ALB's one inbound rule.
- **The CloudFront certificate must be issued in us-east-1**, whatever region the workload runs in.
- **CloudFront VPC origins need an internet gateway in the VPC,** even though traffic never uses it. The NAT setup already provides one.
