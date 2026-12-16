# Ownership Demo: Platform Team and Squads on the Atlas Kubernetes Operator

How do several squads each own their own MongoDB cluster, without holding Atlas credentials and without being able to touch each other? This demo shows one answer: a platform team owns Atlas access and guardrails, and each squad owns a Kubernetes namespace and declares its own cluster inside it.

Files in this folder: `ownership.sh` (script) and the manifests. This is separate from the lifecycle demo in `../lifecycle-demo/` and does not use its script. Run every command from the repository root.

```
ownership-demo/
├── platform/                       platform team
│   ├── 00-namespaces.yaml          atlas-platform, squad1, squad2
│   ├── 01-rbac.yaml                what a squad may do in its own namespace
│   ├── 02-guardrails.yaml          admission policies for AtlasDeployment and AtlasDatabaseUser
│   └── 03-project.yaml             shared AtlasProject, IP access list, and its project secret reference
├── squad1/                         squad1's own folder (orders)
│   ├── deployment.yaml
│   ├── user-orders-app.yaml
│   └── user-orders-reporting.yaml
├── squad2/                         squad2's own folder (invoicing)
│   ├── deployment.yaml
│   └── user-invoicing-app.yaml
└── attempts/                       manifests squad1 uses to try to reach into squad2 (scenario 3)
```

A squad applies its whole folder in one command (`kubectl apply -f squad1/`), which is also how a GitOps controller would treat a squad's folder or repository.

## The ownership model

| Who | Owns | In this demo |
|---|---|---|
| **Platform team** | AKO installation, Atlas credentials, project-level configuration, access and network policy, guardrails | Namespace `atlas-platform`: the credentials Secret, the shared `AtlasProject` with its IP access list, and the RBAC and admission policies |
| **Each squad** | The cluster configuration for its subdomain and the assets inside it (database users) | Namespaces `squad1` (orders) and `squad2` (invoicing), each with its own `AtlasDeployment` and `AtlasDatabaseUser` resources |
| **Namespaces** | The delegation boundary: one per squad | RBAC is scoped to the namespace. The squad's namespace name also becomes part of its Atlas names and tags |
| **Atlas tags** | Ownership visible inside Atlas | Each cluster carries `squad`, `subdomain` and `owner` tags, which the guardrails require |

```
Kubernetes cluster
┌─────────────────────────────────────────────────────────────────────────────────────────────┐
│ atlas-platform (platform team only)                                                         │
│   Secret ownership-atlas-credentials   <- the only place Atlas credentials live             │
│   AtlasProject ownership-project       <- IP access list, shared by every squad             │
│   (cluster-wide) RBAC role + admission policies (guardrails)                                │
│                                                                                             │
│ squad1 (squad1 group)                         squad2 (squad2 group)                         │
│   AtlasDeployment  squad1-orders                AtlasDeployment  squad2-invoicing           │
│   AtlasDatabaseUser orders-app                  AtlasDatabaseUser invoicing-app             │
│   AtlasDatabaseUser orders-reporting            Secrets: password + connection              │
│   Secrets: passwords + connection                                                           │
└─────────────┬───────────────────────────────────────────────────────────────────────────────┘
              │ one operator reads all of them and talks to Atlas using the platform's credentials
              v
Atlas project "Ownership Demo Project"
  ├─ cluster squad1-orders      tags: squad=squad1 subdomain=orders owner=squad1-leads
  └─ cluster squad2-invoicing   tags: squad=squad2 subdomain=invoicing owner=squad2-leads
```

Squads never hold Atlas credentials. They only create Kubernetes resources, and the operator uses the platform's credentials to act on them. In a real setup the squads' YAML lives in their own Git repository, is reviewed in a pull request, and is applied by a GitOps controller restricted to the squad's namespace. In this demo, `kubectl` impersonating the squad stands in for that controller.

## Which Atlas credentials does the operator use? The project secret

The operator can read Atlas credentials from two places ([docs](https://www.mongodb.com/docs/atlas/operator/current/configure-ak8so-access-to-atlas/)):

| Level | Where | Used for |
|---|---|---|
| Global | `mongodb-atlas-operator-api-key` in the operator's namespace | Every project that does not set its own secret (your quick-start project uses this) |
| **Project** | The Secret named by an `AtlasProject`'s `spec.connectionSecretRef.name` | That project, **and every `AtlasDeployment` and `AtlasDatabaseUser` that references the project** |

> **Two different meanings of "project level". Don't mix them up.**
> 1. **Where the operator finds the credential (Kubernetes):** a *project-level Secret reference*, set with the `AtlasProject`'s `connectionSecretRef`, versus the global operator secret. This is what the table above means and what this demo uses.
> 2. **How much the credential itself may do (Atlas):** an *organization-level* service account (can create projects, reaches every project in the organization) versus a *project-level* service account (can act only inside one project). The demo uses an **organization-level** service account, the one from `ATLAS_CLIENT_ID` and `ATLAS_CLIENT_SECRET` in `.env`. It has to be, because the demo creates the project.
>
> So in this demo the credential is referenced at project level but is organization-wide in power. To make the credential itself project-scoped, follow `../docs/PROJECT-LEVEL-CREDENTIALS.md`.

This demo uses the project level:
- `platform/03-project.yaml` sets `connectionSecretRef.name: ownership-atlas-credentials`, a Secret in `atlas-platform` created by the platform team.
- The squad manifests have no credentials at all. Their `projectRef` points at the platform's project, so they inherit that project's secret.
- Squads cannot read that Secret. RBAC gives them no access to `atlas-platform`.
- The global secret still exists on your cluster but is not used by this project.

When a squad applies its folder in scenarios 1 and 2, the script first prints this chain: the project's `connectionSecretRef`, and whether the squad can read it (it can't).

## What enforces what

The third scenario only works because three different layers each close a different door. RBAC alone is not enough.

| Layer | What it stops | Where |
|---|---|---|
| **RBAC** (`atlas-squad` role, bound per namespace) | Squad1 editing anything in squad2's namespace, in `atlas-platform`, or any `AtlasProject` | `platform/01-rbac.yaml` |
| **Admission policy** on `AtlasDeployment` | A squad naming a cluster outside its own prefix, missing `squad`, `subdomain` or `owner` tags, or using another project | `platform/02-guardrails.yaml` |
| **Admission policy** on `AtlasDatabaseUser` | Users without scopes, users scoped to someone else's clusters, and the broad admin roles | same file |
| **Atlas scopes** on database users | A user reaching other clusters in the shared project | `squad1/user-*.yaml`, `squad2/user-*.yaml` |

**Why RBAC alone is not enough:** RBAC protects Kubernetes objects, not the Atlas object behind them. Squad1 could create an `AtlasDeployment` in its *own* namespace whose Atlas cluster name is squad2's, and the operator would try to manage squad2's real cluster. The admission policy closes that by requiring the Atlas name to start with the namespace name.

## Before you start

- Docker Desktop Kubernetes (`docker-desktop` context), operator installed (`./quickstart/setup.sh`).
- `.env` with `ATLAS_ORG_ID` and credentials for the platform team: either `ATLAS_CLIENT_ID` and `ATLAS_CLIENT_SECRET` (service account, preferred) or `ATLAS_PUBLIC_KEY` and `ATLAS_PRIVATE_KEY`. See "Create the service account" in `../lifecycle-demo/LIFECYCLE-DEMO.md`. The account must be organization-level, because the demo creates a project.
- **Cost:** scenarios 1 and 2 each create a Flex cluster, a paid low-cost tier with a monthly cap. Check Atlas pricing and run the reset when you are done.
- Run `./ownership-demo/ownership.sh preflight`. It checks the operator, that admission policies are available (Kubernetes 1.30 or later) and that impersonation is allowed, and pre-pulls the `mongosh` image.

## Act 0: the platform team sets the stage

```
./ownership-demo/ownership.sh platform
```
Story: before any squad can start, the platform team puts the structure in place. Walk through what the script shows:
1. **Namespaces and RBAC:** one namespace per squad, and one role that lets a squad manage Atlas resources and Secrets only inside its own namespace. No `AtlasProject` and nothing in `atlas-platform`.
2. **Guardrails:** the two admission policies. Read the messages in the file out loud, because they appear later as the error messages squads see.
3. **Credentials:** a Secret in `atlas-platform`. This is the only place Atlas credentials live.
4. **The shared project** with its IP access list. Point out that this network policy applies to every squad's cluster, and that squads cannot change it.

The script ends with a table of what squad1 can and cannot do. Keep it on screen. Scenario 3 comes back to it.

## Scenario 1: squad1 creates its cluster and manages its assets

```
./ownership-demo/ownership.sh 1
```
Story: squad1 owns the orders subdomain. It needs a cluster and two database users, and it does not need to ask anyone.
- Everything in this step runs **as squad1**, so it is limited by RBAC. Say that out loud.
- Squad1 creates its own password Secrets (random passwords, never in Git).
- It applies its whole `squad1/` folder: one cluster named `squad1-orders` with the ownership tags, an app user with `readWrite` on the `orders` database, and a read-only reporting user. Both users are scoped to squad1's cluster.
- It waits for them to be ready, lists what it owns, and shows the tags on the Atlas cluster.
- It then uses its own app user to insert a document into its cluster. The connection Secret was generated by the operator in squad1's namespace.

Show the tags as Atlas holds them, read straight from the Atlas API and compared with the Kubernetes spec:
```
./ownership-demo/ownership.sh tags
```
Then open the cluster in the Atlas UI, in "Ownership Demo Project". **The tags are stored in Atlas (verified through the API), but whether and where the UI displays tags on a Flex cluster is unconfirmed.** If you can't see them in the UI, rely on `./ownership-demo/ownership.sh tags` or on `atlas clusters describe squad1-orders --projectId <id>` (after `atlas auth login`).

## Scenario 2: squad2 creates a separate cluster and its assets

```
./ownership-demo/ownership.sh 2
```
Story: squad2, a different team, does the same in its own namespace.
- Same steps as scenario 1 with its `squad2/` folder: cluster `squad2-invoicing`, tags for subdomain `invoicing`, and one app user.
- Both squads' clusters now sit in the same Atlas project and share the platform's network policy, but each has its own cluster, its own users and its own Kubernetes namespace.

```
./ownership-demo/ownership.sh status
```
shows both squads side by side.

## Scenario 3: squad1 tries to change squad2's cluster

```
./ownership-demo/ownership.sh 3
```
Story: squad1 decides squad2's cluster should be bigger and tries to move it to a Dedicated M10. **Yes, this fails when RBAC is set up correctly**, and the script shows exactly how:

| Step | What squad1 does | Result | What stops it |
|---|---|---|---|
| Control | Adds a tag to its own cluster | Allowed | |
| Attempt 1 | Applies a manifest changing squad2's cluster to M10 | `forbidden: User "squad1-dev" cannot get resource "atlasdeployments" ... in the namespace "squad2"` | RBAC |
| Attempt 1b | The same with `kubectl patch` | Forbidden | RBAC |
| Attempt 2 | Declares an `AtlasDeployment` in its own namespace that names `squad2-invoicing` | `Atlas cluster name "squad2-invoicing" must start with "squad1-"` | Admission policy |
| Attempt 3 | Creates a database user in its own namespace, scoped to squad2's cluster | `user scopes must be clusters that start with "squad1-"` | Admission policy |
| Attempt 4 | Edits the platform's shared project, for example to open the network | Forbidden | RBAC |
| Attempt 5 | Reads the Atlas credentials Secret | Forbidden | RBAC |
| Attempt 6 | Reads squad2's database Secrets | Forbidden | RBAC |

Talking points:
- Attempt 1 is the obvious route and RBAC handles it. Attempts 2 and 3 are the subtle ones: squad1 stays inside its own namespace, where RBAC says yes, and tries to reach squad2's Atlas objects indirectly. Only the admission policy catches them.
- Squad2's real path to a bigger cluster: squad2 changes its own manifest, through its own pull request, and the platform's guardrails apply to that too.
- By default the attempts use `--dry-run=server`. Authorization and the admission policies run in full, but nothing is stored. Set `LIVE=1` to run them for real. Only do that if you trust the guardrails are installed, because a missing policy would let attempt 2 or 3 reach Atlas.

### Run the attempts one at a time

Run these from the repository root, after `./ownership-demo/ownership.sh platform`. The alias makes every command run as squad1:

```
alias s1='kubectl --as=squad1-dev --as-group=squad1'
s1 auth whoami                      # shows the identity and group squad1 is acting as
```

Each command uses `--dry-run=server`, so nothing is stored. Expected output is under each one.

| # | Command | Expected result | Stopped by |
|---|---|---|---|
| Control | `s1 apply -f ownership-demo/attempts/0-own-cluster-change.yaml --dry-run=server` | `atlasdeployment.../squad1-orders ... (server dry run)` | Allowed |
| 1 | `s1 apply -f ownership-demo/attempts/1-squad2-tier-change.yaml --dry-run=server` | `forbidden: User "squad1-dev" cannot get resource "atlasdeployments" ... in the namespace "squad2"` | RBAC |
| 1b | `s1 patch atlasdeployment squad2-invoicing -n squad2 --type merge -p '{"spec":{"upgradeToDedicated":true}}' --dry-run=server` | `forbidden` (same reason) | RBAC |
| 2 | `s1 apply -f ownership-demo/attempts/2-claim-squad2-cluster.yaml --dry-run=server` | `denied request: Atlas cluster name "squad2-invoicing" must start with "squad1-" (your namespace)` | Admission policy |
| 3 | `s1 apply -f ownership-demo/attempts/3-user-on-squad2-cluster.yaml --dry-run=server` | `denied request: user scopes must be clusters that start with "squad1-" (your own clusters)` | Admission policy |
| 4 | `s1 apply -f ownership-demo/attempts/4-project-change.yaml --dry-run=server` | `forbidden: ... cannot get resource "atlasprojects" ... in the namespace "atlas-platform"` | RBAC |
| 5 | `s1 get secret ownership-atlas-credentials -n atlas-platform` | `forbidden` | RBAC |
| 6 | `s1 get secrets -n squad2` | `forbidden` | RBAC |

Quick permission checks, if you want to show the cause before the failure:
```
s1 auth can-i patch atlasdeployments -n squad2          # no
s1 auth can-i patch atlasdeployments -n squad1          # yes
s1 auth can-i get secrets -n atlas-platform             # no
s1 auth can-i create atlasprojects -n atlas-platform    # no
```

**Compare with what an administrator sees.** Attempts 2 and 3 are denied by the policy even for administrators, because admission policies apply to everyone. Attempts 1, 1b, 4, 5 and 6 would succeed as administrator, because RBAC is what stops squad1. Run an attempt without the `s1` alias to show this, for example `kubectl get secrets -n squad2`.

**Making an attempt real:** remove `--dry-run=server`. Attempts 1, 1b, 4, 5 and 6 are safe, because RBAC stops them before anything is stored. Attempts 2 and 3 are only safe while the guardrail policies exist. Check with `kubectl get validatingadmissionpolicies` first, because without them the operator would act on squad2's real cluster.

## What was verified and what was not

**Verified on a local cluster (no Atlas involved):**
- The RBAC table, attempts 1 to 6 and the control all produce the results above.
- The admission policies deny: wrong cluster name prefix, missing or mismatched tags, missing scopes, scopes on another squad's cluster, the `readWriteAnyDatabase` role. They accept correct Flex and Dedicated declarations.
- The same attempts, run first as admin by mistake, showed the admission policies also apply to administrators.

**Verified against Atlas (squad1, scenario 1):**
- The operator accepts a cross-namespace `projectRef`: `squad1-orders` became `Ready` in the `squad1` namespace using the project secret in `atlas-platform`.
- The generated connection Secrets (one per user) appear in the squad's own namespace.
- The cluster's tags (`squad`, `subdomain`, `owner`) are stored in Atlas, confirmed by reading the cluster from the Atlas API.
- A healthy, unchanged deployment is re-reconciled roughly every 10 minutes (seen in the operator logs).

**Not verified, so rehearse once:**
- Scenario 2 (squad2), and the `mongosh` connection test in each scenario.
- Whether and where the Atlas UI shows tags on a Flex cluster.
- How long a Flex cluster takes to become ready.
- The `mongodb/mongodb-community-server:latest` image is unpinned. Set `MONGOSH_IMAGE` to a tag you have tested.

## Limits to be honest about

- **A shared Atlas project is a shared network boundary.** The IP access list and private endpoints apply to all squads. Squads are separated by clusters, scoped users and RBAC, not by the network. If a squad needs its own network policy, it needs its own project.
- **Everyone with cluster-admin, or Atlas UI access, bypasses all of this.** The guardrails constrain squads, not administrators.
- **Cross-namespace references are the pattern MongoDB warns about** for multi-tenancy. This demo keeps it inside one trust boundary (one company, one platform team). Do not use it between separate customers or tenants.
- **Tags are required at admission, not enforced by Atlas.** Someone can still edit tags in the Atlas UI. The operator's continuous reconciliation should correct them, but confirm that in rehearsal if you depend on it.
- **The operator itself is powerful.** It holds the Atlas credentials and acts for every squad. Protect its namespace and its service account.
- **Squads can annotate their own resources**, for example with `atlas-resource-policy: delete` or `atlas-reconciliation-policy: skip`. Add a policy if that matters to you.
- **Guardrails to consider next:** an instance size ceiling per squad, an allowed regions list, and a limit on the number of clusters per squad.

## From demo to real GitOps

| In the demo | In production |
|---|---|
| `kubectl --as=squad1-dev --as-group=squad1` | A GitOps controller (for example Argo CD) restricted to the squad's namespace, for example with an Argo CD project that limits destination namespaces and resource kinds |
| Squad manifests in `ownership-demo/` | One folder or repository per squad, with code owners so only that squad can approve changes to its files |
| Random password Secrets created by the squad | An external secrets manager that creates the password Secrets |
| Platform manifests applied by hand | A separate platform repository, owned by the platform team |
| Tags `squad`, `subdomain`, `owner` | The same tags, used for cost allocation and incident routing |

## Reset

```
./ownership-demo/ownership.sh reset
```
This sets the delete annotation, deletes both squads' clusters and users and waits, deletes the project, then the three namespaces (the credentials Secret last, so the operator can still authenticate during cleanup), then the RBAC and policies. **Confirm in the Atlas UI that "Ownership Demo Project" is gone**, otherwise paid clusters keep running.

If the reset hangs, check `kubectl get atlasdeployment -A` and the operator logs (`kubectl logs -n mongodb-atlas-system deploy/mongodb-atlas-operator --tail=30`).

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `platform` stops at "not Ready" | The credentials are wrong, or your IP is not on the service account's API access list. Check `kubectl describe atlasproject ownership-project -n atlas-platform` |
| A squad's deployment never becomes ready | Look at its conditions: `kubectl describe atlasdeployment squad1-orders -n squad1`. A cross-namespace reference or credentials problem shows here |
| The `mongosh` step fails | The connection Secret may not exist yet, or the project's IP access list does not include your current IP |
| Squad apply fails with a policy message | That is the guardrail working. Fix the tags or the name in the manifest |
| `forbidden` for a squad on its own namespace | The namespace label or RoleBinding is missing. Re-run `./ownership-demo/ownership.sh platform` |
