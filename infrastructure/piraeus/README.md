# Weekly LINSTOR trim

The `linstor-fstrim` CronJob runs Wednesdays at 04:20 America/New_York.
It processes attached LINSTOR filesystem claims one at a time. Detached claims
stay unmounted. Failed checks skip that claim and fail the Job at the end.
Overlapping schedules and automatic retries are disabled.

Run the same discovery and safety checks from the repository root without
issuing FITRIM.

```sh
bash infrastructure/piraeus/trim-mounted.sh --check-only
```

For a single interactive trim, use the local LINSTOR kubectl plugin.

```sh
tools/linstor-fstrim.sh -n o11y storage-mimir-compactor-0
```

The scheduled job uses the controller's LINSTOR CLI and the existing
satellite and CSI containers. Its service account can read volume metadata
cluster-wide and execute commands in pods in `piraeus-datastore`, including
privileged containers. Treat the job image, scripts and service account as
privileged. To pause future runs, set `spec.suspend: true` in
`trim-cronjob.yaml` through Flux. This leaves active Jobs running.

In Grafana Explore, select Loki and query the per-claim results.

```logql
{namespace="piraeus-datastore", container="trim"} |= "event=linstor_trim" | logfmt
```

`reclaimed_kib` sums allocation changes across replicas. `pool_gain_kib`
measures all activity in the affected pools. Both can lag or reflect concurrent
writes. FITRIM reports filesystem ranges submitted for discard, including
space that may already be unallocated. Check the final Job status for errors.
