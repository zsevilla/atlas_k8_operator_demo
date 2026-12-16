# MongoDB Atlas Kubernetes Operator: Hands-on Demos

Two runnable demos for the [MongoDB Atlas Kubernetes Operator](https://www.mongodb.com/docs/atlas/operator/current/) (AKO), which manages Atlas projects, clusters and database users from Kubernetes custom resources. Both demos run on a local Docker Desktop Kubernetes cluster and create real Atlas resources.

> This is an unofficial community project, not affiliated with or endorsed by MongoDB. The demos create **billable Atlas resources**. Read [Cost and cleanup](#cost-and-cleanup) before running anything.

## The two demos

| | [Lifecycle demo](lifecycle-demo/LIFECYCLE-DEMO.md) | [Ownership demo](ownership-demo/OWNERSHIP-DEMO.md) |
|---|---|---|
| **Question it answers** | What does it look like to run a database through its life with AKO? | How do several teams each own a cluster safely, without holding Atlas credentials? |
| **Story** | One team's cluster: it starts small, grows, needs backups, and someone changes it by hand | A platform team sets the rules. Two squads each declare their own cluster in their own namespace |
| **Run with** | `./lifecycle-demo/demo.sh` | `./ownership-demo/ownership.sh` |

### 1. Lifecycle demo: four acts about one cluster

1. **Provisioning:** a project, a Flex cluster and a scoped database user come from three YAML files. The operator produces a connection Secret that apps can mount.
2. **Changing tier:** the cluster moves from Flex to a dedicated M10 by editing one resource (`upgradeToDedicated`). The data survives, and the demo proves it.
3. **Configuring backup:** a backup policy and schedule are added with Kubernetes resources.
4. **Drift handling:** someone changes the Atlas project by hand. The operator notices and puts it back, then you pause reconciliation on purpose with an annotation.

Why Flex and not a free cluster: the Atlas API rejects updates to free (M0) clusters, so they can't be upgraded by the operator. Flex to Dedicated is the supported path.

### 2. Ownership demo: platform team and squads

- **The platform team** owns the operator, the only Atlas credentials, the shared Atlas project with its network policy, and the guardrails (RBAC and admission policies).
- **Each squad** gets a Kubernetes namespace and a folder of YAML. It declares its own cluster and database users, and never sees an Atlas credential. Clusters carry `squad`, `subdomain` and `owner` tags in Atlas.

The three scenarios:
1. **Squad 1 creates its cluster** and the users inside it.
2. **Squad 2 creates a separate cluster** with its own users, in the same project.
3. **Squad 1 tries to change squad 2's cluster** and fails. RBAC blocks the obvious route. An admission policy blocks the subtle ones, such as declaring a resource in its own namespace that names squad 2's Atlas cluster.

Scenario 3 can be run entirely in `--dry-run=server` mode, so it can be demonstrated without changing anything.

## Prerequisites

- Docker Desktop with **Kubernetes enabled** (single-node `docker-desktop` context). The ownership demo needs Kubernetes 1.30 or later for admission policies.
- `kubectl`, `jq`, `curl`, `openssl` and `docker` on your PATH. The Atlas CLI is optional.
- An Atlas account where you can create projects and clusters. Attach billing if you want to run the lifecycle demo's upgrade to Dedicated.
- An **organization-level Atlas service account** ([how to create one](https://www.mongodb.com/docs/atlas/configure-api-access/?interface=atlas-ui&programmatic-access=service-account#create-a-service-account-for-an-organization)). Add the IP of your machine to its API access list. An API key with the Organization Project Creator role also works for the quickstart and the ownership demo.

## Quick start

```
cp .env.example .env          # then fill in .env (it is git-ignored)
./quickstart/setup.sh         # installs the operator and creates a small first cluster
./lifecycle-demo/demo.sh preflight
./ownership-demo/ownership.sh preflight
```

Then follow [LIFECYCLE-DEMO.md](lifecycle-demo/LIFECYCLE-DEMO.md) or [OWNERSHIP-DEMO.md](ownership-demo/OWNERSHIP-DEMO.md). Run every command from the repository root.

The scripts refuse to run unless the kubectl context is `docker-desktop`. To target another cluster deliberately, set `KUBE_CONTEXT=<context>`.

## Cost and cleanup

- The lifecycle demo creates a Flex cluster and then an **M10 dedicated cluster**. The ownership demo creates **two Flex clusters**. They are billed until deleted. Check current Atlas pricing.
- Clean up when you finish:
  ```
  ./lifecycle-demo/demo.sh reset
  ./ownership-demo/ownership.sh reset
  ```
- **Then confirm in the Atlas UI that the demo projects are gone** ("Fleet Demo Project" and "Ownership Demo Project"). By default the operator does **not** delete Atlas objects when you delete Kubernetes resources, so the demo manifests carry the annotation `mongodb.com/atlas-resource-policy: "delete"` to make the reset work. Do not copy that annotation onto real resources without thinking.
- The quickstart cluster (`Test Atlas Operator Project`) is not removed by either reset. Delete it yourself from Atlas, or with the same annotation, when you no longer need it.

## Status: what has been tested

| Area | Status |
|---|---|
| Quickstart install and first cluster | Run against Atlas |
| Ownership demo: platform setup, squad 1 cluster and users, cross-namespace project reference, tags stored in Atlas | Run against Atlas |
| Ownership demo: RBAC and admission policies (scenario 3 and the guardrails) | Tested on a local cluster, no Atlas involved |
| Ownership demo: squad 2 (scenario 2) | Same manifests as squad 1, not run against Atlas |
| Lifecycle demo: Flex provisioning and upgrade (acts 1 and 2) | Manifests validate. The earlier free-tier version failed at the upgrade, which is why Flex is used. Not run end to end |
| Lifecycle demo: backup and drift (acts 3 and 4) | Manifests validate. Not run against Atlas |
| Whether the Atlas UI displays tags on Flex clusters | Not confirmed. The tags are present in the Atlas API (`./ownership-demo/ownership.sh tags`) |

Rehearse each demo once before presenting it. The demo documents list the specific unverified behaviors.

## More reading

- [Operator vs Terraform](docs/OPERATOR-VS-TERRAFORM.md): what AKO can do compared with the Atlas Terraform provider, best practices, and deploying AKO with a domain-driven design.
- [Granular project-level credentials](docs/PROJECT-LEVEL-CREDENTIALS.md): how to give each Atlas project its own service account instead of one organization-wide credential.

## Repository layout

```
.
├── README.md
├── .env.example                    copy to .env (git-ignored) and fill in
├── quickstart/                     install the operator and create a first cluster
│   ├── setup.sh
│   └── manifests.yaml
├── lifecycle-demo/                 demo 1: provision, change tier, backup, drift
│   ├── LIFECYCLE-DEMO.md
│   ├── demo.sh
│   └── 01-provision.yaml, 02-upgrade.yaml, 03-backup.yaml
├── ownership-demo/                 demo 2: platform team and squads
│   ├── OWNERSHIP-DEMO.md
│   ├── ownership.sh
│   ├── platform/                   namespaces, RBAC, guardrails, shared project
│   ├── squad1/, squad2/            one folder per squad
│   └── attempts/                   what squad 1 tries in scenario 3
└── docs/
    ├── OPERATOR-VS-TERRAFORM.md
    └── PROJECT-LEVEL-CREDENTIALS.md
```

## License

No license has been chosen yet. Add a `LICENSE` file before publishing.
