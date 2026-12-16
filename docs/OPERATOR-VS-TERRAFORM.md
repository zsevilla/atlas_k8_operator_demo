# Atlas Kubernetes Operator (AKO) vs Terraform, with Best Practices and DDD Deployment

> Sources: AKO column from the MongoDB Atlas Kubernetes Operator v2.19 docs. The Terraform column and the DDD guidance are based on general knowledge of the `mongodb/mongodbatlas` provider and common practice. They were not verified against the Terraform registry, so check them before relying on them for decisions.

## 1. What each tool is

| | Atlas Kubernetes Operator (AKO) | Terraform (`mongodbatlas` provider) |
|---|---|---|
| Model | Controller in your cluster that continuously reconciles Atlas against Kubernetes custom resources | CLI that plans and applies changes on demand against a state file |
| Drift handling | Automatic and continuous | Only when `plan` or `apply` runs |
| Runs where | Inside Kubernetes | Anywhere: laptop, CI, Terraform Cloud |
| State | The cluster (etcd) | State file in a backend (S3, Terraform Cloud, etc.) |
| Language | Kubernetes YAML | HCL |

## 2. Coverage

| Area | AKO | Terraform |
|---|---|---|
| Projects, clusters, database users | Yes (`AtlasProject`, `AtlasDeployment`, `AtlasDatabaseUser`) | Yes |
| Backup | Yes (`AtlasBackupPolicy`, `AtlasBackupSchedule`) | Yes |
| Network peering, private endpoints (AWS/Azure) | Yes | Yes, including GCP |
| Encryption at rest, X509, custom roles, teams, auditing, integrations | Yes | Yes |
| Federated auth, Data Federation | Yes (`AtlasFederatedAuth`, `AtlasDataFederation`) | Yes |
| Search, Vector Search, Stream Processing | Listed in the docs, not detailed | Yes |
| Org-level setup (orgs, API keys, billing) | Limited | Broader |

## 3. Behavior differences

- **Deletion:** since AKO 2.0, deleting a resource in Kubernetes leaves it in Atlas by default (`OBJECT_DELETION_PROTECTION=true`). Terraform destroys the resource when it is removed from config or on `destroy`.
- **Secrets:** AKO writes the connection string into a Kubernetes Secret that pods can mount. Terraform exposes credentials as outputs, and they sit in plain text in state, so protect the state.
- **Defaults:** AKO can loop in reconciliation if you rely on Atlas defaults (for example autoscaling), so declare config explicitly. Terraform shows differences in `plan`.
- **Review:** Terraform's `plan` previews changes. AKO applies as soon as a manifest lands, so review has to happen in your Git/PR workflow.
- **Credentials:** AKO keeps Atlas API credentials as a Secret in the cluster. Terraform keeps them in CI or on engineer machines.
- **Multi-tenancy:** MongoDB says not to share one operator installation across tenants, even across namespaces, because cross-namespace references can expose other tenants' secrets. Terraform separates tenants with workspaces and state.

## 4. When to pick which

- **AKO:** apps are already deployed through Kubernetes and GitOps (Argo CD, Flux), and you want the database to appear next to the workload with its secret ready to mount.
- **Terraform:** Atlas is part of wider infrastructure already managed in Terraform (VPCs, peering, IAM), you want plan-before-apply review, or you need the newest or most complete Atlas coverage.
- **Both:** Terraform owns the organization, projects and networking. AKO owns per-service databases and users.

## 5. Best practices for AKO

### Install and operate
1. **Pin the operator version** (for example `v2.19.0`) and upgrade deliberately. Do not apply `main`.
2. **Install CRDs and the operator from version-controlled manifests or Helm**, not ad hoc.
3. **Keep deletion protection on** (the default). Turn it off per resource with the `atlas-resource-policy` annotation only when you mean it.
4. **Use a service account or a least-privilege API key.** The key needs `Organization Project Creator` to create projects. Use project-scoped credentials when projects already exist.
5. **Restrict the Atlas API access list** to the cluster's egress IPs. Use `cidrBlock` for ranges and `ipAddress` for single IPs.
6. **Be explicit in specs.** Declare autoscaling, instance sizes, tags and backup settings rather than inheriting Atlas defaults, to avoid reconcile loops that block `READY`.
7. **One operator per tenant.** Do not share one operator installation across tenants.
8. **Monitor the operator:** alert on resources whose `Ready` condition is not `True`, and on operator pod restarts.

### Secrets
1. **Never commit credentials.** Use an external secrets manager (External Secrets Operator, Vault, AWS Secrets Manager, Sealed Secrets) to create the labeled Secrets (`atlas.mongodb.com/type=credentials`).
2. **Use a generated, rotated database user password**, not a static one in a manifest or `.env`.
3. **Mount the generated connection Secret** into workloads instead of copying connection strings around.
4. **Keep local `.env` files out of Git** and short-lived.

### GitOps
1. Store Atlas custom resources in Git next to the service that owns them, and apply them through Argo CD or Flux.
2. Require PR review for changes to `AtlasDeployment` (size, region, backup), since there is no `plan` step.
3. Use sync waves or dependencies so project, then deployment, then user are applied in order.
4. Use the operator's dry-run and import features (see the AKO docs) when adopting existing Atlas projects.

## 6. Deploying AKO with a Domain-Driven Design architecture

DDD principle: each **bounded context** owns its data and exposes it only through its own interface. Translated to Atlas, each context owns its database, its user, and its lifecycle. No other context reads that database directly.

### 6.1 Mapping DDD to Atlas and Kubernetes

| DDD concept | Atlas / Kubernetes mapping |
|---|---|
| Bounded context (for example Billing, Orders, Fleet) | One namespace, and its own Atlas database user and database(s) |
| Context owns its data | A dedicated database user per context, with roles scoped to that context's databases only |
| Aggregate / repository | Collections inside the context's database. Nothing outside the context touches them |
| Shared kernel / platform | A platform team owns the operator, org-level credentials and (optionally) the Atlas projects |
| Environment (dev, staging, prod) | Separate Atlas project per environment, with separate clusters or namespaces |

### 6.2 Recommended topology

Split responsibilities between a platform team and domain teams:

```
platform team (owns)                         domain teams (own)
-----------------------------------          -----------------------------------
- operator install (one per tenant)          - AtlasDeployment (only if the context
- credentials Secrets                          needs a dedicated cluster)
- AtlasProject per environment               - AtlasDatabaseUser (per context)
- IP access list, private endpoints          - password Secret via external secrets
- backup policies, encryption at rest        - workloads consuming the connection Secret
```

**Choose a cluster granularity:**

| Option | Use when | Trade-off |
|---|---|---|
| One Atlas cluster per bounded context | Contexts have different scale, SLA, region, or compliance needs | Strongest isolation, highest cost |
| Shared cluster, one database and user per context | Contexts are small or cost matters | Cheaper. Noisy neighbors are possible, and the isolation is enforced by roles only |
| Mix | Critical contexts get their own cluster, the rest share | Most flexible, most to manage |

### 6.3 Example repository layout

```
platform/
  operator/                # pinned operator manifests or Helm values
  atlas-projects/
    dev/atlas-project.yaml
    prod/atlas-project.yaml
services/
  billing/
    k8s/
      namespace.yaml
      atlas-deployment.yaml      # only if billing has its own cluster
      atlas-database-user.yaml   # user scoped to the billing database
      external-secret.yaml       # password from the secrets manager
      app-deployment.yaml        # mounts the generated connection Secret
  orders/
    k8s/ ...
```

### 6.4 Example: one context owning its user

The project is created by the platform team in the `platform` namespace. The Billing context references it and gets only the access it needs.

```yaml
apiVersion: atlas.mongodb.com/v1
kind: AtlasDatabaseUser
metadata:
  name: billing-user
  namespace: billing
spec:
  projectRef:
    name: prod-project
    namespace: platform        # cross-namespace reference to the platform-owned project
  username: billing-svc
  roles:
    - roleName: readWrite
      databaseName: billing    # only the billing database, never readWriteAnyDatabase
  passwordSecretRef:
    name: billing-db-password  # created by the external secrets manager
```

Notes:
- Use `readWrite` on the context's own database. The quick start's `readWriteAnyDatabase` on `admin` is for demos and breaks context isolation.
- The connection Secret is created in the same namespace as the `AtlasDatabaseUser`, so only that context's workloads can mount it (restrict with RBAC).
- Cross-namespace `projectRef` is convenient, but it is also the mechanism behind the operator's multi-tenancy warning. Only allow it inside one trust boundary, such as one organization's platform and domain teams, and enforce who can create such resources with RBAC or admission policies (Kyverno, OPA Gatekeeper).

### 6.5 DDD-specific best practices

1. **One user per bounded context, one context per user.** Never share credentials between contexts. A shared user turns the database into an integration layer.
2. **Integrate through APIs or events, not through the database.** Cross-context reads should go through the owning service. Do not grant one context's user access to another context's database.
3. **Namespace per context** with RBAC so that only that team can read its Secrets and edit its Atlas resources.
4. **Platform owns the expensive and risky parts** (projects, networking, encryption, backup policies). Domain teams own users and, where justified, deployments.
5. **Enforce guardrails with admission policy:** for example block `readWriteAnyDatabase`, block resource-policy annotations that disable deletion protection, and cap instance sizes outside the platform team.
6. **Keep the ubiquitous language in names.** Name resources after the context (`billing-user`, `orders-cluster`), not after the technology.
7. **Treat schema and index changes as part of the context's release,** not the platform's. Atlas Search indexes and backup settings that belong to a context go in that context's repo.
8. **Per-context backup and retention** can follow each context's recovery needs, using `AtlasBackupPolicy` and `AtlasBackupSchedule` referenced from its `AtlasDeployment`.
9. **Use separate Atlas projects per environment,** and, for strict isolation, per sensitive context (for example payments), so access lists, private endpoints and keys are separate.
10. **Decide the tenancy boundary first.** If domain teams must not see each other's Secrets, give each trust boundary its own operator rather than sharing one across them.

### 6.6 Rollout order

1. Platform team installs the pinned operator and sets up the credentials Secret through the external secrets manager.
2. Platform team creates the `AtlasProject` per environment, with the IP access list and private endpoints.
3. Each domain team adds its namespace, `AtlasDatabaseUser` and, if needed, `AtlasDeployment` to its repo.
4. GitOps applies these in order. Workloads mount the generated connection Secret.
5. Add admission policies and alerts on `Ready` conditions before opening this up to more teams.

### 6.7 Variant: project per domain, cluster per subdomain

Layout: one Atlas project per **domain** (for example Billing), one `AtlasDeployment` per **subdomain / bounded context** inside it (for example invoicing, payments). Private endpoints and other network setup are defined once on the project.

> Unverified: the Atlas per-project cluster limit and the `scopes` field behavior below are from general knowledge. Check them in the Atlas and AKO docs before committing to this design.

#### What is shared (project level) and what is per subdomain

| Shared by every subdomain cluster in the project (`AtlasProject`) | Per subdomain |
|---|---|
| Private endpoints (AWS PrivateLink / Azure Private Link), network peering | `AtlasDeployment`: size, region, autoscaling, tags |
| IP access list | Backup policy and schedule (`AtlasBackupPolicy`, `AtlasBackupSchedule`) |
| Encryption at rest (KMS), auditing, X509 | `AtlasDatabaseUser` with its roles and password |
| Maintenance window | Connection Secret and workloads |
| Team assignments, custom roles, integrations | Atlas Search indexes, schema and index changes |

Consequences:
- **Network isolation between subdomains does not exist.** A private endpoint reaches every cluster in the project. Separation between subdomains rests on separate clusters, separate users and Kubernetes RBAC.
- **Maintenance window, encryption key and audit settings cannot differ per subdomain.** If one subdomain needs its own, give it its own project.
- **Changes to the project affect every subdomain** (IP access list, endpoints, KMS). Treat the `AtlasProject` like shared infrastructure and require review from the domain's owners.

#### Scope database users to their cluster

Database users in Atlas are defined at the project level. Unless restricted, a user can authenticate to every cluster in the project. Set `scopes` on each `AtlasDatabaseUser` so that it reaches only its own subdomain's cluster:

```yaml
apiVersion: atlas.mongodb.com/v1
kind: AtlasDatabaseUser
metadata:
  name: invoicing-user
  namespace: billing-invoicing
spec:
  projectRef:
    name: billing-prod
    namespace: billing-platform
  username: invoicing-svc
  scopes:
    - name: invoicing-cluster      # Atlas name of the deployment
      type: CLUSTER
  roles:
    - roleName: readWrite
      databaseName: invoicing
  passwordSecretRef:
    name: invoicing-db-password
```

Without `scopes`, a leaked credential from one subdomain can reach its sibling subdomains' clusters, which defeats the cluster-per-subdomain isolation.

#### Ownership and namespaces

```
billing-platform (domain platform owners)     billing-invoicing (subdomain team)
  AtlasProject billing-prod                     AtlasDeployment invoicing-cluster
  private endpoints, IP access list,            AtlasDatabaseUser invoicing-user (scoped)
  encryption, maintenance window                password Secret, app workloads

                                              billing-payments (subdomain team)
                                                AtlasDeployment payments-cluster
                                                AtlasDatabaseUser payments-user (scoped)
```

- Exactly **one team owns each `AtlasProject`**. Several teams editing one project resource leads to conflicts and accidental changes to shared settings.
- Subdomain teams reference the project with `projectRef.namespace`. Restrict who can create such references (RBAC or admission policy), because it is the cross-namespace mechanism MongoDB warns about. Keep it inside a single trust boundary.
- Domain-aligned projects mean different domains do not share a project, so one operator installation per tenant still covers them as long as all domains belong to the same tenant.

#### How many operators? One per Kubernetes cluster / trust boundary

Note that "cluster" means two things here: the **Kubernetes cluster** (where apps and the operator run) and the **Atlas cluster** (a hosted MongoDB cluster). The operator belongs to the Kubernetes cluster. It is not tied to any Atlas project or Atlas cluster. It watches custom resources in Kubernetes and calls the Atlas API to make Atlas match them.

```
Kubernetes cluster (one)
┌──────────────────────────────────────────────────────────┐
│  mongodb-atlas-system namespace                          │
│    Atlas operator (1 pod)  <- the only operator          │
│                                                          │
│  billing-platform namespace                              │
│    AtlasProject  billing-prod                            │
│                                                          │
│  billing-invoicing namespace                             │
│    AtlasDeployment invoicing-cluster                     │
│    AtlasDatabaseUser invoicing-user                      │
│                                                          │
│  billing-payments namespace                              │
│    AtlasDeployment payments-cluster                      │
│    AtlasDatabaseUser payments-user                       │
└───────────────┬──────────────────────────────────────────┘
                │ operator watches all of the above and
                │ calls the Atlas API over HTTPS (port 443)
                v
Atlas (cloud)
  Project: billing-prod
    ├─ Atlas cluster: invoicing-cluster
    └─ Atlas cluster: payments-cluster
```

- One operator serves every subdomain namespace in the Kubernetes cluster. Do not deploy an operator per subdomain.
- Each `AtlasDeployment` names its project through `projectRef`, which is how both clusters end up in `billing-prod`.
- Credentials can be set per project with `spec.connectionSecretRef` on the `AtlasProject`, so different domains can use different Atlas API keys under the same operator. This does not isolate tenants, because the operator can read all of those Secrets.
- Run additional operators only for: another Kubernetes cluster (for example one per environment), separate tenants or trust boundaries, or compliance rules that require separate control planes. Multiple operators in one Kubernetes cluster need namespaced installs (`namespaced/crds.yaml` and `namespaced-config.yaml`) and matching versions, since CRDs are cluster-wide (unverified).

#### Connecting through the private endpoint

The generated connection Secret includes `connectionStringPrivate` and `connectionStringPrivateSrv` as well as the standard strings. Workloads that reach Atlas through the private endpoint should use the private ones. Both subdomains' pods use the same endpoint and different cluster hostnames.

#### Things to check before adopting

1. **Cluster count per project.** Atlas limits the number of clusters in a project (possibly 25; verify in the Atlas docs). Many subdomains in one domain could hit it.
2. **Cost.** Each cluster is billed separately, and small contexts on dedicated clusters (M10 and up) add up. Consider a shared cluster with scoped databases for the small subdomains, as in section 6.2.
3. **Ordering.** The project and its private endpoints must be ready before deployments can use them. With GitOps, use sync waves or dependencies between the platform and subdomain apps.
4. **Deletion protection.** Keep it on. Removing a project resource that still has clusters in it should never be able to cascade.
5. **Blast radius of the shared project.** Decide up front who approves changes to it, and consider one project per environment per domain (for example `billing-prod`, `billing-dev`).

## 7. Local setup reference (this repo)

- `.env`: org ID, API key, DB password (not committed)
- `quickstart/manifests.yaml`: `AtlasProject`, free M0 `AtlasDeployment`, `AtlasDatabaseUser`
- `quickstart/setup.sh`: installs operator v2.19.0 on the `docker-desktop` context and applies the above

This setup uses `readWriteAnyDatabase` and a default-namespace layout from the quick start. It is fine for learning, but not the pattern for section 6.
