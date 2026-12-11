#!/usr/bin/env bash
# Deploys Kleidi to the impkt-prod server (kleidi.weareimpakt.com).
#
#   infra/impkt/deploy-kleidi.sh            deploy the commit at HEAD
#   infra/impkt/deploy-kleidi.sh rollback   go back to the images the last deploy replaced
#
# The server builds the images itself from a `git archive` of HEAD, so only the source
# (a few MB) is uploaded. Images are tagged with the 12-character commit hash, as before.
set -euo pipefail

HOST=impkt-prod
STACK=/srv/impkt/private-preview
PROJECT=impkt-private-preview
URL=https://kleidi.weareimpakt.com/health

cd "$(dirname "$0")/../.."

if [[ "${1:-}" == "rollback" ]]; then
  ssh "$HOST" STACK="$STACK" PROJECT="$PROJECT" bash -s <<'EOF'
set -euo pipefail
cd "$STACK"
last=$(ls -t compose.pre-kleidi-*.json 2>/dev/null | head -1 || true)
[[ -n "$last" ]] || { echo "No earlier compose.json to roll back to." >&2; exit 1; }
echo "Restoring $last"
cp -p compose.json "compose.rolled-back-$(date +%Y%m%d%H%M%S).json"
cp -p "$last" compose.json
docker compose -p "$PROJECT" -f compose.json up -d kleidi-api kleidi-worker </dev/null
grep -o 'impkt-kleidi-api:[0-9a-f]*' compose.json | head -1
EOF
  exit 0
fi

# 1. Only deploy committed work that is on origin/main.
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  echo "The working tree has uncommitted changes. Commit or stash them first:" >&2
  git status --short --untracked-files=no >&2
  exit 1
fi
git fetch -q origin main
if ! git merge-base --is-ancestor HEAD origin/main; then
  echo "HEAD is not on origin/main. Deploy merged work only." >&2
  exit 1
fi
TAG=$(git rev-parse --short=12 HEAD)
echo "Deploying $(git log -1 --format='%h %s') as tag $TAG"

# 2. Send the source and build the three images on the server.
git archive --format=tar.gz HEAD | ssh "$HOST" "rm -rf /tmp/kleidi-$TAG && mkdir -p /tmp/kleidi-$TAG && tar -xzf - -C /tmp/kleidi-$TAG"

ssh "$HOST" TAG="$TAG" STACK="$STACK" PROJECT="$PROJECT" bash -s <<'EOF'
set -euo pipefail
trap 'rm -rf /tmp/kleidi-$TAG' EXIT

free_gb=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
echo "Server disk free: ${free_gb} GB"
(( free_gb >= 5 )) || { echo "Less than 5 GB free on the server. Stopping." >&2; exit 1; }

cd /tmp/kleidi-$TAG
for target in api worker migrate; do
  echo "== Building impkt-kleidi-$target:$TAG"
  docker build --target "$target" -t "impkt-kleidi-$target:$TAG" .
done
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep ":$TAG"

# 3. Point compose.json at the new tag, keeping a copy for rollback.
cd "$STACK"
old=$(grep -o 'impkt-kleidi-api:[0-9a-f]*' compose.json | head -1 | cut -d: -f2)
if [[ "$old" == "$TAG" ]]; then
  echo "compose.json already uses $TAG."
else
  cp -p compose.json "compose.pre-kleidi-$TAG.json"
  sed -i "s/impkt-kleidi-\(api\|worker\|migrate\):$old/impkt-kleidi-\1:$TAG/g" compose.json
  echo "compose.json: $old -> $TAG"
fi

# 4. Migrate, then start the new api and worker.
echo "== Migrating"
# </dev/null stops `run` from reading the rest of this script, which arrives on stdin.
docker compose -p "$PROJECT" -f compose.json --profile release run --rm -T kleidi-migrate </dev/null
echo "== Starting"
docker compose -p "$PROJECT" -f compose.json up -d kleidi-api kleidi-worker </dev/null
docker builder prune -f --filter until=24h >/dev/null </dev/null
for c in kleidi-api kleidi-worker; do
  docker inspect -f '{{.Name}} {{.Config.Image}}' "$PROJECT-$c-1"
done
EOF

# 5. Wait for the site to answer.
for i in $(seq 1 30); do
  if curl -fsS "$URL" >/dev/null 2>&1; then
    echo "Kleidi $TAG is live at ${URL%/health}"
    exit 0
  fi
  sleep 2
done
echo "$URL did not answer within a minute. Check: ssh $HOST 'docker logs --tail 100 $PROJECT-kleidi-api-1'" >&2
echo "To go back: infra/impkt/deploy-kleidi.sh rollback" >&2
exit 1
