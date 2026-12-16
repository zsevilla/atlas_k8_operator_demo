# Atlas Kubernetes Operator Demo: The Life of a Fleet Telemetry Database

A four-act demo told as one story. A team starts on the low-cost Flex tier, outgrows it, proves it can recover its data, and then finds out what happens when someone changes things by hand. Everything happens through Kubernetes YAML. Nobody opens the Atlas console to change anything.

| Act | Story | What it shows |
|---|---|---|
| 1 | "Day 1: a new team gets a sandbox" | Provisioning a project, cluster and scoped user, and getting a connection secret |
| 2 | "Week 6: traffic grows" | Changing the cluster tier by editing one resource, with the data surviving |
| 3 | "Month 3: the auditors ask about backups" | Configuring Cloud Backup with a policy and schedule |
| 4 | "Someone changes it by hand" | Drift handling: the operator corrects a manual change, and can be paused on purpose |

Files in this folder: `01-provision.yaml`, `02-upgrade.yaml`, `03-backup.yaml`, and the helper `demo.sh`. Run every command from the repository root.

## Before you start

**Prerequisites** (already set up in this repo):
- Docker Desktop Kubernetes running, with kubectl context `docker-desktop`
- The operator installed (`./quickstart/setup.sh`)
- `.env` filled in: `DB_USER_PASSWORD` and `ATLAS_ORG_ID` are used by the demo, plus `ATLAS_CLIENT_ID` and `ATLAS_CLIENT_SECRET` from the service account below

**Create the service account (one time):**

The demo authenticates to Atlas with an Atlas **service account** rather than an API key. MongoDB [recommends service accounts](https://www.mongodb.com/docs/atlas/operator/current/ak8so-service-accounts/) for new deployments because they use short-lived tokens that the operator refreshes automatically.

1. In the Atlas UI, create an **organization-level** service account (Organization > Access Manager > Applications > Service Accounts, or follow [the Atlas guide](https://www.mongodb.com/docs/atlas/configure-api-access/?interface=atlas-ui&programmatic-access=service-account#create-a-service-account-for-an-organization)). You need the Organization Owner role to do this.
2. Give it a role that can create projects and clusters. **Organization Project Creator**, the same as for an API key, is a reasonable starting point. The docs page doesn't list the service account roles, so confirm this (unverified). Use an organization-level account rather than a project-level one, because the demo creates its own project.
3. Add the egress IP of your machine to the service account's **API access list**. This is required, as for API keys. Without it, requests fail.
4. Copy the `clientId` and `clientSecret`. The secret can't be retrieved later.
5. Put them in `.env`:
   ```
   ATLAS_CLIENT_ID=mdb_sa_id_...
   ATLAS_CLIENT_SECRET=mdb_sa_sk_...
   ```

How the demo uses it: `./lifecycle-demo/demo.sh 1` creates a Secret `fleet-sa-connection` in the `fleet-demo` namespace (keys `orgId`, `clientId`, `clientSecret`, plus the label `atlas.mongodb.com/type=credentials`). The demo's `AtlasProject` references it with `spec.connectionSecretRef.name`, and its deployment and user inherit it through the project. Your quick-start resources are unaffected, because they still use the global API key secret in `mongodb-atlas-system`.

Things to know:
- **Expiry:** service account secrets expire, with a maximum lifetime of one year. Atlas raises an alert before expiry. To rotate, update `clientSecret` in the Kubernetes Secret. No restart is needed.
- **Token Secret:** the operator creates its own access-token Secret. Don't edit or delete it by hand.
- **Reset:** `./lifecycle-demo/demo.sh reset` deletes the project's Atlas objects first and the namespace (with the service account Secret) last, so the operator still has credentials while it cleans up.
- **Rehearse once with your own service account.** The same service account mechanism has been verified in the ownership demo, but this demo's own steps have not been run end to end.

**Cost and time (check before presenting):**
- Acts 2 and 3 run an **M10**, which is a paid Atlas cluster billed per hour while it exists. Run the reset when you are done. Check current Atlas pricing for the amount.
- Atlas needs a few minutes to move from Flex to M10, and a few more to delete clusters. These timings are untested. **Rehearse once** and note the real timings.

**Open questions to confirm in a rehearsal:**
- Act 1 uses a **Flex** cluster, not a free M0. The first rehearsal showed the Atlas API rejects any update to an M0 (`TENANT_CLUSTER_UPDATE_UNSUPPORTED`: "Cannot update a M0/M2/M5 cluster through the public API"), so an M0 can't be upgraded by the operator. Flex to Dedicated is the supported route ([docs](https://www.mongodb.com/docs/atlas/operator/current/flex-to-dedicated-migration/)).
- Flex is a paid tier with a small monthly cap. Check Atlas pricing, and note that Dedicated clusters need billing enabled on the organization.
- The Flex path has not been run end to end. Rehearse it once.

**Warm up (2 minutes before the audience arrives):**
```
./lifecycle-demo/demo.sh preflight
```
This checks the operator is running and pre-pulls the `mongosh` image so nothing waits on a download. Keep these open in separate terminals:
- Terminal A: the demo commands
- Terminal B: `./lifecycle-demo/demo.sh watch`
- Browser: the Atlas UI (project list)

---

## Act 1: "A new team gets a sandbox"

**Story:** The fleet team wants a database for a telemetry prototype. They don't need a ticket and they don't need Atlas access. They need a YAML file.

**Run:**
```
./lifecycle-demo/demo.sh 1
```
The script shows `01-provision.yaml` and then applies it. Walk through the file while it applies:

1. **`AtlasProject`:** a project is created, and our IP is allowed in. Point out the annotation `atlas-resource-policy: delete`. It is only there so the demo can clean up after itself. By default the operator never deletes Atlas objects.
2. **`AtlasDeployment`:** a Flex cluster on AWS `US_EAST_1`, configured with `flexSpec`.
3. **`AtlasDatabaseUser`:** the user can only write to the `fleet` database, and `scopes` limits it to this one cluster. Say plainly that this is not `readWriteAnyDatabase`.

**Show the result:**
```
./lifecycle-demo/demo.sh status
```
Expected: `AtlasProject`, `AtlasDeployment` and `AtlasDatabaseUser` all show `READY True`. Switch to the Atlas UI and refresh to show "Fleet Demo Project" with the `fleet-telemetry` cluster.

**Show the connection secret.** The script printed its name when it finished.
```
kubectl get secrets -n fleet-demo
```
Narrate: "The app team doesn't copy a connection string from a web page. It's already a Kubernetes Secret, and their pods mount it."

**Use it. Insert a document:**
```
./lifecycle-demo/demo.sh write
```
Expected output: `inserted`. This runs `mongosh` from a throwaway pod using the generated secret.

> The helper passes the connection string as a command argument to a short-lived pod. That is fine for a demo, but not how an application should receive credentials. Real workloads should mount the secret.

---

## Act 2: "Traffic grows"

**Story:** Six weeks later the prototype is a real service and Flex is too small. In a console workflow someone clicks through an upgrade. Here the change is a diff.

**Show the diff before applying:**
```
diff lifecycle-demo/01-provision.yaml lifecycle-demo/02-upgrade.yaml
```
Point out the two changes to the deployment: `flexSpec` is replaced by a full `deploymentSpec` (AWS, `M10`, `priority: 7`), and `upgradeToDedicated: true` is added. The deployment name stays the same. Nothing else changes: same project, same user, same data.

**Apply:**
```
./lifecycle-demo/demo.sh 2
```
Look at Terminal B (`watch`). The deployment's state moves away from `IDLE` while Atlas works, then returns to `IDLE` and `Ready`. Fill the wait with these talking points:
- The operator sees that the spec no longer matches what Atlas reports, and makes the API calls.
- In Atlas UI, the cluster page shows the tier changing.
- Compare with Terraform: this is the same idea as an apply, but the operator keeps checking after you walk away.

**Prove nothing was lost, once the deployment is ready again:**
```
./lifecycle-demo/demo.sh read
```
Expected: `vehicles: 1` and the `VEH-001` document from Act 1.

> If the connection fails right after the upgrade, wait a minute and retry. The connection string may change while Atlas moves hosts. Rerun `./lifecycle-demo/demo.sh read`, which looks up the secret fresh each time.

**Optional extension:** change `M10` to `M20` in `lifecycle-demo/02-upgrade.yaml`, apply with `./lifecycle-demo/demo.sh 2`, and show that tier changes are now the same one-line edit. This costs more per hour and adds waiting time, so only do it if you have the time.

**After the upgrade:** the operator's docs say to remove the `upgradeToDedicated` flag once the migration finishes. Act 3's manifest doesn't include it, so applying Act 3 does that.

**Fallback if the upgrade fails:** run the reset below, change `lifecycle-demo/01-provision.yaml` to the M10 `deploymentSpec` from `lifecycle-demo/02-upgrade.yaml` (no `flexSpec`), and present Act 2 as "M10 to M20" instead, using the optional extension above.

---

## Act 3: "The auditors ask about backups"

**Story:** The service is in production. Compliance wants backups with defined retention, and wants to know they're not a manual setting somebody can forget.

**Show the three resources before applying:**
```
cat lifecycle-demo/03-backup.yaml
```
Explain the three pieces:
1. **`AtlasBackupPolicy`:** what to keep. Hourly every 6 hours for 2 days, daily for 7 days, weekly for 4 weeks. The policy is reusable across clusters.
2. **`AtlasBackupSchedule`:** when snapshots run (02:00 UTC) and the restore window. It points to the policy.
3. **`AtlasDeployment`:** the same cluster, now with `backupEnabled: true` and a `backupRef` to the schedule.

**Apply:**
```
./lifecycle-demo/demo.sh 3
```

**Show the result:**
```
./lifecycle-demo/demo.sh status
```
Then in the Atlas UI, open the cluster and its **Backup** tab. It should show Cloud Backup enabled with the policy items. Atlas typically takes a first snapshot shortly after backup is enabled, but the timing is unconfirmed, so check it in rehearsal and don't promise a snapshot in the room unless you have seen it.

**Land the point:**
- Backups now live in Git with the app. A pull request changes retention, and review applies to it.
- The operator keeps Atlas aligned with the manifest. If someone changes the policy in the UI, expect the operator to restore the manifest's version at its next reconcile (confirm in rehearsal if you plan to show this live).
- Cloud Backup needs M10 or larger, which is why it comes after Act 2. The backup field description in the CRD says so: "Applicable only for M10+ deployments".

---

## Act 4: "Someone changes it by hand"

**Story:** It's a Friday and someone with Atlas access "just quickly" adds an IP to the project's access list in the UI. Nobody reviews it and nothing is in Git. With a console-managed setup, that stays until somebody notices. Here the operator keeps comparing Atlas with the manifest, so the manual change doesn't last.

This act works on the project's IP access list, which is quick to change and visible in the UI. It needs the project from Act 1 and can run after any of the other acts.

**Set the scene.** Show what Kubernetes says the access list should be, and what Atlas has:
```
./lifecycle-demo/demo.sh ipcheck
```
Both lists should show just your demo machine's IP. (If the `atlas` CLI isn't logged in, the script tells you to check the Atlas UI instead.) Open Atlas UI > the project > **Network Access** in a browser tab.

**Start the log view** in Terminal B (replacing `watch`):
```
./lifecycle-demo/demo.sh logs
```
This follows only the operator's lines for the demo project.

**Make the out-of-band change.** In the Atlas UI, Network Access, add an entry by hand:
- IP: `203.0.113.10/32` (a documentation address, safe to use)
- Comment: `added by hand`

Run `./lifecycle-demo/demo.sh ipcheck` again. Atlas now has two entries and Kubernetes still wants one. This is the drift.

**Watch it get corrected.** The operator should notice the difference at its next reconcile and remove the extra entry. Narrate while you wait, and refresh the Network Access page. The entry should disappear, and `ipcheck` should match again.

> How long this takes is unmeasured, and it is unconfirmed that the operator removes entries it doesn't know about. Both need a rehearsal. If you don't want to wait, run `./lifecycle-demo/demo.sh nudge`. It restarts the operator, which reconciles everything on startup. It affects every project this operator manages, including your quick-start one, for a few seconds.

**If the extra entry is not removed in rehearsal,** the operator is only adding what you declare and ignoring the rest. Then use the opposite drift: delete the declared entry (your own IP) in the UI and watch the operator add it back. Say so honestly in the demo if that is the behavior you see.

**The break-glass beat.** Sometimes a person needs to change something by hand without being overwritten, for example during an incident. The operator has an annotation for that. Pause reconciliation on the project:
```
./lifecycle-demo/demo.sh pause
```
This sets `mongodb.com/atlas-reconciliation-policy: "skip"`. Add the extra IP in the UI again, wait, and show with `ipcheck` that it stays. The operator is no longer correcting it. Then resume:
```
./lifecycle-demo/demo.sh resume
```
The extra entry should be removed again (nudge if needed). Land the point: the operator can be paused deliberately and visibly, with an annotation that is itself in the cluster and can be audited.

**Talking points:**
- This is what "automatic and continuous" means in practice. Terraform would notice the same drift only at the next `plan` or `apply`, so the extra IP would sit there until then.
- The pause annotation is a safety valve, but it must be removed afterwards. A forgotten `skip` means Git no longer controls that resource. Consider an alert on resources that carry it.
- Drift correction only covers what the manifest declares. Be explicit about your configuration.

**Clean up** if you didn't already: run `./lifecycle-demo/demo.sh resume`, then confirm in the UI that `203.0.113.10/32` is gone. The reset also removes the pause annotation first, because a paused project would ignore the deletion.

---

## Reset

A tier change is one-way (a Dedicated cluster can't go back to Flex), so the reset is a full teardown. After that you can run the demo from Act 1 again.

```
./lifecycle-demo/demo.sh reset
```
What it does:
1. Sets `atlas-resource-policy: delete` on the demo project, cluster and user. This matters: with the operator's default deletion protection, deleting a Kubernetes resource leaves the Atlas object in place.
2. Deletes the deployment and waits, since Atlas takes minutes to remove a cluster.
3. Deletes the user, backup schedule, backup policy and project.
4. Deletes the `fleet-demo` namespace, which also removes the password secret.

**Verify the reset:**
```
kubectl get ns fleet-demo          # should say NotFound
```
Also check the Atlas UI: "Fleet Demo Project" should be gone from the project list. This is the check that matters, because a Kubernetes-only delete would leave a billing M10 running.

**Reset does not touch** the operator, its credentials secret, or the quick-start resources (`my-project`, `my-atlas-cluster`, `my-database-user` in the `default` namespace).

**If the reset hangs:**
```
kubectl get atlasdeployment -n fleet-demo -o yaml | grep -A5 conditions
kubectl logs -n mongodb-atlas-system deploy/mongodb-atlas-operator --tail=30
```
Common causes: the deployment is still being removed in Atlas (wait), or the project can't be deleted while a cluster is still present (the script deletes in the right order, so wait for the deployment). As a last resort, delete the project in the Atlas UI and remove the stuck finalizer from the Kubernetes resource:
```
kubectl patch atlasproject fleet-project -n fleet-demo --type=merge -p '{"metadata":{"finalizers":null}}'
```
Only do this after confirming the Atlas side is gone, otherwise you leave an orphan behind.

**Doing a quick re-run:** to repeat the demo for another audience, run `reset`, wait for it to finish, then start at Act 1. To save time, you can start the reset of one environment while presenting from a second set of names. This is not set up here, and would need a copy of the manifests with different names.

## Presenter checklist

- [ ] `./lifecycle-demo/demo.sh preflight` passes
- [ ] Atlas UI open on the organization's project list
- [ ] Terminal B running `./lifecycle-demo/demo.sh watch` (switch to `./lifecycle-demo/demo.sh logs` for Act 4)
- [ ] You know your rehearsed timings for Act 2, for the Act 4 drift correction, and for reset
- [ ] Before the reset, the project is not paused (`./lifecycle-demo/demo.sh resume`)
- [ ] After the demo: `./lifecycle-demo/demo.sh reset`, then confirm the project is gone in Atlas

## Why the demo is built this way

| Choice | Reason |
|---|---|
| One story, three acts | Each act builds on the previous one, so the audience sees a lifecycle rather than three isolated features |
| Flex tier first | Cheap to start, and it makes the upgrade in Act 2 a real "we outgrew it" moment. A free M0 can't be used because the API won't upgrade it |
| Document inserted in Act 1 and read in Act 2 | Shows the tier change keeps the data, which is what the audience will worry about |
| Drift last | It needs a working project and is the strongest contrast with Terraform, so it works as the finale |
| Backups after the upgrade | Cloud Backup requires M10 or larger |
| Separate namespace and project | The reset can delete everything without touching the quick-start resources |
| Delete-policy annotations | By default the operator never deletes Atlas objects, so without them reset would leave billing resources behind |
