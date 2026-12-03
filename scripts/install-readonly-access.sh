#!/usr/bin/env bash
# Replaces ~/.kube/config of the invoking user with a read-only kubeconfig.
#
# Usage (on sputafuoco, as devais, from the repository clone):
#   scripts/install-readonly-access.sh
#
# Applies access/devais-readonly.yaml with the k3s admin kubeconfig (asks for the sudo
# password once), builds a kubeconfig from the ServiceAccount token, checks that it can
# read but not write nor read Secrets, and only then replaces ~/.kube/config. A previous
# ~/.kube/config is shredded: it may hold cluster-admin credentials.
set -euo pipefail

ADMIN_KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NAMESPACE=kube-system
SECRET=devais-readonly-token
SERVER=https://127.0.0.1:6443

[[ $(hostname) == sputafuoco ]] || { echo 'Expected sputafuoco' >&2; exit 1; }
[[ $EUID -ne 0 ]] || { echo 'Run as the user whose ~/.kube/config is replaced, not as root' >&2; exit 1; }
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)

admin() { sudo k3s kubectl --kubeconfig "$ADMIN_KUBECONFIG" "$@"; }

sudo -v
admin apply -f "$repo/access/devais-readonly.yaml"

# The token controller fills the Secret asynchronously.
token=""
for _ in $(seq 30); do
  token=$(admin -n "$NAMESPACE" get secret "$SECRET" -o jsonpath='{.data.token}')
  [[ -n $token ]] && break
  sleep 1
done
[[ -n $token ]] || { echo "Secret $SECRET has no token after 30 s" >&2; exit 1; }
ca=$(admin -n "$NAMESPACE" get secret "$SECRET" -o jsonpath='{.data.ca\.crt}')

umask 077
mkdir -p "$HOME/.kube"
new=$(mktemp "$HOME/.kube/config.new.XXXXXX")
trap 'rm -f "$new"' EXIT
cat > "$new" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: sputafuoco
    cluster:
      server: $SERVER
      certificate-authority-data: $ca
users:
  - name: devais-readonly
    user:
      token: $(printf '%s' "$token" | base64 -d)
contexts:
  - name: sputafuoco-readonly
    context:
      cluster: sputafuoco
      user: devais-readonly
current-context: sputafuoco-readonly
EOF

# Check the new credentials before replacing the old ones.
can() { k3s kubectl --kubeconfig "$new" auth can-i "$@" 2>/dev/null || true; }
check() {
  local expected=$1; shift
  local got; got=$(can "$@")
  [[ $got == "$expected" ]] || { echo "Check failed: can-i $* returned '$got', expected '$expected'" >&2; exit 1; }
  echo "can-i $*: $got"
}
check yes list pods --all-namespaces
check yes get pods --subresource=log -n arc-runners
check no  create pods -n default
check no  delete pods -n arc-runners
check no  get secrets -n arc-runners
check no  create pods --subresource=exec -n arc-runners

if [[ -f $HOME/.kube/config ]]; then
  shred -u "$HOME/.kube/config"
fi
mv "$new" "$HOME/.kube/config"
trap - EXIT
echo "Installed read-only $HOME/.kube/config"
