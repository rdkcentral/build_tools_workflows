#!/usr/bin/env bash

################################################################################
# Backport: prepare feature branch
# Configures git, checks the target branch exists, then creates a
# unique feature/<TICKET>[_N] branch from it (feature_branch output).
# Inputs (environment):
#   SUPPORT_BRANCH TICKET GH_TOKEN
################################################################################

set -euo pipefail

git config user.name  "GitHub Actions [Backport]"
git config user.email "github-actions@users.noreply.github.com"

if [ -z "$SUPPORT_BRANCH" ]; then
  echo "❌ FATAL: SUPPORT_BRANCH is empty"
  exit 1
fi

if git ls-remote --exit-code --heads origin "$SUPPORT_BRANCH" > /dev/null 2>&1; then
  echo "✅ Support branch exists: $SUPPORT_BRANCH"
else
  echo "❌ Support branch NOT found: $SUPPORT_BRANCH"
  echo ""
  echo "Available support branches:"
  git ls-remote --heads origin 'refs/heads/support/*' | sed 's|.*refs/heads/||' | sed 's/^/  /'
  exit 1
fi

if [ -z "$SUPPORT_BRANCH" ]; then
  echo "❌ FATAL: SUPPORT_BRANCH is empty"
  exit 1
fi

FEATURE_BRANCH="feature/${TICKET}"

git fetch origin "$SUPPORT_BRANCH"

# Determine a unique feature branch name. If the base feature branch
# already exists on origin or an open PR already targets the support
# branch using that head, pick feature/<TICKET>_1, _2, ... to avoid
# accumulating changes into the same branch/PR.

BASE_FEATURE="$FEATURE_BRANCH"
CAND="$BASE_FEATURE"
SUFFIX=1

# helper to test whether a PR exists for a given head->base
pr_exists() {
  local head="$1"
  local base="$2"
  # If GH CLI available, use it; otherwise conservatively treat as not existing
  if command -v gh >/dev/null 2>&1; then
    local url
    url=$(gh pr list --head "$head" --base "$base" --state open --json url --jq '.[0].url' 2>/dev/null || true)
    if [ -n "$url" ]; then
      return 0
    fi
  fi
  return 1
}

# Loop until we find a candidate that has no branch on origin and no open PR
while :; do
  # Check remote branch existence
  if git ls-remote --exit-code --heads origin "$CAND" > /dev/null 2>&1; then
    exists_remote=true
  else
    exists_remote=false
  fi

  # Check open PR existence (best-effort)
  if pr_exists "$CAND" "$SUPPORT_BRANCH"; then
    exists_pr=true
  else
    exists_pr=false
  fi

  if [ "$exists_remote" = false ] && [ "$exists_pr" = false ]; then
    break
  fi

  # generate next candidate
  CAND="${BASE_FEATURE}_$SUFFIX"
  SUFFIX=$((SUFFIX + 1))
done

FEATURE_BRANCH="$CAND"

echo "Using feature branch: $FEATURE_BRANCH"

echo "Creating new feature branch '$FEATURE_BRANCH' from '$SUPPORT_BRANCH'..."
git checkout -b "$FEATURE_BRANCH" "origin/$SUPPORT_BRANCH"

# Verify checkout succeeded
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [ "$CURRENT_BRANCH" != "$FEATURE_BRANCH" ]; then
  echo "❌ FATAL: Checkout failed"
  echo "   Expected: $FEATURE_BRANCH"
  echo "   Got: $CURRENT_BRANCH"
  exit 1
fi

echo "✅ On branch: $CURRENT_BRANCH"

# Publish chosen feature branch name to subsequent steps
echo "feature_branch=$FEATURE_BRANCH" >> "$GITHUB_OUTPUT"
