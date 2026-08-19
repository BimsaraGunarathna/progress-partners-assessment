#!/usr/bin/env bash
# Every alert must carry a runbook_url, and every runbook_url must resolve to a file
# that exists in this repository.
#
# ADR-0006 asserts this property. Without this script that assertion is a sentence in a
# document, which is worth nothing at 3am: an alert with no runbook hands the responder
# a symptom and no next step, and an alert whose runbook 404s is worse, because it
# teaches the team that the links are decoration.
#
# Deliberately checks the URL resolves to a local path rather than fetching it. A network
# fetch would make CI depend on GitHub being up to validate its own repository, and would
# pass for a file that was deleted on main but still cached.

set -euo pipefail

cd "$(dirname "$0")/.."

RULES_FILE="k8s/observability/rules/slo.rules.yml"
REPO_URL_PREFIX="https://github.com/BimsaraGunarathna/progress-partners-assessment/blob/main/"

fail=0

# Alert names, and the runbook_url that follows each one.
alerts=$(grep -c '^\s*- alert:' "$RULES_FILE")
runbooks=$(grep -c 'runbook_url:' "$RULES_FILE")

if [ "$alerts" -ne "$runbooks" ]; then
  echo "::error::${alerts} alerts but ${runbooks} runbook_url annotations in ${RULES_FILE}"
  echo "         Every alert needs one. Alerts without a runbook:"
  # Report the offenders rather than only the count, so the failure is actionable.
  awk '
    /^[[:space:]]*- alert:/ { if (name != "" && !seen) print "           " name; name=$3; seen=0 }
    /runbook_url:/          { seen=1 }
    END                     { if (name != "" && !seen) print "           " name }
  ' "$RULES_FILE"
  fail=1
fi

# Every URL must point at a file that is actually in the tree.
while read -r url; do
  path="${url#"$REPO_URL_PREFIX"}"
  if [ "$path" = "$url" ]; then
    echo "::error::runbook_url does not point at this repository: ${url}"
    fail=1
  elif [ ! -f "$path" ]; then
    echo "::error::runbook_url resolves to a file that does not exist: ${path}"
    fail=1
  fi
done < <(grep -oE 'runbook_url: "[^"]+"' "$RULES_FILE" | sed 's/runbook_url: "//; s/"$//')

if [ "$fail" -eq 0 ]; then
  echo "OK: ${alerts} alerts, ${runbooks} runbook_url annotations, all resolving to files in the tree."
fi

exit "$fail"
