#!/usr/bin/env bash
# Mint a new long-lived JFrog access token and write it into every
# itential.jfrog.io entry of ~/.config/npm/npmrc.
#
# Usage:
#   JFROG_TOKEN=<any currently valid token> ./refresh-jfrog-token.sh [expires_in_seconds]
#   ./refresh-jfrog-token.sh            # prompts (hidden) for a valid token
# Username comes from the token's "sub" claim; override with JFROG_USER=<name>.
#
# Default lifetime: 1 year (31536000s). JFrog silently caps this at the
# instance-wide max, so the script reports the expiry it actually got.
# If your old token is dead, get a valid one first: log in to
# https://itential.jfrog.io via SSO -> Profile -> Generate an Identity Token.
set -euo pipefail

HOST="itential.jfrog.io"
NPMRC="${NPMRC:-$HOME/.config/npm/npmrc}"
EXPIRES_IN="${1:-31536000}"

[ -f "$NPMRC" ] || { echo "npmrc not found: $NPMRC" >&2; exit 1; }

if [ -z "${JFROG_TOKEN:-}" ]; then
  read -r -s -p "Valid JFrog token: " JFROG_TOKEN; echo
fi

# Username for the basic-auth _auth line: JFROG_USER, else the JWT "sub" of the token
# (".../users/<name>").
if [ -z "${JFROG_USER:-}" ]; then
  JFROG_USER=$(printf '%s' "$JFROG_TOKEN" | python3 -I -c '
import sys, base64, json
try:
    seg = sys.stdin.read().split(".")[1]
    sub = json.loads(base64.urlsafe_b64decode(seg + "=" * (-len(seg) % 4))).get("sub", "")
    print(sub.split("/users/")[-1] if "/users/" in sub else "")
except Exception:
    print("")
')
fi
[ -n "$JFROG_USER" ] || { echo "Could not determine username; set JFROG_USER." >&2; exit 1; }

resp=$(curl -sS -w '\n%{http_code}' -X POST "https://$HOST/access/api/v1/tokens" \
  -H "Authorization: Bearer $JFROG_TOKEN" \
  --data-urlencode "scope=applied-permissions/user" \
  --data-urlencode "expires_in=$EXPIRES_IN" \
  --data-urlencode "refreshable=true" \
  --data-urlencode "description=npm (refresh-jfrog-token.sh)")
code=${resp##*$'\n'}; body=${resp%$'\n'*}
if [ "$code" != "200" ]; then
  echo "Token request failed (HTTP $code):" >&2
  echo "$body" | jq -r '.errors[]?.message // .' 2>/dev/null >&2 || echo "$body" >&2
  exit 1
fi

new=$(echo "$body" | jq -r .access_token)
granted=$(echo "$body" | jq -r .expires_in)
[ -n "$new" ] && [ "$new" != null ] || { echo "No access_token in response" >&2; exit 1; }

backup="$NPMRC.bak-$(date +%Y%m%d%H%M%S)"
cp -p "$NPMRC" "$backup"

# _authToken lines get the raw token; the basic-auth _auth line gets base64(user:token).
basic=$(printf '%s:%s' "$JFROG_USER" "$new" | base64 | tr -d '\n')
NEW="$new" BASIC="$basic" HOST="$HOST" python3 -I - "$NPMRC" <<'PY'
import os, re, sys
p = sys.argv[1]
host = re.escape(os.environ["HOST"])
out = []
for line in open(p).read().splitlines():
    if re.match(rf"^//{host}/.*:_authToken=", line):
        line = line.split("_authToken=")[0] + "_authToken=" + os.environ["NEW"]
    elif re.match(rf"^//{host}/.*:_auth=", line):
        line = line.split("_auth=")[0] + "_auth=" + os.environ["BASIC"]
    out.append(line)
open(p, "w").write("\n".join(out) + "\n")
PY
chmod 600 "$NPMRC"

days=$(( granted / 86400 ))
echo "Updated $(grep -c "^//$HOST/" "$NPMRC") $HOST entries in $NPMRC (backup: $backup)"
echo "Granted lifetime: ${granted}s (~${days} days)"
if [ "$granted" -lt "$EXPIRES_IN" ]; then
  echo "NOTE: JFrog capped the lifetime below the $EXPIRES_IN s requested -- ask an admin to raise the max token expiry."
fi
echo "Verify: npm ping --registry https://$HOST/artifactory/api/npm/internal_npm_virtual/"
