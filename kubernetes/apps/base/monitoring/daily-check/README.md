# monitoring/daily-check

Daily cluster health check CronJob. Runs once per day, checks ~15 things,
emails a report via Gmail SMTP, and pings healthchecks.io for dead-man-switch
coverage (so missing email is also noticed).

## Architecture

```
                ┌─────────────────────────┐
   08:00 Taipei │ K8s CronJob (alpine)    │
   (00:00 UTC)  │  alpine + bash + msmtp  │
   ─────────────│  + kubectl + curl + jq  │
                └────────┬──────────┬─────┘
                         │          │
       Gmail SMTP STARTTLS 587      │ HTTPS GET
                         │          │
                         ▼          ▼
            jiahdadm@gmail.com   hc-ping.com/<uuid>
            ferry133@gmail.com    (3-day grace; if no ping
                                   arrives, hc emails you)
```

Per cluster:
- One CronJob runs in the cluster against itself (in-cluster `ServiceAccount`)
- Email goes to a comma-separated list (`NOTIFY_EMAIL_TO`)
- A healthchecks.io ping URL acts as the dead-man switch — its absence is itself an alert

No cross-cluster checks. Each cluster is self-contained for operability.

## What it checks (36 items)

> **Adding a check? The table below is machine-checked.** `scripts/check-row-numbers-resolve.sh` asserts that this legend and the `# N.` section headers in `app/configmap.yaml` define exactly the same set of labels, that no label is defined twice on either side, that every `check N` / `row N` cited anywhere in the repo resolves here, and that no comment in that file *resembles* a section header without being one. The last part exists because `# 17a.` was indented two spaces deeper than the pattern expected and stayed invisible for months while the guard reported everything resolvable (ferry133/jg-base#118, #121). **The report itself never prints these numbers** — it prints the name — so a number is only ever as useful as this table.

| # | Check | FAIL condition |
|---|---|---|
| 0 | Purge ghost pods | Never fails — housekeeping, reported as `ok` either way (`Purged N ghost pod(s)` or `No ghost pods`). Deletes terminal-phase pods owned by a Job so the later pod rows are not counting corpses. It runs first for that reason. |
| 1 | Nodes Ready | Any node not in `Ready` |
| 2 | Flux Kustomizations | Any non-`Ready=True` **and not suspended**. A suspended one that is not Ready is a *warning*, not a failure: suspension freezes whatever Ready it last wrote, so no reconcile will ever clear it and reporting it as live is an alarm that can never go off. One that has never reconciled has no conditions and counts as neither (ferry133/jg-base#29). |
| 3 | HelmReleases | Any non-`Ready=True` |
| 4 | Pod state | Any pod not in `Running`/`Completed`/`Succeeded` |
| 5 | Pod restarts (last 24h) | Any pod that restarted within the last 24h (warning; recency-based, not lifetime total) |
| 6 | PVCs | Any not `Bound` |
| 7 | Postgres backup | Last `postgres-backup-*` Job status not `Complete` (if `db` ns exists) |
| 8 | Postgres pod | Deployment `postgres` not ReadyReplicas=1 (if exists) |
| 9 | TLS certificates | Any cert <14 days from expiry (warning) |
| 10 | Warning events | >20 Warning events in last hour (warning) |
| 11 | Cloudflare tunnel pods | Any not `Running` |
| 12 | External endpoint probes | Optional; resolves each name over DoH and probes the **public** address with `curl --resolve`. `fail` if there is no public record or it answers non-2xx/3xx; `skip` if no public resolver is reachable or the record is RFC1918. ⚠️ **External names with a backend you expect to answer** — two ways to get a permanent red from a correctly configured cluster: an internal-only name such as `echo-int.<domain>` has no public record by design, and a name whose workload is scaled to zero answers HTTP 503 (measured 2026-08-29: `cc.jiahd.cc` and `cc.janncot.com`, both fully valid at the DNS layer — public A record, Cloudflare-proxied — and only the probe separates them). Neither is a fault; both would be reported as one (if `ENDPOINTS_TO_PROBE` set) |
| 13 | NAS reachability | NFS port 2049 not reachable (if `NAS_SERVER` set) |
| 14 | Node resource pressure | CPU >80% or Memory >85% (warning) |
| 15 | Flux GitRepository sources | Any non-`Ready=True` + DiskPressure conditions |
| 16 | LoadBalancer address assignment | Any Service of `type: LoadBalancer` left without an address. The message carries the unsatisfied names plus a hint, because the usual cause is a pool that cannot serve the request rather than a broken Service. |
| 17 | Discovered LAN addresses | `warn`, never `fail`: the discovered pool is empty (its consumer stays `<pending>`), or the address was **reselected** — LAN clients still holding the old one need to be told. `ok` also covers "pool present but unused", with the reason spelled out rather than left as a bare green (that message is the one ferry133/jg-base#104 found was being dropped). The partition between the two pools is row 17a, not this one. |
| 17a | LAN address partition | The only `fail` in the 17 family: the `serviceSelectors` on `pool-discovered` / `pool-discovered-external` are no longer keeping the two apart, so the external address can land on the shared pool. ⚠️ A partition it **cannot observe** is reported as `warn` saying *"this is not a pass, it is a missing measurement"* — deliberately not `ok`. Prints both holders when it holds, so "the partition is intact" and "nothing is using either address" are different lines. |
| 18 | LAN resolves internal names | `warn`, never `fail`: the internal name did not resolve through this node's ordinary path, or resolved to an address outside the expected pool. **Three distinct `skip` reasons** — `SECRET_DOMAIN` unset or `dig` missing, nodes that resolve through a public resolver (so a node cannot stand in for a LAN client), and `NODE_DNS_PATH` unset (so it is not known whether this node's path is the LAN's). The three are deliberately separate: a node that is not LAN-like cannot answer this question, and saying so is not the same as passing. |
| 19 | Off-site backup freshness | The sender's side. `fail` when a configured backup has **never** completed, or when the last success is stale; `warn` when late, or when the completion time cannot be parsed, or when `BACKUP_R2_BUCKET` is unset — **`warn` and not silence**, because "backed up by other means" is not visible from here and so cannot be reported as healthy. Pairs with row 21, which reads the destination instead. |
| 20 | Off-site backup coverage | **Which databases**, not merely whether the job ran. Reads `configmap/offsite-backup-status`: `fail` when a declared database is missing from the dump or the status says it failed; `warn` when the status cannot be read or its timestamp cannot be parsed. ferry133/jg-base#85: the subject is the union of *declared label* **or** the `*-backup` name, so a CronJob named outside the convention stops being invisible. ⚠️ The status object's own second write is logged since ferry133/jg-base#117 — before that, a successful upload and one that never ran produced the same log. |
| 21 | Off-site backup destination | Reads the destination back rather than the sender: lists `s3://$BACKUP_R2_BUCKET/$CLUSTER_NAME/` and asserts the newest object is recent. `fail` if the prefix is empty or the newest object is >48h old, `warn` at >26h, and **`skip` whenever the listing itself did not succeed** — unreachable endpoint, rejected key, or a credential scoped to `PutObject` only. That separation is the point (ferry133/jg-base#49): checks 19 (`Off-site backup freshness`) and 20 (`Off-site backup coverage`) are both source-side, so an object deleted after upload, a bucket repointed elsewhere, or a replication chain that never ran all render as a healthy backup line. Needs `BACKUP_R2_ENDPOINT` / `_ACCESS_KEY_ID` / `_SECRET_ACCESS_KEY` in addition to `_BUCKET`; silent when the bucket is unset |
| 22 | Stalled provisioning tickets | `warn`, never `fail` (factory-agent 3.8): a provisioning ticket open longer than the stall threshold. `ok` prints how many are in progress, so "none stalled" and "none at all" are different lines rather than the same green. |
| 23 | base `im` image pin | Is the pinned digest what is actually **running**? `warn` (never `fail`) when the spec has slipped back to a mutable tag, when the spec's pins disagree, or when a pod runs a digest that is not the pinned one — #66's shape, which every other row on the report reads green through. The row applies only to the base HR's instance, and **which instance this is cannot be read off the Deployment**: `helm.toolkit.fluxcd.io/name` is the HelmRelease name, `im` in both handover states. It is resolved in two hops — Deployment → its HelmRelease → that HR's `kustomize.toolkit.fluxcd.io/name` (`claude-code-im` = migrated, anything else = pre-handover or foreign). The four ways of not measuring each print a different reason, and `skip` is never `ok`. ⚠️ **From 2026-09-06 (`05dc6b7`) to 2026-09-14 (#108) this row measured nothing on any cluster**: the gate compared the HelmRelease-name label against `claude-code-im`, which is a *Kustomization* name, so it could not come out false. Reports from that window show `➖ im owned by 'im', pre-handover` — treat those as no reading, not as a benign skip |
| 25 | GitHub token expiry | The `jg-base.jiahd.cc/github-token-expires` annotation, same thresholds and wording as row 24 and `warn` only. A separate row because this credential's weakness is its own: **a fine-grained PAT has no key id**, so it can only be matched by name and expiry in the GitHub UI, and the row says that in its own output (ferry133/jg-base#99) |
| 26 | kubectl version skew | `warn`, never `fail`: the `kubectl` this container is about to run is more than one minor from the API server, which is what Kubernetes supports. Prints **both** versions even when it passes — "compatible" without the numbers cannot be checked by whoever reads the report, and this row exists because a number went unwatched (Alpine v3.20 ships kubectl 1.30.9; jg-jiahd's server was measured at v1.36.0 on 2026-09-22 — six minors, with nothing anywhere able to say so). ⚠️ It asks the **binary**, not a manifest and not the image's `ops-toolchain.json`: that file is a record written at build time, and a binary replaced in a later layer leaves it reporting the old number while still reading like a reading (ferry133/jg-base#130, ferry133/k8scc#17). Three distinct `skip` reasons: no kubectl on PATH, the API could not be reached for its version, or a major.minor that would not parse from either side |
| 24 | Omni SA key expiry | Every Deployment/StatefulSet annotated `jg-base.jiahd.cc/omni-sa-key-expires` (im and factory, rendered from `*_SA_KEY_EXPIRES` in cluster-secrets). `warn` when the recorded date is past or under 30 days away, and **never `fail`**: FAIL_COUNT gates the dead-man ping, and an expired key breaks talos-mcp or factory, not the cluster (the rule rows 22 and 23 state). The text separates expired, under 7 days (reissue now) and under 30 (schedule the reissue), and every row prints the date it compared. **It reads the date recorded at issuance, not the key** — daily-check reads no Secrets by design — so a revoked key, or a malformed one with a future date, reads green, and the row says that in its own output (ferry133/fleet-ops#11). `skip` when no workload records a date; a key held without one is invisible here |
| 27 | Cilium backends vs EndpointSlice | Per node: execs `cilium-dbg service list -o json` in each Cilium agent and compares every ClusterIP service's active backends with the API's ready EndpointSlice addresses (only the node's own endpoints when `internalTrafficPolicy: Local`). A difference must hold across two reads ~10 s apart. `fail` when an agent has a backend the API does not — traffic to it is dropped, which is what black-holed a third of DNS on jg-jiahd `.21` while every API object read healthy (ferry133/jg-jiahd#5, ferry133/jg-base#159); `warn` when an agent only lacks ready backends; `skip` naming each node not measured (exec refused, `cilium-dbg` missing or its output not a JSON list, EndpointSlices unreadable, or nothing in common to compare). The population is the agent's own list, not chosen service names. ⚠️ Costs `pods/exec` in kube-system for the daily-check ServiceAccount (`daily-check-cilium-exec`, chosen by ferry133 on #159) |
| 28 | Tenant isolation | Structure, not impersonation (`can-i --as` answers about the caller under Omni, and `impersonate` would itself be the escalation): reads ClusterRoleBindings, RoleBindings, Namespaces labelled `jg.tenant`, and PVCs. `fail` when a ClusterRoleBinding names a tenant ServiceAccount (`flux-system/tenant-*`), a RoleBinding naming one points anywhere but ClusterRole `tenant-admin`, a tenant namespace binds `admin`/`edit`/`cluster-admin`, or a tenant namespace has no PSA `enforce` label or is `privileged` without `jg.tenant-privileged=granted`; `warn` when tenant namespaces hold PVCs (tenant data is outside the off-site backup by design); `ok` lists the tenants and **names those privileged by grant** every day without raising anything; `skip` with no tenants, or when a read was refused ("no RBAC read permission" is not clean). Fleet-ops root `standalone-app-repos` 2.3, sub-change `tenant-isolation-baseline` §4 |
| 29 | Envoy xDS connection | Reads each Envoy Gateway proxy's own gauge `envoy_control_plane_connected_state` from its `metrics` container port (`/stats/prometheus`, pod IP), for every Running pod labelled `app.kubernetes.io/managed-by=envoy-gateway` in any namespace. `fail` when a proxy reads 0 on two reads ~10 s apart: it has lost xDS and is serving frozen config, so the next backend change breaks its routes (#193: four jg-jiahd proxies sat disconnected ~27 h until a linebot rollout broke). A 0 that recovers on the re-read is a reconnect, not an outage. `skip` naming the pod when it declares no `metrics` port, does not answer, or reports no gauge — unless another proxy already failed, because red outranks not-measured; `skip` with no proxies. ferry133/jg-base#199 |
| 30 | Tenant route admission | Behaviour, where row 28 reads structure: in the first tenant namespace by name, a server-side **dry-run** create of an HTTPRoute for `probe.<tenant>.<domain>` (must be accepted) and one for `probe.<domain>` (must be refused by `tenant-httproute-hostnames`). `fail` when the compliant probe is refused by the policy — with `no params found` that is kube-apiserver's ConfigMap param informer stuck (#205, jg-jcc2 2026-10-21): every tenant route is refused, recovery is restarting kube-apiserver on every control-plane node, not recreating the policy — or when the outside probe is admitted (the bound is not enforced); `ok` names the tenant probed; `skip` with no tenants, no `SECRET_DOMAIN`, an RBAC refusal, or any error that is not the policy. The Job's `create` on httproutes is held to dry-runs by `tenant-admission/daily-check-dry-run-only.yaml` |
| 31 | netdev-mcp sidecar | Only where im runs the `im/netdev` overlay (a UniFi console is recorded); `skip` elsewhere. Reads `kubectl logs -c netdev-mcp` of the newest running im pod: the sidecar's `netdev-mcp: ` startup readings (printed once, at container start — the row names when) and its stdout audit JSON lines within 24 h (or since the container started, said so). `fail` when the sidecar is declared but not running, the reader credential is missing, the controller version is unreadable (the reader cannot reach it, root D4), or any `revert-failed` audit line falls in the window (root D6); `warn` when the controller version changed since the last run (warned **once**, then it is the baseline), is not reported, or the baseline could not be read or written; `skip` when logs are unreadable or the startup readings have rotated away. `ok` names the version, the operator state (absent = reader-only, a legitimate state), whether write tools are registered, the phase counts and how many tokens went ahead with `fac_witness: unmeasured`. The baseline lives in ConfigMap `monitoring/daily-check-state` (`ssa: IfNotPresent`; the row's only write, get+patch on that one name). ⚠️ Costs `pods/log` in claudecode for the daily-check ServiceAccount (`daily-check-netdev-logs`): RBAC cannot pin the container, so it can read `app`'s and talos-mcp's logs too (ferry133/jg-base#222) |
| 32 | App state on NFS | Lists every PVC whose `storageClassName` is a class with an NFS provisioner (read off the StorageClasses; a class-less PVC is judged too, because admission writes the default into it). `fail` when one is not covered by the allowlist, which is in the row: `namespace/name-glob|reason` entries, with the count pinned by `NFS_ALLOW_PINNED`. A count that differs from its pin, or an entry with no reason, is `fail` too, and `scripts/check-nfs-app-state-row.sh` fails CI. Static PVs (`storageClassName: ""`, the existing NAS shares) are exempt by construction. `warn` when StorageClasses or PVCs cannot be listed; `skip` when no class has an NFS provisioner. Rule: ferry133 2026-11-01 (app state on the block tier). ferry133/jg-base#239 |
| 33 | im chamber | Only where im carries the `im/chamber` component; `skip` elsewhere. Reads two status lines the image prints on its own (format: k8scc v1, jg-base#248): `chamber-status` from `kubectl logs -c chamber-bridge` and `chamber-verify-status` from `kubectl logs -c app`, of the newest running im pod. The bridge's newest line is not judged alone: among the lines still fresh, the newest clean one (server ok, room names read) is judged, and the message counts the lines in the tail that were not clean, so a link that drops for a beat is seen and does not decide the verdict by the second the job ran. The result is the worst reading. `fail`: the bridge is declared but not running; `server=unreachable` or `refused` on every fresh line; `rooms` is not exactly `cust-<CLUSTER_NAME>`; `sshkeygen=missing`; `mode=deliver` with `online=no`. `warn`: `mode=unconfigured` (attached, Secret `im-chamber` absent or incomplete); `signers=0`; `chamber-watch` said it did not start. `skip`: a status line absent or older than 3 × its own `interval` + 300 s; any field that reads `unmeasured`; logs unreadable. In observe mode `online=no` is the design and is not judged. The row cannot tell "never attached" from "came off", and `signers=<n>` says the list is readable, not that a signature was verified. Uses row 31's `pods/log` grant; no `exec`. Guard: `scripts/check-chamber-row.sh` (#248) |
| 34 | Longhorn volume backups | Asks Longhorn, not the CronJob: row 6 reads `daily-backup`'s last success, and Longhorn's recurring job exits 0 when every volume fails — on jg-jiahd that hid about seven weeks with no Longhorn backup (ferry133/jg-base#299). `fail` when BackupTarget `default` has a URL and `status.available` is not true, or when an **attached** volume in a backup RecurringJob's group has no `Completed` Backup or a newest one older than 48h, naming namespace/PVC; `warn` at >26h, an unparseable time, or a volume with no backup that was created under 26h ago (the nightly job may not have reached it yet, ferry133/jg-base#301). When the target's message carries `mount.nfs`'s own words, the report starts there, so the cause survives the 200-character cut. Detached volumes are listed and not counted (Longhorn skips them). `skip` when Longhorn is not installed, no target is configured, or a target exists with no backup RecurringJob (the off state in `storage/longhorn/backup-ks.yaml`). `warn`, "measured nothing", when any `longhorn.io` list cannot be read |

> ⚠️ **This table is behind the script.** It documents 1–15 and 21; the script
> also carries **16** (LoadBalancer address assignment), **17** (discovered LAN
> addresses), **18** (can the LAN still resolve internal names), **19**
> (off-site backup freshness), **20** (off-site backup coverage) and **22**
> (stalled provisioning tickets), none of which appear here. The numbers in
> rows 1–15 are this table's own and no longer line up with the script's
> comments either. Until that is reconciled, `app/configmap.yaml` is the source
> of truth — a table that is silently partial reads exactly like a complete one.

Four outcomes, not three:
- `❌ FAIL` — broken state needing investigation
- `⚠️ WARN` — degraded or trending toward failure
- `✅ OK` — all clear
- `➖ NOT MEASURED` — the check could not be evaluated here (a gate is unset, a
  tool is missing, the question does not apply to this cluster). It raises no
  alarm and gates nothing. It exists because with only three levels this state
  has nowhere to go but silence, and a check that emitted no row reads exactly
  like one that passed. The `Counts:` line reports it separately for the same
  reason — it used to be folded into the OK tally.

## Email format

**Subject**: `[<cluster_name>] Daily Health Check — YYYY-MM-DD <status>`

Status tag examples:
- `✅ OK` — no issues
- `⚠️ 2 WARN` — only warnings
- `❌ 1 FAIL` — one failure
- `❌ 3 FAIL, 1 WARN` — mixed

**Body** (plain text):
```
Cluster:  <cluster_name>
Time:     2026-05-30 08:00 CST
Result:   <status>
Counts:   <N> FAIL, <N> WARN, <N> OK

=== Summary ===
  ✅ Nodes Ready
  ✅ Flux Kustomizations all Ready
  ❌ Postgres backup — Last job status: Failed, time: 2026-05-29T18:00:00Z
  ...

=== Issue Details ===
  [FAIL] Postgres backup: ...
  [WARN] Pods restarted in last 24h: ...
```

## Enable on a new cluster

This is a **base app** (since 2026-08-07): the CronJob is installed on every
cluster with no `extras:` entry needed. What is still per-cluster is *where the
report goes* — until the SMTP fields below are set, each run stops immediately
with a "not configured" log line on stderr and sends nothing.

> ⚠️ **An unconfigured run exits 78 and its Job is `Failed`, on purpose**
> (2026-09-19, ferry133/jg-base#112, routed from fleet-ops#13). Until then the
> branch exited 0, so the Job read `Complete 1/1` and **the only watcher's
> absence looked exactly like a healthy cluster** — `jg-jcc1` ran from creation
> to discovery with zero successful off-site backups behind that green.
>
> It has to be the exit status, because on an unconfigured cluster every other
> channel is gated on the same operator action: the email on the four SMTP
> fields, the dead-man ping on `daily_check_healthchecks_ping_url`, all five one
> `default('')` apart in `jg-cluster-template`. Such a cluster was never
> registered on healthchecks.io, so nothing there could go red. **Two defences
> sharing a premise are one defence.** The exit status needs no `cluster.yaml`
> value and no extra RBAC.
>
> **A failing ROW still exits 0.** Job status answers only "did this run get its
> result to somewhere a person can see", never "is this cluster healthy" —
> otherwise a red would fly every day over clusters that are merely unhappy, and
> #6's lesson applies: a check that fires on every run gets switched off. What
> separates this red from that one is that action clears it — fill in the four
> fields and it goes away. Guard: `scripts/check-unconfigured-exits-nonzero.sh`.
> 78 is `sysexits.h` `EX_CONFIG`, so "unconfigured" stays distinguishable from a
> crash without reading the log.

> ⚠️ **A configured run whose report did not reach anyone exits 75 and pings
> `/fail`** (2026-09-19, ferry133/jg-base#114). Until then a failed `msmtp` left
> one line on stderr, and the run went on to send a **success** dead-man ping
> and exit 0 — so on the day the mail broke, every outside channel said the
> cluster was fine. That is worse than #112's silence: #112's cluster was never
> registered on healthchecks.io and could neither go red nor green, while this
> one actively emits "I am well".
>
> **Two mechanisms, deliberately on different premises** — two defences sharing
> one are a single defence:
>
> | | needs | covers |
> |---|---|---|
> | `/fail` ping | `daily_check_healthchecks_ping_url` | keeps history, so it outlives the Job's `ttlSecondsAfterFinished: 86400` |
> | exit 75 | nothing | **SMTP set, ping URL unset** — reachable, because `default('')` does not bind the five `daily_check_*` fields together |
>
> **A mailer outage never enters `FAIL_COUNT`.** `FAIL_COUNT` says "this cluster
> is unhealthy" and gates the dead-man; fold the two together and neither stays
> answerable — a silent mailer would read as a sick cluster, and a sick cluster
> whose mail worked would be indistinguishable from it. Exit codes: `0`
> delivered (**including with failing rows** — the report carries that verdict),
> `75` `EX_TEMPFAIL` configured but undelivered, `78` `EX_CONFIG` never
> configured. Guard: `scripts/check-mail-failure-is-visible.sh`.

1. **jg-base** — already provides the app (this directory)

2. **jg-cluster-template** — already declares the fields in `cluster.schema.cue`
   and `cluster-secrets.sops.yaml.j2`

3. **Per-user repo** (`cluster.yaml`):
   ```yaml
   # ── monitoring/daily-check ────────────────────────────────────────────────
   daily_check_smtp_username: "you@gmail.com"
   daily_check_smtp_password: "16char-gmail-app-password"  # no spaces
   daily_check_smtp_from: "you@gmail.com"
   daily_check_notify_email_to: "you@gmail.com,backup@gmail.com"  # comma list
   daily_check_healthchecks_ping_url: "https://hc-ping.com/<uuid>"
   # Optional:
   # daily_check_endpoints: "https://app1.example.com https://app2.example.com"
   ```

4. Run `task configure --yes`, commit (per-user repo), push.

5. Manually trigger to verify (see [Operations](#operations) below).

## Secret provisioning

### Gmail App Password

1. Enable 2-Step Verification on the sending Gmail account.
2. Generate at https://myaccount.google.com/apppasswords
   - Choose **Mail** as app, name it (e.g. `k8s-daily-check`).
3. The 16-character output is displayed with spaces every 4 chars; either form
   works for Gmail SMTP, but **store without spaces** in `cluster.yaml` for
   cleanliness.
4. The password ends up in the encrypted `cluster-secrets.sops.yaml` as
   `DAILY_CHECK_SMTP_PASSWORD` → Flux substitutes it into the `daily-check-config`
   Secret → CronJob reads it as env `SMTP_PASSWORD` → script writes it into
   `/tmp/msmtp/msmtprc`.

### Healthchecks.io ping URL

1. Free tier at https://healthchecks.io (up to 20 checks per project).
2. Create one check **per cluster**:
   - Name: e.g. `jg-jiahd-daily`
   - Schedule: **Simple** → period `1 day`, grace `6 hours`
3. Copy the ping URL: `https://hc-ping.com/<uuid>`
4. Optional: configure healthchecks.io notification to email/Slack/Telegram when
   pings are missed.

The CronJob pings:
- `<url>/fail` when any FAIL detected → healthchecks.io shows as **Down**
- `<url>` (root) on full OK → healthchecks.io shows as **Up**

If neither arrives within grace, healthchecks.io itself sends a notification.

## Operations

### Manual trigger (testing)

```sh
# jg-jiahd
KUBECONFIG=~/coding/jg-jiahd/kubeconfig-sa \
  kubectl -n monitoring create job daily-check-manual-$(date +%s) \
    --from=cronjob/daily-check

# jcom
KUBECONFIG=~/coding/jcom/kubeconfig \
  kubectl -n monitoring create job daily-check-manual-$(date +%s) \
    --from=cronjob/daily-check
```

Watch:
```sh
kubectl -n monitoring get pods -l job-name=daily-check-manual-<id> -w
kubectl -n monitoring logs -l job-name=daily-check-manual-<id> --tail=80
```

A run takes ~30–60 seconds (10 s for `apk add` + tool download + ~20 s for
checks + SMTP).

### Change schedule

Edit `cronjob.yaml` `spec.schedule`. The current value `0 0 * * *` UTC =
08:00 Asia/Taipei. Common alternatives:
- Twice daily: `0 0,12 * * *` (08:00 and 20:00 Taipei)
- Every 6h: `0 */6 * * *`

The CronJob `spec.timeZone` is set to `Etc/UTC`; change if you want the cron
expression interpreted in your local TZ instead.

### Disable temporarily

Suspend without removing manifests:
```sh
kubectl -n monitoring patch cronjob daily-check --type merge -p '{"spec":{"suspend":true}}'
```

To re-enable: `"suspend":false` (or remove the field; Flux will reset on next sync).

### Disable on a cluster

There is no per-cluster opt-out any more — this is a base app. To stop the
reports, either clear the `daily_check_*` fields in the per-user `cluster.yaml`
(each run then exits 0 without sending) or suspend the CronJob as above.
The `monitoring` namespace is owned by `cluster-apps-base` and carries
`kustomize.toolkit.fluxcd.io/prune: disabled`, so it is never auto-removed.

## Troubleshooting

### "exec /scripts/run-check.sh: no such file or directory"

Alpine has no `bash` by default; the script needs it. The CronJob `command`
wrapper installs bash via `apk` then `exec`s the script. If you customized the
command and dropped this, restore from `cronjob.yaml`.

### "envsubst error: variable substitution failed: bad substitution"

The `daily-check-script` ConfigMap contains shell `${VAR:-default}` patterns
that look like Flux postBuild substitution targets. The ConfigMap has the
annotation `kustomize.toolkit.fluxcd.io/substitute: disabled` which tells Flux
to skip envsubst on this resource. Don't remove that annotation.

### `.stringData.<FIELD>: expected string, got int` / `got true`

Kustomize emits minimal quoting, so the quotes around a `${VAR}` placeholder do
not survive `kustomize build`. Whatever Flux substitutes in is then re-typed by
the YAML parser, and `stringData` only accepts strings — so the API server
rejects **the entire Secret**, which means daily-check does not deploy at all:
no checks, and no dead-man ping either. The failure looks like "the mail stopped
arriving", which is the same thing a dead cluster looks like.

Measured, so you do not have to re-derive it: `!!str`, single quotes and block
scalars are all normalised away by kustomize too. Only the value can fix this.

- `587` → int. `SMTP_PORT` is hardcoded to `"587"` in `secret.yaml`.
- `true` / `false` → bool. This took out `NODE_DNS_IS_LAN`, which is why the
  variable is now `NODE_DNS_PATH` with the values `lan` / `public` (#16).
- `yes` / `no` / `on` / `off` are YAML 1.1 booleans as well. `~` and `null` are
  null. An empty value is null too, and that one *is* tolerated — it lands as an
  empty string — but do not rely on it for anything else.

So: hardcode it, or choose a value domain that no YAML parser can read as
anything but a string. `FACTORY_STALL_HOURS` is the one still on the first
strategy — it defaults to empty and the real default lives in
`run-check.sh`'s `${FACTORY_STALL_HOURS:-48}`, which is safe only for as long as
no cluster actually sets it.

### Email not arriving

1. Check pod logs: look for `smtpstatus=250` (success) vs. error messages.
2. Common Gmail SMTP failures:
   - `535 5.7.8 Username and Password not accepted` — wrong App Password or
     2FA disabled. Regenerate the App Password.
   - `534 5.7.14` — Google blocked the sign-in. Check the security alert in
     the Gmail account and approve.
3. Check the receiving inbox's spam folder.
4. SPF/DKIM: Gmail SMTP signs outgoing mail; should not be filtered.

### Healthchecks.io not receiving pings

1. Verify the URL is correct in `cluster-secrets` (decrypt to check):
   ```sh
   SOPS_AGE_KEY_FILE=./age.key sops -d kubernetes/components/sops/cluster-secrets.sops.yaml | \
     grep HEALTHCHECKS
   ```
2. Check pod log — script prints `Pinged /fail`, `Ping OK`, or `Ping failed`.
3. Cluster egress firewall — `hc-ping.com` resolves to Cloudflare; the cluster
   must allow HTTPS egress to general internet.

### Pod stuck in `Pending`

PodSecurity warnings about `allowPrivilegeEscalation`, `capabilities`, and
`runAsNonRoot` are **warnings only** — they don't block scheduling. If the
namespace's `pod-security.kubernetes.io/enforce` label is `restricted`, the
pod would fail. To run with `apk add` you need root, so the namespace can't
use `restricted enforce`. Default `monitoring` namespace has no PSA label,
which inherits the cluster default (usually `baseline` or `restricted` only as
warning).

## Customization

### Add a new check

In `configmap.yaml`, inside `run-check.sh`, add a new block following the
existing pattern:

```bash
# 16. Your check name
RESULT=$(your-check-command 2>/dev/null || echo "")
if [[ -z "$RESULT" ]]; then
  record ok "Your check name"
else
  record fail "Your check name" "<details>"
  # or:  record warn "..." "..."
fi
```

The `record` function takes 3 args: severity (`ok|warn|fail`), name, detail.
It appends to both `SUMMARY` (one-line per check) and `DETAILS` (only for
warn/fail) and increments `FAIL_COUNT`/`WARN_COUNT`.

If your check needs new RBAC, extend `rbac.yaml` `ClusterRole.rules`.

If your check needs a new env var, add to:
1. `cluster.schema.cue` in `jg-cluster-template` (optional field)
2. `cluster-secrets.sops.yaml.j2` in `jg-cluster-template` (Jinja2 var)
3. `secret.yaml` in this extra (Flux substitution placeholder)
4. The script (read from env)

Per-cluster value goes into per-user `cluster.yaml` + `task configure --yes`.

### Add external endpoint probes

Set `daily_check_endpoints` in per-user `cluster.yaml`:
```yaml
daily_check_endpoints: "https://app1.example.com https://app2.example.com"
```
Space-separated. Each URL is HEAD-probed with `curl -ksI -w '%{http_code}'`,
fails on non-2xx/3xx codes.

## File layout

```
kubernetes/apps/base/monitoring/
├── kustomization.yaml             (namespace.yaml + daily-check/ks.yaml)
├── namespace.yaml                 (monitoring namespace; prune: disabled)
└── daily-check/
    ├── README.md                  (this file)
    ├── ks.yaml                    (three Flux Kustomizations: daily-check, targetNamespace=monitoring;
    │                               daily-check-cilium-exec and daily-check-netdev-logs, NO targetNamespace)
    ├── kube-system/               (row 27's pods/exec Role + RoleBinding — kept out of app/,
    │                               whose targetNamespace would move them to monitoring, #173)
    ├── claudecode/                (rows 31 and 33's pods/log Role + RoleBinding — out of app/ for the
    │                               same reason; Kustomization daily-check-netdev-logs)
    └── app/
        ├── kustomization.yaml     (resource list)
        ├── rbac.yaml              (SA + ClusterRole + ClusterRoleBinding, and two one-object Roles)
        ├── state.yaml             (daily-check-state: row 31's baseline, created once by Flux)
        ├── secret.yaml            (daily-check-config; Flux substitutes vars)
        ├── configmap.yaml         (run-check.sh + msmtprc.template)
        └── cronjob.yaml           (the CronJob itself)
```

## Security notes

- **Gmail App Password** is stored encrypted via SOPS in `cluster-secrets`;
  Flux decrypts in-cluster and substitutes into the `daily-check-config`
  Secret. Rotate via per-user `cluster.yaml` → `task configure` → push.
- **ServiceAccount RBAC** is read-only across the listed resource kinds.
  No write/delete verbs. The CronJob cannot modify cluster state.
- The container does `apk add` at runtime (alpine package install). This
  requires root inside the container but does not affect the host (Talos +
  unprivileged container). If you prefer no-runtime-install, build a custom
  image with bash, msmtp, kubectl, curl, jq baked in and point `image:` at it.
- `msmtp` config is written to `/tmp/msmtp/msmtprc` with mode `0600`; the
  pod is single-purpose and ephemeral, so leak surface is minimal.
- Endpoint probes use `curl -k` (skip TLS verify) since they may target
  internal hostnames with private CAs. Externally-only endpoints are still
  safe to probe; remove `-k` in the script if you need strict verification.
