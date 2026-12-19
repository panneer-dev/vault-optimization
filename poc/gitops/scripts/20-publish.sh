#!/usr/bin/env bash
# Publishes this folder (poc/gitops) to the in-cluster Git server as a new commit on main, then asks
# Argo CD to refresh. Run after editing anything under poc/gitops: it stands in for "merge the PR".
#   scripts/20-publish.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
POD="$(kubectl -n argocd get pod -l app.kubernetes.io/name=gitops-git -o jsonpath='{.items[0].metadata.name}')"
[ -n "$POD" ] || { echo "No Git server pod: run scripts/00-install.sh" >&2; exit 1; }
# COPYFILE_DISABLE: no macOS ._ metadata files in the archive. The trailing "-" passes stdin through.
COPYFILE_DISABLE=1 tar -C "$GITOPS_ROOT" -cf - --exclude .DS_Store . | kubectl -n argocd exec -i "$POD" -- sh -c '
  set -e
  rm -rf /srv/work && mkdir -p /srv/work /srv/git && tar -xf - -C /srv/work && cd /srv/work
  git init -q -b main && git add -A
  git -c user.name=gitops-poc -c user.email=gitops-poc@example.invalid commit -q -m "publish $(date -u +%FT%TZ)"
  rm -rf /srv/git/gitops.git.new && git clone -q --bare /srv/work /srv/git/gitops.git.new
  touch /srv/git/gitops.git.new/git-daemon-export-ok
  rm -rf /srv/git/gitops.git && mv /srv/git/gitops.git.new /srv/git/gitops.git
  git -C /srv/git/gitops.git log --oneline -1' -
for a in $(kubectl -n argocd get applications -l gitops.poc/app -o name 2>/dev/null); do
  kubectl -n argocd annotate "$a" argocd.argoproj.io/refresh=normal --overwrite >/dev/null
done
echo "Published to $GIT_URL"
