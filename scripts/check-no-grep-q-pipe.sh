#!/usr/bin/env bash
# Reject pipes into quiet grep in tracked shell scripts.
# With pipefail, quiet grep exits on the first match and the writer can die
# with SIGPIPE, so a present string is reported as missing. Use a bash
# substring match (`[[ "$text" == *"$needle"* ]]`) instead.
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"

status=0
while IFS= read -r file; do
  if grep -nE '^[[:space:]]*[^#[:space:]].*\|[[:space:]]*grep[[:space:]]+-[^[:space:]]*q' "$file"; then
    echo "error: $file pipes into quiet grep; match with [[ \"\$text\" == *\"\$needle\"* ]] instead" >&2
    status=1
  fi
done < <(git ls-files '*.sh')

exit "$status"
