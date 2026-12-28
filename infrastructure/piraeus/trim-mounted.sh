#!/usr/bin/env bash
set -Eeuo pipefail

case "${1:-}" in
  --check-only) mode=--check-only ;;
  --yes) mode=--yes ;;
  *) echo "Specify --yes or --check-only" >&2; exit 2 ;;
esac

export PIRAEUS_NAMESPACE="${PIRAEUS_NAMESPACE:-piraeus-datastore}"
controller=$(kubectl -n "$PIRAEUS_NAMESPACE" get pods \
  -l app.kubernetes.io/component=linstor-controller -o json |
  jq -er '[.items[] | select(.metadata.deletionTimestamp == null and
    any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
    | if length == 1 then .[0].metadata.name else error("expected one ready controller") end')
export LINSTOR_CONTROLLER_POD="$controller"

attachments=$(kubectl get volumeattachments -o json | jq -c '
  [.items[] | select(.spec.attacher == "linstor.csi.linbit.com" and .status.attached)
   | .spec.source.persistentVolumeName]')
claims=$(kubectl get pv -o json | jq -r --argjson attached "$attachments" '
  .items[] | select(.spec.csi.driver == "linstor.csi.linbit.com" and
    .status.phase == "Bound" and .spec.volumeMode == "Filesystem") |
  .metadata.name as $pv | select($attached | index($pv)) |
  [.spec.claimRef.namespace, .spec.claimRef.name] | @tsv' | sort)

[[ -n "$claims" ]] || { echo "No attached LINSTOR filesystems"; exit 0; }
script_dir=$(dirname "$0")
completed=0
failed=0
while IFS=$'\t' read -r namespace claim; do
  echo "Checking $namespace/$claim"
  # A separate process preserves errexit in the per-PVC safety checks.
  if bash "$script_dir/linstor-fstrim.sh" "$mode" -n "$namespace" "$claim" </dev/null; then
    completed=$((completed + 1))
  else
    echo "Trim failed for $namespace/$claim" >&2
    failed=$((failed + 1))
  fi
done <<<"$claims"
echo "LINSTOR trim completed=$completed failed=$failed"
[[ "$failed" == 0 ]]
