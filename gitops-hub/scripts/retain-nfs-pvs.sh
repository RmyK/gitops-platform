#!/usr/bin/env bash
# Switches the NFS PVs of the hub tools to Retain.
#
# The NFS StorageClass has reclaimPolicy: Delete: deleting a PVC (kubectl delete
# pvc, namespace deletion) makes the CSI driver destroy the backing volume,
# data included. This script patches the PVs concerned to Retain. The patch is
# on the PV, a cluster object absent from Git: ArgoCD does not overwrite it.
#
# Scope: only the PVs of the targeted StorageClass whose PVC lives in one of
# the listed namespaces. It is the cluster's default StorageClass: the
# namespace filter avoids touching other teams' volumes.
#
# Idempotent: only the PVs still in Delete are patched.
# Dry-run by default, --apply to act.
#
# Usage:
#   scripts/retain-nfs-pvs.sh            # shows what would be done
#   scripts/retain-nfs-pvs.sh --apply    # patches
#
# Overrides through environment variables:
#   STORAGE_CLASS (default: nfs-backup)
#   NAMESPACES    (default: "openbao sonarqube flagsmith")
#
# Prerequisites: kubectl, with patch rights on PersistentVolumes
# (the admin user, not hub-deployer).

set -euo pipefail

STORAGE_CLASS="${STORAGE_CLASS:-nfs-backup}"
NAMESPACES="${NAMESPACES:-openbao sonarqube flagsmith}"
APPLY=false

case "${1:-}" in
  --apply) APPLY=true ;;
  "") ;;
  -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "Unknown option: $1 (expected: --apply or nothing)" >&2; exit 2 ;;
esac

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }

echo "Context     : $(kubectl config current-context)"
echo "StorageClass: ${STORAGE_CLASS}"
echo "Namespaces  : ${NAMESPACES}"
if $APPLY; then echo "Mode        : APPLY"; else echo "Mode        : dry-run (--apply to act)"; fi
echo

# One line per PV: name, StorageClass, reclaimPolicy, phase, PVC namespace, PVC name.
# custom-columns rather than jq, to depend on kubectl only.
pvs=$(kubectl get pv --no-headers -o custom-columns='NAME:.metadata.name,SC:.spec.storageClassName,POLICY:.spec.persistentVolumeReclaimPolicy,PHASE:.status.phase,NS:.spec.claimRef.namespace,PVC:.spec.claimRef.name')

found=0 to_patch=0 patched=0 failed=0

while read -r name sc policy phase ns pvc; do
  [[ -z "${name:-}" ]] && continue
  [[ "$sc" == "$STORAGE_CLASS" ]] || continue
  [[ " $NAMESPACES " == *" $ns "* ]] || continue
  found=$((found + 1))

  if [[ "$policy" == "Retain" ]]; then
    printf '  ok      %-40s -> %-45s Retain (%s)\n' "$ns/$pvc" "$name" "$phase"
    continue
  fi

  to_patch=$((to_patch + 1))
  if ! $APPLY; then
    printf '  to do   %-40s -> %-45s %s -> Retain (%s)\n' "$ns/$pvc" "$name" "$policy" "$phase"
    continue
  fi

  if kubectl patch pv "$name" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null; then
    printf '  patched %-40s -> %-45s %s -> Retain (%s)\n' "$ns/$pvc" "$name" "$policy" "$phase"
    patched=$((patched + 1))
  else
    printf '  FAILED  %-40s -> %-45s still %s\n' "$ns/$pvc" "$name" "$policy" >&2
    failed=$((failed + 1))
  fi
done <<< "$pvs"

echo
if [[ $found -eq 0 ]]; then
  echo "No ${STORAGE_CLASS} PV in these namespaces."
elif $APPLY; then
  echo "${found} PVs found, ${patched} patched, ${failed} failed, $((found - to_patch)) already Retain."
else
  echo "${found} PVs found, ${to_patch} to switch to Retain, $((found - to_patch)) already Retain."
fi

[[ $failed -eq 0 ]]
