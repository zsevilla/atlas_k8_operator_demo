# Granular Project-Level Credentials with the Atlas Kubernetes Operator

How to give each Atlas project its own service account, instead of one set of credentials for everything. Use this when you decide that a single shared credential is too broad.

Related: [the ownership demo](../ownership-demo/OWNERSHIP-DEMO.md) (the platform and squad model this builds on) and [the lifecycle demo](../lifecycle-demo/LIFECYCLE-DEMO.md), which already references one project-level Secret (an organization-level service account).

> **Status of this guide.** The Atlas Kubernetes Operator (AKO) mechanics come from the [official docs](https://www.mongodb.com/docs/atlas/operator/current/ak8so-service-accounts/) and from the CRDs of operator v2.19. Steps marked **(unverified)** have not been run against Atlas. Test them on a throwaway project first.

## 1. When to go granular

| Boundary | Credentials | Good for | Cost of this choice |
|---|---|---|---|
| **One shared project** (the ownership demo) | One project secret | Small number of squads that can share one network policy | A leaked credential reaches every squad's clusters |
| **Project per domain** | One project-level service account per domain | Domains with different network policy, compliance or owners; squads inside a domain share them | More projects, more secrets to rotate |
| **Project per squad** | One project-level service account per squad's project | Squads that need their own network policy, private endpoints, maintenance window or encryption key, or the smallest possible blast radius | The most projects and secrets. Cross-squad sharing needs explicit work |

A project-level service account can act only inside its own project. That is the whole point of going granular: a leaked credential damages one project.

## 2. How the operator picks credentials

Per the [docs](https://www.mongodb.com/docs/atlas/operator/current/configure-ak8so-access-to-atlas/), resolution happens at the `AtlasProject`:

```
AtlasProject.spec.connectionSecretRef  ──set──>  use that Secret for the project
        │                                          and for every AtlasDeployment / AtlasDatabaseUser
        └──not set──>  global Secret (mongodb-atlas-operator-api-key in the operator namespace)
                       that references the project
```

- `AtlasDeployment` and `AtlasDatabaseUser` have no credentials of their own when they use `projectRef`. They inherit from the project they name.
- The Secret defaults to the **same namespace as the `AtlasProject`**. The CRD also has `spec.connectionSecretRef.namespace` if you want it elsewhere.
- So going granular means creating more `AtlasProject` resources, each with its own `connectionSecretRef`. Squads keep using `projectRef` exactly as before.

## 3. Procedure

### Step 1: Decide the boundaries and where things live

Recommended, to keep credentials away from squads:
- **Put every `AtlasProject` and its credentials Secret in the platform namespace** (`atlas-platform` in the demo). Squads cannot read that namespace.
- **Do not put a project Secret in a squad's namespace.** The squad role lets squads read Secrets in their own namespace, so they could read the credentials.
- Name projects predictably, for example `<squad>-project`, so a guardrail can check them (step 7).

### Step 2: Make sure the project exists

A project-level service account is created *inside* an existing project, and it cannot create projects. So the project has to exist first. Pick one:

| Route | How | Notes |
|---|---|---|
| **A. Bootstrap, then hand over** | Create the `AtlasProject` with the **organization-level** credentials (global secret or an org-level service account). Then create the project-level service account (step 3) and switch `connectionSecretRef` (step 5). | Needs the org-level credentials only during creation. Changing the secret on an existing project **(unverified)**; test it. |
| **B. Project created elsewhere** | Create the project in the Atlas UI or with Terraform. Then create an `AtlasProject` resource whose `spec.name` matches it. | The operator looks projects up by name (visible in operator logs as `groups/byName/<name>`), so it is expected to adopt an existing project **(unverified for project-level credentials)**. See the operator docs on importing projects first. |

Route B keeps the organization-level credentials out of the cluster entirely, which is the strongest option for the granular model.

### Step 3: Create the project-level service account in Atlas

1. In the Atlas UI, open the project, then **Access Manager** and **Service Accounts** (see [Create a Service Account in a Project](https://www.mongodb.com/docs/atlas/configure-api-access/?interface=atlas-ui&programmatic-access=service-account#create-a-service-account-in-a-project)). You need the **Project Owner** role to create it.
2. Choose a role for the account. The operator docs list **Project Owner** as the requirement for API keys working with an existing project. The service account page doesn't list its roles, so treat Project Owner as the starting point **(unverified)** and try to narrow it (for example to a cluster-management role) while testing. If the operator reports a permission error, widen it.
3. Set a secret lifetime. Service account secrets **expire**, with a maximum of one year. Put the expiry date in your team calendar. Atlas also raises an alert before expiry.
4. Add the egress IP of the operator to the service account's **API access list**. Without it the Atlas API rejects requests, as for API keys.
5. Copy the `clientId` and `clientSecret`. The secret can't be retrieved again.

### Step 4: Create the Secret in the platform namespace

```
kubectl create secret generic squad1-atlas-credentials \
  --from-literal="orgId=<org id>" \
  --from-literal="clientId=<client id>" \
  --from-literal="clientSecret=<client secret>" \
  -n atlas-platform

kubectl label secret squad1-atlas-credentials atlas.mongodb.com/type=credentials -n atlas-platform
```

The label is required. In production, have an external secrets manager create this Secret instead of typing it.

### Step 5: Create the AtlasProject that uses it

```yaml
apiVersion: atlas.mongodb.com/v1
kind: AtlasProject
metadata:
  name: squad1-project
  namespace: atlas-platform
spec:
  name: Squad1 Orders          # for route B this must match the existing Atlas project
  connectionSecretRef:
    name: squad1-atlas-credentials
  projectIpAccessList:
    - ipAddress: "<your IP>"
      comment: "Platform-managed"
```

Repeat per project, each with its own Secret. Use `cidrBlock` for ranges and `ipAddress` for single IPs.

### Step 6: Point the squad at its project

Only the `projectRef` changes in the squad's manifests. No credentials appear:

```yaml
spec:
  projectRef:
    name: squad1-project
    namespace: atlas-platform
```

The squad's RBAC does not change.

### Step 7: Update the guardrail so squads can only use their own project

In `platform/02-guardrails.yaml`, replace the two rules that pin the project to `ownership-project` (one in each policy) with a rule tying the project to the namespace:

```yaml
- expression: "object.spec.projectRef.namespace == 'atlas-platform' && object.spec.projectRef.name == object.metadata.namespace + '-project'"
  message: "use your squad's own project in atlas-platform (<namespace>-project)"
```

This stops squad1 from pointing its resources at squad2's project, which would otherwise make the operator use squad2's credentials on squad1's behalf. Keep the other rules (cluster name prefix, tags, scopes) if several squads share one project (project per domain). With a project per squad they are still harmless defence in depth. This CEL rule is adapted from the working ones, but this exact rule is untested, so test it with `--dry-run=server`.

### Step 8: Verify

```
kubectl get atlasproject -n atlas-platform                       # READY should be True
kubectl get atlasproject squad1-project -n atlas-platform \
  -o jsonpath='{.status.conditions}'                             # look for a Ready condition and any error reason
kubectl --as=squad1-dev --as-group=squad1 auth can-i get secret/squad1-atlas-credentials -n atlas-platform   # no
kubectl logs -n mongodb-atlas-system deploy/mongodb-atlas-operator --tail=30 | grep -iE '401|403|NOT_IN_GROUP'
```

- A `401` or `NOT_IN_GROUP` in the logs means the credentials are wrong, the service account isn't in the project, or the IP isn't on its access list.
- Then have the squad apply its folder and check that its `AtlasDeployment` becomes `Ready`.

### Step 9: Rotate before expiry

1. In Atlas, create a new secret for the service account.
2. Update the Kubernetes Secret with the new `clientSecret`:
   ```
   kubectl create secret generic squad1-atlas-credentials \
     --from-literal="orgId=<org id>" --from-literal="clientId=<client id>" \
     --from-literal="clientSecret=<new secret>" \
     -n atlas-platform --dry-run=client -o yaml | kubectl apply -f -
   kubectl label secret squad1-atlas-credentials atlas.mongodb.com/type=credentials -n atlas-platform --overwrite
   ```
3. The operator picks it up on its next reconcile. No restart is needed, per the docs.
4. Delete the old secret in Atlas once the project shows `Ready` again.
5. Don't edit or delete the access-token Secret the operator creates. It manages that itself.

With one service account per project, rotation multiplies. Script it, and alert on the expiry dates.

## 4. Migrating the ownership demo from one shared project to one per squad

| File | Change |
|---|---|
| `platform/03-project.yaml` | Replace the single project with one `AtlasProject` per squad (`squad1-project`, `squad2-project`), each with its own `connectionSecretRef` |
| `ownership.sh` (`platform` step) | Create one credentials Secret per project instead of `ownership-atlas-credentials` (needs one service account per project in `.env`) |
| `squad1/*.yaml`, `squad2/*.yaml` | Change `projectRef.name` to the squad's own project |
| `platform/02-guardrails.yaml` | Replace the project rule as in step 7 |
| `ownership.sh` (`reset`) | Delete both projects |

These changes are not included in the repository.

## 5. Another option: credentials on the deployment itself

The `AtlasDeployment` CRD (operator v2.19) has two other fields: `externalProjectRef` (the Atlas project ID) and `connectionSecret` (a Secret name), as an alternative to `projectRef`. That lets a deployment work with an Atlas project without an `AtlasProject` resource in Kubernetes, with credentials set per deployment.

| | `projectRef` (this guide) | `externalProjectRef` + `connectionSecret` |
|---|---|---|
| Atlas project managed in Kubernetes | Yes | No (you manage it elsewhere, for example Terraform) |
| Where credentials live | In the project's Secret, in the platform namespace | A Secret the deployment names, which is expected to be in the deployment's own namespace **(unverified)** |
| Can the squad read the credentials | No | Probably yes, because squads can read Secrets in their own namespace |

This option is untested, and it is unchecked whether `AtlasDatabaseUser` has the same fields. It undoes the "squads never hold credentials" property unless you restrict Secret access another way, so use it only if you accept that.

## 6. Limits and pitfalls

- **A project-level service account can't create projects.** Plan the bootstrap (step 2).
- **Every service account needs the operator's egress IP on its access list.** A new project means a new list to maintain.
- **Secrets expire** (one year at most), and there is one per project.
- **Keep project secrets out of squad namespaces.** If a squad can read the Secret, the guardrails around it no longer matter.
- **The guardrail on `projectRef` is essential.** Without it, a squad could name another squad's project and use that project's credentials.
- **Cross-namespace references remain the pattern MongoDB warns about** for multi-tenancy. Keep this model inside one trust boundary.
- **The operator can read every Secret you create.** Granular credentials limit what a leaked credential can do. They don't limit the operator itself.
- **Not yet verified:** a squad namespace using a project secret from `atlas-platform`, switching an existing project's `connectionSecretRef`, adopting a pre-existing project by name, and the minimum Atlas role for a project-level service account.

## 7. Checklist

- [ ] Boundaries decided: shared, per domain, or per squad
- [ ] Project exists (bootstrap route chosen)
- [ ] Project-level service account created with a role, an expiry date and the operator's IP on its access list
- [ ] Secret in the platform namespace, labelled `atlas.mongodb.com/type=credentials`
- [ ] `AtlasProject` with `connectionSecretRef`, `Ready` is `True`
- [ ] Squad manifests point at the right project and contain no credentials
- [ ] Guardrail restricts each squad to its own project
- [ ] Squad cannot read the Secret (`auth can-i` says `no`)
- [ ] Rotation date in the calendar for every service account
