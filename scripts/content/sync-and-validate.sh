#!/usr/bin/env bash
set -euo pipefail

lock=content/content.lock.json
branch="refs/heads/${WEBSITE_BRANCH}"
max_attempts=3
export CONTENT_SOURCE_MODE=locked

update_lock() {
  node scripts/content/update-lock.mjs "$PRODUCT_ID" "$SOURCE_SHA" "$SOURCE_REPOSITORY"
  if [[ "$GITHUB_EVENT_NAME" != repository_dispatch ]] || git diff --quiet -- "$lock"; then
    return
  fi

  # Automatic deliveries can arrive out of order. Manual dispatch may pin an older SHA.
  local previous status
  previous=$(git show "HEAD:$lock" | node -p 'JSON.parse(require("fs").readFileSync(0)).sources[process.env.PRODUCT_ID].sha')
  status=$(gh api "repos/$SOURCE_REPOSITORY/compare/$previous...$SOURCE_SHA" --jq .status)
  case "$status" in
    ahead) ;;
    behind|identical)
      echo "Ignoring superseded update for $PRODUCT_ID, keeping $previous"
      git restore -- "$lock"
      ;;
    *)
      echo "Cannot order $PRODUCT_ID revisions ($status). Use manual dispatch to pin a revision." >&2
      exit 1
      ;;
  esac
}

validate() {
  env -u GH_TOKEN npm ci
  env -u GH_TOKEN npm run typecheck
  env -u GH_TOKEN npm run build
  test -f build/index.html
  test -f build/zh-Hans/index.html
  test -f build/docs/x-anylabeling/get_started/index.html
  test -f build/zh-Hans/docs/x-anylabeling/get_started/index.html
  local file_count
  file_count=$(find build -type f | wc -l)
  if (( file_count < 100 )); then
    echo "Unexpectedly small production build: ${file_count} files" >&2
    exit 1
  fi
  git diff --check
}

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  base=$(git rev-parse HEAD)
  echo "Sync attempt $attempt/$max_attempts on $base"
  update_lock
  validate

  if ! git diff --quiet -- "$lock"; then
    git add "$lock"
    git commit -m "📚 docs(content): sync ${PRODUCT_ID} to ${SOURCE_SHA:0:7}" -- "$lock"
  fi

  git fetch --no-tags origin "$branch"
  if [[ $(git rev-parse FETCH_HEAD) == "$base" ]]; then
    if [[ $(git rev-parse HEAD) == "$base" ]] || git push origin "HEAD:$branch"; then
      exit 0
    fi
    # A push can race the fetch. Retry only if the remote actually moved.
    git fetch --no-tags origin "$branch"
    if [[ $(git rev-parse FETCH_HEAD) == "$base" ]]; then
      exit 1
    fi
  fi

  if (( attempt == max_attempts )); then
    echo "Website kept changing during validation. Skipping deployment." >&2
    exit 1
  fi
  echo "Website changed during validation. Rebuilding from the new revision."
  git switch --detach FETCH_HEAD
done
