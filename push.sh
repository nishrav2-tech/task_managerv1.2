#!/bin/bash
# Push this CRM folder to GitHub (which then redeploys the site).
#   Usage:  ./push.sh YOUR_GITHUB_TOKEN ["optional message"]
# Safe to run any time, from any chat. It:
#   1. pulls in anything pushed to GitHub from elsewhere since this folder last synced
#      (only files you haven't edited here; it never overwrites your edits),
#   2. stops without pushing if the SAME file was changed both here and on GitHub,
#   3. commits everything else and pushes it.
set -e
cd "$(dirname "$0")"
# GitHub tokens are only letters, digits and _ ; drop anything else a paste drags in.
TOKEN=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_')
MSG="${2:-CRM update $(date '+%Y-%m-%d %H:%M')}"
if [ -z "$TOKEN" ] || [ "$TOKEN" = "PASTE_TOKEN_HERE" ]; then
  echo "Usage: ./push.sh YOUR_GITHUB_TOKEN [\"message\"]"; exit 1
fi
export GIT_TERMINAL_PROMPT=0          # never ask for a username or password
REPO="https://${TOKEN}@github.com/nishrav2-tech/task_managerv1.2.git"
gitauth(){ git -c credential.helper= "$@"; }

# Check the token with GitHub before touching anything, and say plainly what's wrong.
API=$(curl -s -H "Authorization: Bearer $TOKEN" https://api.github.com/repos/nishrav2-tech/task_managerv1.2)
if echo "$API" | grep -q '"Bad credentials"'; then
  echo "GitHub says this token is invalid or expired. Make a new one (classic token, tick 'repo'),"
  echo "or a fine-grained token with Contents: Read and write on task_managerv1.2."; exit 1
fi
if ! echo "$API" | grep -q '"push": *true'; then
  echo "This token works but can't push to task_managerv1.2."
  echo "Classic token: tick the 'repo' box. Fine-grained token: add this repo with Contents: Read and write."; exit 1
fi

rm -f .git/index.lock
gitauth fetch -q "$REPO" +main:refs/remotes/origin/main
LAST=$(cat .git/crm-last-sync 2>/dev/null || git merge-base HEAD refs/remotes/origin/main)

hash_local(){ [ -f "$1" ] && git hash-object "$1" || echo MISSING; }
hash_at(){ git rev-parse -q --verify "$1:$2" 2>/dev/null || echo MISSING; }

CONFLICTS=""
while IFS= read -r -d '' f; do
  loc=$(hash_local "$f"); old=$(hash_at "$LAST" "$f"); new=$(hash_at refs/remotes/origin/main "$f")
  [ "$loc" = "$new" ] && continue
  if [ "$loc" = "$old" ]; then                      # untouched here: take GitHub's version
    if [ "$new" = MISSING ]; then rm -f "$f"; else mkdir -p "$(dirname "$f")"; git show "refs/remotes/origin/main:$f" > "$f"; fi
    echo "  updated from GitHub: $f"
  else
    CONFLICTS="$CONFLICTS\n  - $f"
  fi
done < <(git diff -z --name-only "$LAST" refs/remotes/origin/main)

if [ -n "$CONFLICTS" ]; then
  echo -e "STOPPED, nothing pushed. These files were changed both here and on GitHub:$CONFLICTS"
  echo "Ask Claude to merge them, then run ./push.sh again."
  exit 1
fi

git reset -q --mixed refs/remotes/origin/main
git add -A
if git diff --cached --quiet; then
  git rev-parse refs/remotes/origin/main > .git/crm-last-sync
  echo "Nothing new to push. Folder is in sync with GitHub."
  exit 0
fi
git diff --cached --name-status | sed 's/^/  /'
git commit -q -m "$MSG"
gitauth push -q "$REPO" HEAD:main
git update-ref refs/remotes/origin/main HEAD
git rev-parse HEAD > .git/crm-last-sync
echo "Pushed: $MSG"
echo "Site updates in about a minute."
