#!/usr/bin/env bash

################################################################################
# Backport: show conflict details and resolution steps
# Prints the conflict summary and manual resolution instructions,
# then exits 1 so the run is marked as needing manual work.
# Inputs (environment):
#   MERGE_SHA SUPPORT_BRANCH TICKET PR_TITLE FEATURE_BRANCH RUN_ID
################################################################################

set -euo pipefail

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
