#!/usr/bin/env bash

################################################################################
# Backport: parse PR and build target matrix
# Reads backport_to from the PR body; emits skip/ticket/branches/
# merge_sha/pr_title/pr_url to GITHUB_OUTPUT.
# Inputs (environment):
#   PR_BODY PR_BRANCH PR_TITLE PR_URL MERGE_SHA BASE_BRANCH PR_NUMBER
################################################################################

set -euo pipefail

echo "PR branch       : $PR_BRANCH"
echo "Merged into     : $BASE_BRANCH"
echo "Merge SHA       : $MERGE_SHA"

# ── Validate merge_commit_sha ─────────────────────────────────────
if [ -z "$MERGE_SHA" ]; then
  echo "❌ FATAL: merge_commit_sha is empty"
  echo "   Cannot perform cherry-pick without merge commit SHA"
  exit 1
fi

# ── backport_to omitted entirely → nothing to do, not an error ────
RAW_LINE=$(echo "$PR_BODY" | grep -iE '^\s*backport_to\s*:' | tail -1 || true)

if [ -z "$RAW_LINE" ]; then
  echo "ℹ️  'backport_to:' not specified — no backport needed"
  echo "skip=true"     >> "$GITHUB_OUTPUT"
  echo "branches=[]"   >> "$GITHUB_OUTPUT"
  exit 0
fi

# Multiple 'backport_to:' lines are allowed — the LAST one wins.
OCCURRENCE_COUNT=$(echo "$PR_BODY" | grep -ciE '^\s*backport_to\s*:' || true)
if [ "$OCCURRENCE_COUNT" -gt 1 ]; then
  echo "ℹ️  Multiple 'backport_to' fields found ($OCCURRENCE_COUNT) — using the last one"
fi

# Extract value (handle value on same line or next line)
VALUE_ON_SAME_LINE=$(echo "$RAW_LINE" | sed -E 's/^[^:]*:\s*//' | sed 's/#.*//' | xargs || true)

if [ -z "$VALUE_ON_SAME_LINE" ]; then
  # Multi-line YAML: check next non-empty line after the LAST backport_to line
  LINE_NUM=$(echo "$PR_BODY" | grep -inE '^\s*backport_to\s*:' | tail -1 | cut -d: -f1)
  VALUE_ON_SAME_LINE=$(echo "$PR_BODY" | tail -n +$((LINE_NUM + 1)) | grep -v '^[[:space:]]*$' | head -1 | sed 's/#.*//' | xargs || true)
fi

VERSION=$(echo "$VALUE_ON_SAME_LINE" | sed 's/#.*//' | tr -d '\n\r' | xargs || true)

echo "backport_to : '$VERSION'"

# ── Empty value after parsing → nothing to do, not an error ───────
if [ -z "$VERSION" ]; then
  echo "ℹ️  backport_to field is empty — no backport needed"
  echo "skip=true"     >> "$GITHUB_OUTPUT"
  echo "branches=[]"   >> "$GITHUB_OUTPUT"
  exit 0
fi

# ── Validate: Handle 'none' (no backport) ─────────────────────────
if echo "$VERSION" | grep -qiE '^none$'; then
  echo "ℹ️  backport_to: none — no backport needed"
  echo "skip=true"     >> "$GITHUB_OUTPUT"
  echo "branches=[]"   >> "$GITHUB_OUTPUT"
  exit 0
fi

# ── Split comma-separated targets, e.g. "dummy_develop,8.3.4.0" ───
IFS=',' read -ra RAW_LIST <<< "$VERSION"
CLEAN_LIST=()
for v in "${RAW_LIST[@]}"; do
  v_trimmed=$(echo "$v" | xargs)
  [ -n "$v_trimmed" ] && CLEAN_LIST+=("$v_trimmed")
done

if [ "${#CLEAN_LIST[@]}" -eq 0 ]; then
  echo "ℹ️  backport_to has no usable values — no backport needed"
  echo "skip=true"     >> "$GITHUB_OUTPUT"
  echo "branches=[]"   >> "$GITHUB_OUTPUT"
  exit 0
fi

# 'none' is only valid on its own, not combined with real targets
if [ "${#CLEAN_LIST[@]}" -gt 1 ]; then
  for v in "${CLEAN_LIST[@]}"; do
    if echo "$v" | grep -qiE '^none$'; then
      echo "❌ Invalid backport_to: 'none' cannot be combined with other targets ('$VERSION')"
      exit 1
    fi
  done
fi

# Use the source ticket only when a target has no explicit ticket.
TICKET=$(echo "$PR_TITLE" | grep -oE '[A-Z]+-[0-9]+' | head -1 || true)
if [ -z "$TICKET" ]; then
  TICKET=$(echo "$PR_BRANCH" | grep -oE '[A-Z]+-[0-9]+' | head -1 || true)
fi
if [ -z "$TICKET" ]; then
  echo "⚠️  No ticket found in PR title or branch; using BACKPORT_$PR_NUMBER for unannotated targets"
  TICKET="BACKPORT_$PR_NUMBER"
fi

# Each matrix entry carries its own branch and ticket. Keep the old
# shorthand and source-ticket fallback for unannotated targets.
TARGET_JSON=()
declare -A SEEN_BRANCHES=()
for v in "${CLEAN_LIST[@]}"; do
  target="$v"
  ticket_override=""
  if [[ "$v" == *'('* || "$v" == *')'* ]]; then
    if [[ "$v" =~ ^([^()]*)\((RDKEMW-[0-9]+)\)$ ]]; then
      target=$(echo "${BASH_REMATCH[1]}" | xargs)
      ticket_override="${BASH_REMATCH[2]}"
    else
      echo "❌ Invalid target ticket in '$v' (expected branch(RDKEMW-12345))"
      exit 1
    fi
  fi

  if echo "$target" | grep -qiE '^(dummy_)?develop$'; then
    b=$(echo "$target" | tr '[:upper:]' '[:lower:]')
    echo "✅ Target mapped: '$v' → branch: $b"
  elif echo "$target" | grep -qiE '^(support|release)/'; then
    # Already a full branch path (e.g. "support/8.6.3.0") — use as-is.
    b="$target"
    echo "✅ Branch path accepted: '$v' → branch: $b"
  elif echo "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
    # Map 3-part versions to support/X.Y.Z.0 for compatibility
    IFS='.' read -ra PARTS <<< "$target"
    LEADING_ZERO=false
    for PART in "${PARTS[@]}"; do
      if [[ "$PART" =~ ^0[0-9]+ ]]; then
        LEADING_ZERO=true
      fi
    done
    if [ "$LEADING_ZERO" = true ]; then
      echo "❌ Invalid backport_to: version part has a leading zero in '$v'"
      exit 1
    fi
    if [ "${#PARTS[@]}" -eq 3 ]; then
      b="support/${target}.0"
    else
      b="support/${target}"
    fi
    echo "✅ Numeric version accepted: '$v' → branch: $b"
  elif git ls-remote --exit-code --heads origin "$target" > /dev/null 2>&1; then
    # Fallback: doesn't match any known shorthand, but an exact branch
    # with this name already exists on origin — accept it literally.
    b="$target"
    echo "✅ Existing branch accepted as-is: '$v' → branch: $b"
  else
    echo "❌ Invalid backport_to value: '$v'"
    echo "   Allowed values: 'none', 'develop', support/release paths, semantic numeric like 8.3.4 or 8.3.4.0, or an existing branch name"
    exit 1
  fi
  if [[ -v SEEN_BRANCHES[$b] ]]; then
    if [ "${SEEN_BRANCHES[$b]}" != "$ticket_override" ]; then
      echo "❌ Conflicting ticket annotations for target '$b'"
      exit 1
    fi
    echo "ℹ️  Duplicate target '$b' ignored"
    continue
  fi
  SEEN_BRANCHES[$b]="$ticket_override"
  target_ticket="${ticket_override:-$TICKET}"
  TARGET_JSON+=("$(jq -nc --arg branch "$b" --arg ticket "$target_ticket" '{support_branch:$branch,ticket:$ticket}')")
  echo "✅ Ticket for $b: $target_ticket"
done

BRANCHES_JSON=$(printf '%s\n' "${TARGET_JSON[@]}" | jq -sc 'sort_by(.support_branch)')

# ── Set outputs ────────────────────────────────────────────────────
echo "skip=false"                       >> "$GITHUB_OUTPUT"
echo "ticket=$TICKET"                   >> "$GITHUB_OUTPUT"
echo "branches=$BRANCHES_JSON"          >> "$GITHUB_OUTPUT"
echo "merge_sha=$MERGE_SHA"             >> "$GITHUB_OUTPUT"
echo "pr_title=$PR_TITLE"               >> "$GITHUB_OUTPUT"
echo "pr_url=$PR_URL"                   >> "$GITHUB_OUTPUT"

echo ""
echo "┌─ BACKPORT PLAN ────────────────────────────────────────────────┐"
echo "│  Source fallback : $TICKET"
echo "│  Targets/tickets : $BRANCHES_JSON"
echo "│  Merge commit    : $MERGE_SHA"
echo "└────────────────────────────────────────────────────────────────┘"
