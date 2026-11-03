#!/usr/bin/env bash
# Create a repo on YOUR GitHub account and push this project to it.
#   ./scripts/push_to_github.sh            -> public repo "lora_mesh_lab"
#   ./scripts/push_to_github.sh other_name -> another name
# Needs the GitHub CLI: https://cli.github.com

set -e
cd "$(dirname "$0")/.."
NAME="${1:-lora_mesh_lab}"

command -v gh >/dev/null 2>&1 || {
    echo "Please install the GitHub CLI first: https://cli.github.com"
    exit 1
}

# sign in once (opens the browser; no password in the terminal)
gh auth status >/dev/null 2>&1 || gh auth login --web --git-protocol https

# make sure there is a commit to push
if ! git rev-parse HEAD >/dev/null 2>&1; then
    git init -b main
    git add -A
    git commit -m "lora_mesh_lab: initial import"
fi

gh repo create "$NAME" --public --source . --remote origin --push
echo
echo "Done: $(gh repo view "$NAME" --json url -q .url)"
