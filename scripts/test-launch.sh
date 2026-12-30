#!/bin/bash
set -euo pipefail

# Polka takes over from any running copy. Run only on the disposable CI Mac.
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
    echo "Launch test requires a GitHub-hosted runner." >&2
    exit 1
}
app="${1:?Provide a Polka.app to test}"
test -x "$app/Contents/MacOS/Polka"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/Polka" -hasSeenWelcome YES -checkForUpdatesAutomatically NO -clipboardHistoryEnabled NO > launch.log 2>&1 &
pid=$!
sleep 20
if kill -0 "$pid" 2>/dev/null; then
  kill "$pid"
  wait "$pid" 2>/dev/null || true
  echo "::notice title=Launch::Polka ran for 20 seconds without crashing"
  exit 0
fi
status=0
wait "$pid" || status=$?
report=$(ls -t ~/Library/Logs/DiagnosticReports/Polka*.ips 2>/dev/null | head -1 || true)
{
  echo "Exit status $status"
  tail -n 30 launch.log
  if [[ -n "$report" ]]; then head -c 4000 "$report"; fi
} > failure.txt
cat failure.txt
echo "::error title=Polka quit during launch::$(awk '{ gsub(/%/, "%25"); printf "%s%%0A", $0 }' failure.txt)"
exit 1
