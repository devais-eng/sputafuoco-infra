# Automatic deployment of sputafuoco-infra to sputafuoco — design

Date: 2026-12-03. Status: draft for approval.

## Intent

Today every change in this repository reaches the cluster only when someone with SSH access and `sudo` on sputafuoco runs `kubectl`, `helm` or a script by hand, following the ordering rules scattered through the README. The goal is that other people can change the infrastructure through pull requests alone: once a change is on `main`, sputafuoco applies it by itself within a couple of minutes, and whoever merged it can see on GitHub whether it worked. `main` becomes the source of truth for what runs on the node.

## Goals

- A push to `main` is applied on sputafuoco automatically, typically within 1–3 minutes.
- The outcome is visible on GitHub as a commit status on the deployed commit, so contributors without node access know whether their change landed and, if not, at which step it failed.
- The operational rules that protect CI jobs and that order dependent resources live in the deployer, not in people's memory.
- The deployer itself can be fixed by pushing to `main`, without node access.

## Non-goals

- Host-level preparation: partitioning, formatting, mount points, marker files, `scripts/prepare-ci-ssd-caches.sh`, `scripts/prepare-uv-cache.sh`, Tailscale Serve. These stay manual and rare.
- Bootstrap of a fresh node (k3s, Helm, the GitHub App secret, the Grafana admin secret). The README's install procedure stays.
- Building the runner image: `.github/workflows/runner-image.yml` already publishes it, and pods pull `latest` on every job.
- Propagating deletions. Removing a file from the repository does not remove the resource from the cluster (see "Never delete").
- Preview or staging environments. There is one node.

## Anti-goals (failure even if it "works")

- A deploy interrupts a running CI job of sallo.
- Cluster-admin credentials reach GitHub, GitHub Actions or a runner pod. Runner pods execute untrusted pull-request code of sallo. (Write access to this repository does grant root on the node through the deployer; that is an accepted decision, see below, and different from leaking the credentials themselves.)
- A broken commit leaves the cluster half-applied with no visible signal.
- A deploy discards data: monitoring history, PVs, caches.

## Constraints

- Single node, k3s, cluster-admin kubeconfig at `/etc/rancher/k3s/k3s.yaml`, readable only by root.
- The repository is private. The node reaches it through a read-only deploy key (`sputafuoco (read-only)`, added 2026-12-03); `raw.githubusercontent.com` without a token returns 404, so `scripts/upgrade-scale-sets.sh` in its current form no longer works.
- ARC 0.15.1 does not delete busy runners during an upgrade (`JobStillRunningError`) and its template rollout preserves busy registered runners (`arc/ssd-tmpfs-experiment.md`). In-place `helm upgrade` is therefore safe for running jobs; `helm uninstall` and deleting busy pods are not.
- Monitoring needs `values.private.yaml` (private Tailscale hostname), which must never be committed.
- Some manifests are one-shot or immutable after creation: `monitoring/prepare-storage.yaml` (a Job), `monitoring/storage.yaml` (PVs).

## Approaches considered

1. **Pull-based timer on the node (chosen).** A systemd timer runs every minute, fetches `main` through the deploy key and applies new commits locally with the root kubeconfig. Latency is bounded (about 1–3 minutes), it needs no inbound access, and cluster credentials never leave the node. The outcome is pushed to GitHub as a commit status with a narrowly scoped token.
2. **GitHub Actions job on a self-hosted runner on sputafuoco.** Rejected: the runner pool is shared with sallo CI, so a deploy can wait in the queue for tens of minutes behind long test jobs, and the job would need cluster-admin credentials inside a runner that also executes untrusted pull-request code.
3. **A GitOps controller (Flux or Argo CD).** Rejected for now: it adds a controller, its CRDs and its own upgrade cycle to a single small node, and the ordering and readiness rules below (registry Deployment before its Service, private Helm values from the node, skipping one-shot manifests) would need to be re-expressed in its model. The timer reuses the commands the README already documents.

Within approach 1, "apply everything immediately" was chosen over "hold scale-set upgrades until runners are idle" and over "manual approval for Helm": ARC already protects busy runners, so holding would only add delay, and manual approval contradicts the goal.

## Design

### Pieces on the node

- **Stable bootstrap wrapper**, installed once from the repository at `/usr/local/sbin/sputafuoco-deploy` (root, 0755). It only: takes a lock, fetches `origin/main` into the deployer's own checkout, and executes the deploy script *from the fetched commit*. Because the wrapper is tiny and rarely changes, a broken deploy script on `main` can be fixed by pushing a corrected one: the next tick runs the corrected version.
- **Deploy script** in the repository (`deploy/deploy.sh`), run by the wrapper as root with `KUBECONFIG=/etc/rancher/k3s/k3s.yaml`. It holds all ordering and safety rules.
- **systemd units** in the repository (`deploy/sputafuoco-deploy.service`, `deploy/sputafuoco-deploy.timer`): a `Type=oneshot` service and a timer with `OnUnitInactiveSec=1min` (one minute after the previous run *ends*, so a long Helm wait never overlaps the next run). Logs go to journald.
- **Deployer state** under `/var/lib/sputafuoco-deploy/` (root, 0700): its own git checkout of the repository (not a person's home clone), the last successfully deployed commit, and the attempt counter for the current commit.
- **Deployer configuration** under `/etc/sputafuoco-deploy/` (root, 0700): the deploy key, a dedicated `ssh_config`/`known_hosts` pinned to GitHub's published host keys, the GitHub token for commit statuses, and the monitoring private values file.

The deploy key generated on 2026-12-03 currently lives in `~devais/.ssh/` with a clone at `~devais/sputafuoco-infra`; installation moves the key to `/etc/sputafuoco-deploy/` and the human clone is removed or re-pointed (builder's call, see "Left to the builder").

### One run

1. Take a non-blocking lock; if another run holds it, exit.
2. `git fetch` `main`. If its commit equals the last successfully deployed commit, exit quietly (this is the normal case, every minute).
3. If the commit already failed the maximum number of attempts (3), exit quietly: a failing commit is retried at most 3 times, then waits for a new commit or a manual `--retry`.
4. Post commit status `pending` ("deploying") on the commit.
5. Determine which components changed between the last deployed commit and this one (by paths, table below). A manual `--all` treats every component as changed.

The first run does not apply everything. Installation runs the deployer in dry-run mode against the current `main` (`kubectl diff`, `helm upgrade --dry-run=server` per component), the installer reviews the differences and reconciles any drift by hand, then records the current `main` as deployed. From then on only new commits are applied. This avoids silently overwriting manual changes on the cluster (for example a patched `maxRunners`) on day one.
6. Apply the changed components in the fixed order below, stopping at the first failure.
7. On success, record the commit as deployed and post `success`. On failure, post `failure` with the failing component and step in the description, and leave the recorded commit unchanged.

Components are applied only when their paths changed, so an unrelated commit (for example to `docs/`) costs a fetch and a status, and does not restart collectors or trigger a 25-minute monitoring Helm wait.

### Components, order and rules

| Order | Component | Paths that trigger it | Action |
|---|---|---|---|
| 1 | Deployer itself | `deploy/` | Reinstall the systemd units if they changed (`daemon-reload`). The wrapper is not self-updated (see "Left to the builder"). |
| 2 | SSD provisioner | `arc/runner-ssd-provisioner.yaml` | `kubectl apply`, then `rollout status` of its Deployment. |
| 3 | Registry mirror | `registry-mirror/` | Apply the Deployment document, wait for `rollout status deployment/registry-mirror-ssd`, then apply the Service document (README: the Service selector must not change before the Deployment is ready). |
| 4 | uv cache maintenance | `uv-cache/` | `kubectl apply` of the CronJob. The directory arrives with PR #16, still open; until then the component has nothing to apply. |
| 5 | ARC runner scale sets | `arc/values-sputafuoco-arc-tmpfs.yaml`, `arc/values-sputafuoco-arc-gpu.yaml` | `helm upgrade --install --force-conflicts` per release, chart `gha-runner-scale-set` at the pinned version, from the local checkout. Only the releases listed in the deployer (today tmpfs and gpu; the legacy `sputafuoco-arc` stays excluded, as in `upgrade-scale-sets.sh`). No `--wait` on runner pods: ARC rolls busy runners when their jobs end. |
| 6 | Monitoring | `monitoring/` except one-shot files and `arc-metrics-values.yaml` | The idempotent part of `monitoring/install.sh`: `helm upgrade --install ci-monitoring` with `values.yaml` plus the node's private values, the collector ConfigMaps and manifests, and a restart of a collector Deployment only when its code ConfigMap changed. The ARC controller upgrade in `install.sh` is not part of it (see the skip rule below). |

Shared services can restart while jobs run, and this is accepted. The registry mirror uses `strategy: Recreate` with one replica, so a change to its pod template takes it down for a few seconds; the runners' Docker daemons fall back to Docker Hub when a mirror does not answer, so a pull gets slower but does not fail. A provisioner rollout delays volume creation for runner pods that start in that window; they wait and then start. The ARC controller is not touched by the deployer.

The order follows dependencies: storage and the registry mirror are prerequisites of runner pods; monitoring observes everything else and is the slowest, so it goes last.

### Safety rules enforced by the deployer

- **Never delete.** No `helm uninstall`, `kubectl delete`, `kubectl apply --prune` or deletion of pods, PVCs or PVs. Removing a resource stays a manual, reviewed operation documented in the README. This is what keeps busy runners and retained monitoring data safe.
- **Upgrade in place.** Scale sets are only ever `helm upgrade --install`; names and labels are not changed by the deployer (the README already says those need uninstall and reinstall, which stays manual).
- **Skip one-shot, immutable and unmanaged paths, visibly.** The deployer does not apply `monitoring/prepare-storage.yaml`, `monitoring/storage.yaml`, the Grafana admin secret, `nvidia/`, the legacy `arc/values-sputafuoco-arc.yaml`, or the ARC controller release (its values are not in the repository; `install.sh` uses `--reuse-values`). A commit that touches one of these does not fail the deploy, because a failure would block every later commit until someone acts on the node. Instead the rest is deployed and a second commit status, `sputafuoco/manual-steps`, is set to `failure` on that commit, listing the files that need the manual procedure from the README. It is informational and never blocks.
- **Pinned versions.** Chart versions are pinned in the repository, as today.
- **Fail closed.** If the private monitoring values file, the kubeconfig or the deploy key is missing, the run fails and reports it; it never falls back to defaults.

### Reporting on GitHub

The deployer posts a commit status with context `sputafuoco/deploy` on each commit it attempts: `pending` when it starts, then `success` or `failure`. The description names the failing component and step (for example "registry mirror: rollout status timed out"). Full logs stay in journald on the node; the description says so. The credential is a dedicated GitHub App of the `devais-eng` organization (decided by the user), separate from the ARC App, with only the repository permission "Commit statuses: write" and installed only on this repository. Its private key lives in `/etc/sputafuoco-deploy/` (root, 0600). The deployer signs a short-lived JWT with `openssl` and exchanges it for an installation token on each run that posts a status; the token is never stored. This logic lives in the deploy script, not in the wrapper, so it can be fixed by a push. Unlike a personal token, the App does not expire and does not depend on one person. Posting a status is best effort: if GitHub is unreachable or the token is rejected, the deploy still proceeds and the error is logged in journald.

### Changes to existing files

- `scripts/upgrade-scale-sets.sh` stops downloading values from `raw.githubusercontent.com` (broken for the private repository) and becomes a thin manual entry point to the same code path (`deploy.sh --component scale-sets` or equivalent), or is removed; builder's call.
- README: a "Deployment" section stating that merges to `main` are applied automatically, how to read the commit status and the node's logs, how to retry, what stays manual (non-goals and the skipped manifests), and the one-time installation of the deployer.

## Decisions made in this conversation

- Pull-based systemd timer on the node, one-minute interval (the user's choice).
- Everything applied automatically on push to `main`, with ARC's own protection of busy runners and the never-delete rule instead of an idle wait or manual approval (agreed after checking ARC 0.15.1 behaviour).
- Host preparation stays manual.
- `main` stays unprotected, and the user accepts the consequence: anyone with write access to the repository (today its four admins) can run code as root on sputafuoco and as cluster-admin, because the node executes the deploy script from `main`. No commit signature check in the wrapper. If branch protection or signed commits are introduced later, the deployer does not need to change for the former; the latter would change the wrapper.
- Commit statuses are posted by a dedicated GitHub App, not a personal token.

## Calls made by the author (open to correction)

- Per-component change detection by paths, rather than re-applying everything on every commit.
- Retry a failing commit at most 3 times, then wait for a new commit or a manual retry.
- Stable wrapper plus deploy script from the fetched commit, so the pipeline can be repaired by a push.
- `OnUnitInactiveSec` instead of a wall-clock timer, so runs never overlap.
- The deployer's own checkout and credentials in root-owned directories, not in a person's home.
- Monitoring Helm upgrade included, using a node-local private values file.
- One-shot, immutable and unmanaged paths (including `nvidia/`, the legacy scale set and the ARC controller) are skipped with a non-blocking `sputafuoco/manual-steps` status, instead of failing the deploy.
- The first run is a reviewed dry run; the current `main` is then recorded as deployed without applying.
- Posting the commit status never blocks a deploy.
- Brief restarts of the registry mirror and the provisioner during jobs are accepted, because Docker falls back to Docker Hub and pending pods wait for their volumes.

## Left to the builder

- Exact file layout under `deploy/`, script language (Bash is consistent with the repository) and how components and their paths are declared.
- Whether the wrapper is ever updated automatically or only through a documented manual reinstall.
- What happens to `~devais/sputafuoco-infra` and the key currently in `~devais/.ssh/`.
- Whether `upgrade-scale-sets.sh` is kept as a manual entry point or removed.
- The installation steps for the GitHub App (creation by an organization owner, permissions, installation on this repository only, where the App ID and installation ID are configured on the node), documented in the README.
- Tests: a dry-run mode (`kubectl diff`, `helm upgrade --dry-run=server`) and shell tests for the change-detection and retry logic.
