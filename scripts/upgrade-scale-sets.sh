#!/usr/bin/env bash
# Applies arc/values-*.yaml from this repository to the runner scale sets, with helm upgrade.
#
# Usage (on the k3s node, as a sudoer, from the repository clone):
#   scripts/upgrade-scale-sets.sh [<git ref>]
#
# The values are read from the clone this script lives in, at a pinned commit: the script
# fetches origin first and reads the files with git show, so the working tree is never
# changed. Without an argument it uses the current commit of origin/main; a branch, tag or
# commit SHA can be passed instead. Labels and names cannot change with an upgrade: for
# those, uninstall and reinstall the scale set (see README).
set -euo pipefail

CHART=oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set
CHART_VERSION=0.15.1
NAMESPACE=arc-runners
KUBECONFIG_PATH=/etc/rancher/k3s/k3s.yaml
# The legacy SSD pool is retained in arc/ but is not deployed.
SCALE_SETS=(sputafuoco-arc-gpu sputafuoco-arc-tmpfs)

repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
git -C "$repo" fetch --quiet --tags origin

ref=${1:-main}
sha=""
for candidate in "refs/remotes/origin/$ref" "refs/tags/$ref" "$ref"; do
  if sha=$(git -C "$repo" rev-parse --verify --quiet "$candidate^{commit}"); then break; fi
done
[ -n "$sha" ] || { echo "Unknown ref: $ref" >&2; exit 1; }
echo "Applying $(git -C "$repo" log -1 --format='%h %s' "$sha")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Extract and sanity-check every values file before touching the cluster.
for set in "${SCALE_SETS[@]}"; do
  git -C "$repo" show "$sha:arc/values-$set.yaml" > "$tmp/$set.yaml"
  grep -q "^runnerScaleSetName: $set$" "$tmp/$set.yaml" \
    || { echo "values-$set.yaml at $sha does not define scale set $set" >&2; exit 1; }
done

sudo -v   # ask for the password once, up front

for set in "${SCALE_SETS[@]}"; do
  echo "--- helm upgrade $set"
  # --force-conflicts: take back fields changed by hand (e.g. kubectl patch of maxRunners),
  # which Helm's server-side apply would otherwise refuse to overwrite.
  sudo helm --kubeconfig "$KUBECONFIG_PATH" upgrade --install "$set" "$CHART" \
    --namespace "$NAMESPACE" --version "$CHART_VERSION" -f "$tmp/$set.yaml" --force-conflicts
done

echo "--- runner image per scale set"
sudo k3s kubectl -n "$NAMESPACE" get autoscalingrunnersets \
  -o custom-columns='NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,PULL:.spec.template.spec.containers[0].imagePullPolicy,MAX:.spec.maxRunners'
