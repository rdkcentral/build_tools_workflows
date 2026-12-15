#!/usr/bin/env bash

################################################################################
# Backport: set final apply status
# Publishes applied/conflicts/conflict_resolved to GITHUB_OUTPUT.
# Inputs (environment):
#   COMMITTED (output of the cherry-pick step)
################################################################################

set -euo pipefail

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
