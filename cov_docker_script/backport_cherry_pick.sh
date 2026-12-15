#!/usr/bin/env bash

################################################################################
# Backport: cherry-pick and detect conflicts
# Applies MERGE_SHA, drops .github/ changes, commits when clean;
# emits has_conflicts/committed/conflict_count to GITHUB_OUTPUT.
# Inputs (environment):
#   MERGE_SHA SUPPORT_BRANCH TICKET PR_TITLE
################################################################################

set -euo pipefail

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
