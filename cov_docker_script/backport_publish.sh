#!/usr/bin/env bash

################################################################################
# Backport: push feature branch and create pull request
# Pushes FEATURE_BRANCH (no --force), then opens the backport PR
# unless one already exists for the same head/base.
# Inputs (environment):
#   FEATURE_BRANCH SUPPORT_BRANCH TICKET PR_TITLE ORIGINAL_PR
#   ORIGINAL_PR_BODY CONFLICT_RESOLVED GH_TOKEN
################################################################################

set -euo pipefail

if [ -z "$FEATURE_BRANCH" ]; then
  echo "FEATURE_BRANCH is empty"
  exit 1
fi

# No --force: this branch is guaranteed new by the uniqueness loop above;
# a rejected push here signals that assumption was violated.
git push origin "$FEATURE_BRANCH"

EXISTING=$(gh pr list \
  --head "$FEATURE_BRANCH" \
  --base "$SUPPORT_BRANCH" \
  --state open \
  --json url \
  --jq '.[0].url' || true)

if [ -n "$EXISTING" ]; then
  echo "PR already exists: $EXISTING"
  exit 0
fi

#Using Target ticket for the backport PR title
TITLE_NO_TICKET=$(printf '%s\n' "$PR_TITLE" | sed -E 's/^[[:space:]]*#[[:space:]]*//; s/^[A-Z]+-[0-9]+[[:space:]]*:[[:space:]]*//')
TITLE="${TICKET} : ${TITLE_NO_TICKET}"

# Strip backport_to line from original PR body
ORIGINAL_BODY_CLEAN=$(printf '%s' "$ORIGINAL_PR_BODY" | grep -viE '^\s*backport_to\s*:' || true)

if [ "$CONFLICT_RESOLVED" = "true" ]; then
  BODY="${ORIGINAL_BODY_CLEAN}

⚠️ **Conflicts were auto-resolved** — please review carefully before merging.

---
**Backport of:** ${ORIGINAL_PR} → \`${SUPPORT_BRANCH}\`"
else
  BODY="${ORIGINAL_BODY_CLEAN}

---
**Backport of:** ${ORIGINAL_PR} → \`${SUPPORT_BRANCH}\`"
fi

gh pr create \
  --head "$FEATURE_BRANCH" \
  --base "$SUPPORT_BRANCH" \
  --title "$TITLE" \
  --body "$BODY"
