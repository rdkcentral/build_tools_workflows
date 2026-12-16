#!/usr/bin/env bash

################################################################################
# Cherry-pick automation commands (used by multi_branch_cherry_pick.yml and pr_body_validation.yml)
# Usage: multi_branch_cherry_pick.sh <command>
# Each workflow step runs one command; inputs come from environment variables.
#
#   Command                Workflow                      Environment
#   parse                  multi_branch_cherry_pick.yml  PR_BODY PR_BRANCH PR_TITLE PR_URL MERGE_SHA BASE_BRANCH PR_NUMBER
#   validate               pr_body_validation.yml        PR_BODY PR_BRANCH PR_TITLE PR_NUMBER
#   configure-git          multi_branch_cherry_pick.yml  -
#   validate-branch        multi_branch_cherry_pick.yml  SUPPORT_BRANCH
#   create-feature-branch  multi_branch_cherry_pick.yml  SUPPORT_BRANCH TICKET GH_TOKEN
#   cherry-pick            multi_branch_cherry_pick.yml  MERGE_SHA SUPPORT_BRANCH TICKET PR_TITLE
#   conflict-resolve       multi_branch_cherry_pick.yml  MERGE_SHA SUPPORT_BRANCH TICKET PR_TITLE FEATURE_BRANCH RUN_ID
#   apply-status           multi_branch_cherry_pick.yml  COMMITTED
#   push                   multi_branch_cherry_pick.yml  FEATURE_BRANCH
#   create-pr              multi_branch_cherry_pick.yml  FEATURE_BRANCH SUPPORT_BRANCH TICKET PR_TITLE ORIGINAL_PR ORIGINAL_PR_BODY CONFLICT_RESOLVED GH_TOKEN
################################################################################

set -euo pipefail

# ── parse: Parse PR and build target matrix ─────────────────────────────
cmd_parse() {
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
}

# ── validate: Validate backport_to on a PR (pre-merge) ──────────────────
cmd_validate() {
echo "PR branch       : $PR_BRANCH"
echo "PR number       : #$PR_NUMBER"
echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║  BACKPORT TARGET VALIDATION                                     ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""

# ────────────────────────────────────────────────────────────────────
# Rule 1: backport_to is OPTIONAL. If omitted entirely, treat as
# 'no backport needed' rather than failing. If it appears more
# than once, the LAST occurrence wins (not an error).
# ────────────────────────────────────────────────────────────────────
echo "▶ Rule 1: Checking for 'backport_to' field..."

# grep -c exits 1 on zero matches; || true prevents pipefail from killing the script
OCCURRENCE_COUNT=$(echo "$PR_BODY" | grep -ciE '^\s*backport_to\s*:' || true)

if [ "$OCCURRENCE_COUNT" -eq 0 ]; then
  echo "  ℹ️  'backport_to:' not specified — treated as 'none' (no backport)."
  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  ✅ VALIDATION PASSED: NO BACKPORT (field omitted)              ║"
  echo "╚══════════════════════════════════════════════════════════════════╝"
  exit 0
fi

if [ "$OCCURRENCE_COUNT" -gt 1 ]; then
  echo "  ℹ️  Multiple 'backport_to' fields found ($OCCURRENCE_COUNT) — using the LAST one."
  echo "$PR_BODY" | grep -inE '^\s*backport_to\s*:' | sed 's/^/    │ Line /' || true
fi

echo "  ✅ 'backport_to' field present"
echo ""

# ────────────────────────────────────────────────────────────────────
# Rule 2: Extract and normalize the value (last occurrence wins).
# Also supports comma-separated multiple targets, e.g.:
#   backport_to: dummy_develop,8.3.4.0
#   backport_to: support/8.6.3.0(RDKEMW-12345),8.7.0.0(RDKEMW-67890)
# ────────────────────────────────────────────────────────────────────
echo "▶ Rule 2: Extracting and normalizing value..."

# Extract the LAST matching line (case-insensitive, flexible colon spacing)
RAW_LINE=$(echo "$PR_BODY" | grep -iE '^\s*backport_to\s*:' | tail -1)
echo "  Raw line: '$RAW_LINE'"

# Extract value after colon (handle multi-line YAML format)
# If value is empty after colon, check next non-empty line
VALUE_ON_SAME_LINE=$(echo "$RAW_LINE" | sed -E 's/^[^:]*:\s*//' | sed 's/#.*//' | xargs || true)

if [ -z "$VALUE_ON_SAME_LINE" ]; then
  # Multi-line YAML format: check next non-empty line
  echo "  ⚠️  Value not on same line, checking next line (multi-line YAML)..."
  LINE_NUM=$(echo "$PR_BODY" | grep -inE '^\s*backport_to\s*:' | tail -1 | cut -d: -f1)
  VALUE_ON_SAME_LINE=$(echo "$PR_BODY" | tail -n +$((LINE_NUM + 1)) | grep -v '^[[:space:]]*$' | head -1 | sed 's/#.*//' | xargs || true)
  echo "  Next line value: '$VALUE_ON_SAME_LINE'"
fi

# Strip leading/trailing spaces, newlines, carriage returns, and remove trailing comments
VERSION=$(echo "$VALUE_ON_SAME_LINE" | sed 's/#.*//' | tr -d '\n\r' | xargs || true)

echo "  Normalized value: '$VERSION'"
echo ""

# ────────────────────────────────────────────────────────────────────
# Rule 2b: Empty value after parsing → nothing to do, not an error
# (matches backport.yml, which skips on an empty backport_to)
# ────────────────────────────────────────────────────────────────────
if [ -z "$VERSION" ]; then
  echo "  ℹ️  backport_to field is empty — treated as 'none' (no backport)."
  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  ✅ VALIDATION PASSED: NO BACKPORT (empty value)                ║"
  echo "╚══════════════════════════════════════════════════════════════════╝"
  exit 0
fi

# ────────────────────────────────────────────────────────────────────
# Rule 3: Handle 'none' (no backport needed)
# ────────────────────────────────────────────────────────────────────
echo "▶ Rule 3: Checking if backport is needed..."

if echo "$VERSION" | grep -qiE '^none$'; then
  echo "  ✅ backport_to: none — no backport needed for this PR."
  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  ✅ VALIDATION PASSED: NO BACKPORT                              ║"
  echo "╚══════════════════════════════════════════════════════════════════╝"
  exit 0
fi

echo "  ℹ️  Backport required for version: $VERSION"
echo ""

# ────────────────────────────────────────────────────────────────────
# Rule 4: Split comma-separated targets, validate each, map to branch.
# 'none' is only valid on its own, not combined with real targets.
# ────────────────────────────────────────────────────────────────────
echo "▶ Rule 4: Validating target(s)..."
echo "  Optional target ticket: branch(RDKEMW-12345); otherwise the source PR ticket is used."

IFS=',' read -ra RAW_LIST <<< "$VERSION"
CLEAN_LIST=()
for v in "${RAW_LIST[@]}"; do
  v_trimmed=$(echo "$v" | xargs)
  [ -n "$v_trimmed" ] && CLEAN_LIST+=("$v_trimmed")
done

# Separators only (e.g. ",,,") leave no usable target — same as 'none'
if [ "${#CLEAN_LIST[@]}" -eq 0 ]; then
  echo "  ℹ️  backport_to has no usable values — treated as 'none' (no backport)."
  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  ✅ VALIDATION PASSED: NO BACKPORT (no usable values)           ║"
  echo "╚══════════════════════════════════════════════════════════════════╝"
  exit 0
fi

if [ "${#CLEAN_LIST[@]}" -gt 1 ]; then
  for v in "${CLEAN_LIST[@]}"; do
    if echo "$v" | grep -qiE '^none$'; then
      echo "  ❌ VALIDATION FAILED: 'none' cannot be combined with other targets ('$VERSION')"
      echo ""
      echo "  ┌─ VALID FORMAT ─────────────────────────────────────────────┐"
      echo "  │    backport_to: none                    → no backport needed│"
      echo "  │    backport_to: 8.3.4.0                 → single target     │"
      echo "  │    backport_to: dummy_develop,8.3.4.0   → multiple targets   │"
      echo "  └───────────────────────────────────────────────────────────┘"
      exit 1
    fi
  done
fi

# Mirror backport.yml ticket priority so validation logs show the
# ticket and feature-branch name that the backport job will use.
SOURCE_TICKET=$(printf '%s\n' "$PR_TITLE" | grep -oE '[A-Z]+-[0-9]+' | head -1 || true)
if [ -n "$SOURCE_TICKET" ]; then
  SOURCE_TICKET_SOURCE="source PR title"
else
  SOURCE_TICKET=$(printf '%s\n' "$PR_BRANCH" | grep -oE '[A-Z]+-[0-9]+' | head -1 || true)
  if [ -n "$SOURCE_TICKET" ]; then
    SOURCE_TICKET_SOURCE="source PR branch"
  else
    SOURCE_TICKET="BACKPORT_$PR_NUMBER"
    SOURCE_TICKET_SOURCE="fallback (no source ticket found)"
  fi
fi
echo "  ✅ Source ticket selected: $SOURCE_TICKET ($SOURCE_TICKET_SOURCE)"
echo ""

SUPPORT_BRANCHES=()
declare -A SEEN_BRANCHES=()
for v in "${CLEAN_LIST[@]}"; do
  target="$v"
  target_ticket=""
  if [[ "$v" == *'('* || "$v" == *')'* ]]; then
    if [[ "$v" =~ ^([^()]*)\((RDKEMW-[0-9]+)\)$ ]]; then
      target=$(echo "${BASH_REMATCH[1]}" | xargs)
      target_ticket="${BASH_REMATCH[2]}"
    else
      echo "  ❌ VALIDATION FAILED: Invalid target ticket in '$v' (expected branch(RDKEMW-12345))"
      exit 1
    fi
  fi

  if echo "$target" | grep -qiE '^(dummy_)?develop$'; then
    b=$(echo "$target" | tr '[:upper:]' '[:lower:]')
    echo "  ✅ '$v' accepted → branch: $b"
  elif echo "$target" | grep -qiE '^(support|release)/'; then
    # Already a full branch path (e.g. "support/8.6.3.0") — use as-is.
    b="$target"
    echo "  ✅ '$v' accepted as full branch path → branch: $b"
  elif echo "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
    IFS='.' read -ra PARTS <<< "$target"
    LEADING_ZERO=false
    for PART in "${PARTS[@]}"; do
      if [[ "$PART" =~ ^0[0-9]+ ]]; then
        LEADING_ZERO=true
      fi
    done
    if [ "$LEADING_ZERO" = true ]; then
      echo "  ❌ VALIDATION FAILED: Version part has a leading zero in '$v'"
      echo ""
      echo "  ┌─ VALID FORMAT ─────────────────────────────────────────────┐"
      echo "  │    backport_to: none                    → no backport needed│"
      echo "  │    backport_to: 8.3.4.0                 → single target     │"
      echo "  │    backport_to: dummy_develop,8.3.4.0   → multiple targets   │"
      echo "  └───────────────────────────────────────────────────────────┘"
      exit 1
    fi
    if [ "${#PARTS[@]}" -eq 3 ]; then
      b="support/${target}.0"
    else
      b="support/${target}"
    fi
    echo "  ✅ '$v' accepted → branch: $b"
  elif git ls-remote --exit-code --heads origin "$target" > /dev/null 2>&1; then
    # Fallback: doesn't match any known shorthand, but an exact branch
    # with this name already exists on origin — accept it literally.
    b="$target"
    echo "  ✅ '$v' accepted as existing branch → branch: $b"
  else
    echo "  ❌ VALIDATION FAILED: Invalid backport_to value '$v'"
    echo ""
    echo "  ┌─ VALID FORMAT ─────────────────────────────────────────────┐"
    echo "  │    backport_to: none                    → no backport needed│"
    echo "  │    backport_to: 8.3.4.0                 → single target     │"
    echo "  │    backport_to: dummy_develop,8.3.4.0   → multiple targets   │"
    echo "  └───────────────────────────────────────────────────────────┘"
    exit 1
  fi
  if [[ -v SEEN_BRANCHES[$b] ]]; then
    if [ "${SEEN_BRANCHES[$b]}" != "$target_ticket" ]; then
      echo "  ❌ VALIDATION FAILED: Conflicting tickets for target '$b'"
      exit 1
    fi
    echo "  ℹ️  Duplicate target '$b' ignored"
    continue
  fi
  SEEN_BRANCHES[$b]="$target_ticket"
  SUPPORT_BRANCHES+=("$b")
  if [ -n "$target_ticket" ]; then
    EFFECTIVE_TICKET="$target_ticket"
    echo "  ✅ Explicit target ticket selected for $b: $EFFECTIVE_TICKET"
  else
    EFFECTIVE_TICKET="$SOURCE_TICKET"
    echo "  ℹ️  No target ticket specified for $b; using source ticket: $EFFECTIVE_TICKET"
  fi
  echo "  ➜ After this PR merges, backport workflow will create feature/$EFFECTIVE_TICKET from $b (suffix may be added if the name is already in use)"
done
echo ""

# ────────────────────────────────────────────────────────────────────
# Rule 5: Verify every target branch exists on remote
# ────────────────────────────────────────────────────────────────────
echo "▶ Rule 5: Verifying target branch(es) exist on remote..."
echo "  (This catches configuration errors BEFORE merge)"

git fetch origin 2>/dev/null || true

for b in "${SUPPORT_BRANCHES[@]}"; do
  if git ls-remote --exit-code --heads origin "$b" > /dev/null 2>&1; then
    echo "  ✅ Target branch found: $b"
  else
    echo "  ❌ VALIDATION FAILED: Branch '$b' does NOT exist on remote."
    echo ""
    echo "    Available support/release branches:"
    git branch -r | grep -E 'origin/(support|release)/' | sed 's/.*origin\//      /' || echo "      (none found)"
    echo ""
    echo "  ┌─ VALID FORMAT ─────────────────────────────────────────────┐"
    echo "  │    backport_to: none                    → no backport needed│"
    echo "  │    backport_to: 8.3.4.0                 → single target     │"
    echo "  │    backport_to: dummy_develop,8.3.4.0   → multiple targets   │"
    echo "  └───────────────────────────────────────────────────────────┘"
    echo ""
    echo "  → Fix: change 'backport_to' to an existing branch, or ask a maintainer to create '$b'."
    exit 1
  fi
done
echo ""

# ────────────────────────────────────────────────────────────────────
# SUCCESS
# ────────────────────────────────────────────────────────────────────
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║  ✅ VALIDATION PASSED                                           ║"
echo "╠══════════════════════════════════════════════════════════════════╣"
echo "║  backport_to   : $VERSION"
echo "║  Target branch(es): ${SUPPORT_BRANCHES[*]}"
echo "║                                                                  ║"
echo "║  When this PR merges → automatic backport(s) will be created    ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
}

# ── configure-git: Configure git identity ───────────────────────────────
cmd_configure_git() {
git config user.name  "GitHub Actions [Backport]"
git config user.email "github-actions@users.noreply.github.com"
}

# ── validate-branch: Validate support branch exists ─────────────
cmd_validate_branch() {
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
}

# ── create-feature-branch: Create unique feature branch ─────────────────
cmd_create_feature_branch() {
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
}

# ── cherry-pick: Phase 4a: cherry-pick and detect conflicts ─────────────
cmd_cherry_pick() {
echo ""
echo "▶ Applying merge commit: $MERGE_SHA"
echo ""

# Detect whether the commit is a merge commit.
PARENT_COUNT=$(git rev-list --parents -n 1 "$MERGE_SHA" | awk '{print NF-1}')

set +e

if [ "$PARENT_COUNT" -gt 1 ]; then
  echo "Merge commit detected. Using parent 1."
  git cherry-pick -m 1 --no-commit "$MERGE_SHA"
else
  echo "Normal commit detected."
  git cherry-pick --no-commit "$MERGE_SHA"
fi

CHERRY_PICK_EXIT=$?

set -e

# Snapshot conflicts as they stood right after the cherry-pick,
# before any cleanup below resolves/removes them. Needed to tell
# a genuine failure apart from one that gets fully cleaned up.
HAD_CONFLICTS=$(git ls-files -u | cut -f2 | sort -u || true)

# --------------------------------------------------------------
# Exclude ALL .github/ changes, whether they conflicted or were
# applied cleanly. Only .github/ files were being excluded when
# they showed up as conflicts (git ls-files -u); cleanly applied
# .github/ changes were never filtered out and still got committed.
# --------------------------------------------------------------
GITHUB_CHANGED=$(
  { git diff --cached --name-only; git ls-files -u | cut -f2; } |
  sort -u |
  grep '^\.github/' || true
)

if [ -n "$GITHUB_CHANGED" ]; then
  echo ""
  echo "Excluding .github/ changes:"
  echo "$GITHUB_CHANGED"

  while IFS= read -r file; do
    [ -n "$file" ] || continue

    if git cat-file -e "HEAD:$file" 2>/dev/null; then
      git checkout HEAD -- "$file"
    else
      git rm --cached --force "$file" 2>/dev/null || true
      rm -f "$file" 2>/dev/null || true
    fi
  done <<< "$GITHUB_CHANGED"
fi

# --------------------------------------------------------------
# Detect all remaining unresolved conflicts generically.
# Works for one file or many files.
# --------------------------------------------------------------
REAL_CONFLICTS=$(
  git ls-files -u |
  cut -f2 |
  sort -u |
  grep -v '^\.github/' || true
)

if [ -n "$REAL_CONFLICTS" ]; then
  echo ""
  echo "⚠️ Conflicts detected:"
  echo "$REAL_CONFLICTS"

  printf '%s\n' "$REAL_CONFLICTS" > /tmp/conflict_files.txt

  echo "has_conflicts=true" >> "$GITHUB_OUTPUT"
  echo "committed=false" >> "$GITHUB_OUTPUT"
  echo "conflict_count=$(printf '%s\n' "$REAL_CONFLICTS" | grep -c .)" >> "$GITHUB_OUTPUT"

  # Exit successfully so Phase 4b can display instructions.
  exit 0
fi

# If Git failed for a reason other than conflicts we already
# detected and handled above (e.g. .github/-only conflicts that
# got excluded), report the actual failure instead of hiding it.
if [ "$CHERRY_PICK_EXIT" -ne 0 ] && [ -z "$HAD_CONFLICTS" ]; then
  echo ""
  echo "❌ Cherry-pick failed."
  echo "Git returned exit code: $CHERRY_PICK_EXIT"
  exit "$CHERRY_PICK_EXIT"
fi

# --------------------------------------------------------------
# Clean backport: commit the applied changes.
# --------------------------------------------------------------
if git diff --cached --quiet; then
  echo ""
  echo "ℹ️ No changes were introduced by this cherry-pick."
  echo "The commit may already be present in the target branch."

  echo "has_conflicts=false" >> "$GITHUB_OUTPUT"
  echo "committed=false" >> "$GITHUB_OUTPUT"
  echo "conflict_count=0" >> "$GITHUB_OUTPUT"

  exit 0
fi

echo ""
echo "▶ Committing backport..."

git commit \
  -m "${TICKET}: Backport to ${SUPPORT_BRANCH} — ${PR_TITLE}"

echo ""
echo "✅ Cherry-pick completed successfully."

echo "has_conflicts=false" >> "$GITHUB_OUTPUT"
echo "committed=true" >> "$GITHUB_OUTPUT"
echo "conflict_count=0" >> "$GITHUB_OUTPUT"
}

# ── conflict-resolve: Phase 4b: conflict details and resolution steps ──────
cmd_conflict_resolve() {
echo ""
echo "============================================================"
echo "⚠️  BACKPORT CONFLICTS DETECTED"
echo "============================================================"
echo "Merge commit : $MERGE_SHA"
echo "Target branch: $SUPPORT_BRANCH"
echo "Target ticket: $TICKET"
echo "Feature branch: $FEATURE_BRANCH"
echo ""

if [ ! -s /tmp/conflict_files.txt ]; then
  echo "❌ Conflict file list is missing."
  exit 1
fi

echo "------------------------------------------------------------"
echo "📁 CONFLICTING FILES"
echo "------------------------------------------------------------"
cat /tmp/conflict_files.txt
echo ""

echo "------------------------------------------------------------"
echo "🔍 CURRENT GIT CONFLICT DETAILS"
echo "------------------------------------------------------------"
git status --short
echo ""
git diff --cc || true
echo ""

echo "============================================================"
echo "📋 MANUAL CONFLICT RESOLUTION"
echo "============================================================"
echo ""

echo "1️⃣  WORKFLOW RUN URL "
echo "Copy the GitHub Actions workflow run page URL shown above."

echo "2️⃣  OPEN FLOW IDE / AI WORKBENCH"
echo "Open a new VS Code window."
echo "Go to: AI Workbench → My Teams → RDK"
echo "Select: Resolve Git Merge Conflicts"
echo "Provide the workflow run URL."
echo "Click Send New Chat."
echo ""

echo "If AI Workbench is not installed, Please follow below guide to install and set it up:"
echo "https://etwiki.sys.comcast.net/spaces/CRM/pages/1969609366/Onboarding+to+FLOW+IDE+VSCODE+GithubCopilot+and+ai+Workbench+Flow"
echo ""

echo "3️⃣  REVIEW THE CHANGES"
echo "Open the backport workspace created by the AI prompt:"
echo "backport-workspace-${RUN_ID}"
echo "Open the repository inside the workspace."
echo "Verify the changes:"
echo "git status"
echo "git diff HEAD --"
echo ""

echo "4️⃣  COMMIT AND PUSH"
echo "Stage the resolved files:"
echo "git add <resolved_file_1> <resolved_file_2> ..."
echo ""
echo "Commit the changes:"
echo "git commit -m \"${TICKET}: Backport to ${SUPPORT_BRANCH} — ${PR_TITLE}\""
echo ""
echo "Push the feature branch:"
echo "git push origin $FEATURE_BRANCH"
echo ""

echo "5️⃣  CREATE THE PULL REQUEST"
echo ""
echo "Source: $FEATURE_BRANCH"
echo "Target: $SUPPORT_BRANCH"
TITLE_NO_TICKET=$(printf '%s\n' "$PR_TITLE" | sed -E 's/^[[:space:]]*#[[:space:]]*//; s/^[A-Z]+-[0-9]+[[:space:]]*:[[:space:]]*//')
TITLE="${TICKET} : ${TITLE_NO_TICKET}"
echo "Title : $TITLE"
echo ""

echo "============================================================"
echo "🛑 Manual conflict resolution required."
echo "============================================================"

exit 1
}

# ── apply-status: Set final apply status ────────────────────────────────
cmd_apply_status() {
# Only runs if NO conflicts (Phase 2 exits with error if conflicts detected)
if [ "$COMMITTED" = "true" ]; then
  echo "applied=true" >> "$GITHUB_OUTPUT"
  echo "conflicts=false" >> "$GITHUB_OUTPUT"
  echo "conflict_resolved=false" >> "$GITHUB_OUTPUT"
else
  echo "applied=false" >> "$GITHUB_OUTPUT"
  echo "conflicts=false" >> "$GITHUB_OUTPUT"
  echo "conflict_resolved=false" >> "$GITHUB_OUTPUT"
fi
}

# ── push: Push feature branch ───────────────────────────────────────────
cmd_push() {
if [ -z "$FEATURE_BRANCH" ]; then
  echo "FEATURE_BRANCH is empty"
  exit 1
fi

# No --force: this branch is guaranteed new by the uniqueness loop above;
# a rejected push here signals that assumption was violated.
git push origin "$FEATURE_BRANCH"
}

# ── create-pr: Create pull request ──────────────────────────────────────
cmd_create_pr() {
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
}

usage() {
  echo "Usage: multi_branch_cherry_pick.sh <command>"
  echo "Commands: parse validate configure-git validate-branch create-feature-branch cherry-pick conflict-resolve apply-status push create-pr"
}

main() {
  case "${1:-}" in
    parse) cmd_parse ;;
    validate) cmd_validate ;;
    configure-git) cmd_configure_git ;;
    validate-branch) cmd_validate_branch ;;
    create-feature-branch) cmd_create_feature_branch ;;
    cherry-pick) cmd_cherry_pick ;;
    conflict-resolve) cmd_conflict_resolve ;;
    apply-status) cmd_apply_status ;;
    push) cmd_push ;;
    create-pr) cmd_create_pr ;;
    *)
      echo "Unknown or missing command: ${1:-<none>}" >&2
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
