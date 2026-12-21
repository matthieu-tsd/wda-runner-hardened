#!/bin/sh
# The runner must never change iOS settings (keyboard, accessibility, ...): the upstream code turned off
# autocorrection and prediction for the whole phone and never restored them. Fails if such a write comes back.
set -eu
cd "$(dirname "$0")/../.."
bad=$(grep -rn -E "setValue:[^]]*forPreferenceKey:|synchronizePreferences|\[settings setReduceMotionEnabled|\.(autocorrectionEnabled|predictionEnabled) *=|[^a-zA-Z]\[[A-Za-z.]*sharedInstance configureDefaultKeyboardPreferences\]" \
  WebDriverAgentLib WebDriverAgentRunner --include='*.m' --include='*.mm' --include='*.swift' || true)
if [ -n "$bad" ]; then
  echo "A source file writes iOS settings:"; echo "$bad"; exit 1
fi
echo "No iOS setting is written by the runner sources."
