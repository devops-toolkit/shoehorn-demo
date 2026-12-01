#!/bin/bash
# Asks one question to one of two headless Claude Code agents, locked to their tools:
#   kubectl:  kubectl, gh, git and jq only (kubeconfig-workloads.yaml), no MCP
#   shoehorn: the Shoehorn MCP only, no kubeconfig
# usage: SHOEHORN_HOST=... SHOEHORN_TOKEN=... compare/ask.sh <kubectl|shoehorn> <label> "<question>"
# Output: compare/out/<label>-<agent>.jsonl (stream-json). Summarize with compare/summary.sh.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/compare/out"
WORK=$(mktemp -d)
mkdir -p "$OUT"
cd "$WORK"
echo '{"mcpServers":{}}' > empty-mcp.json
if [ "$1" = kubectl ]; then
  KUBECONFIG="$ROOT/kubeconfig-workloads.yaml" claude -p "$3" \
    --append-system-prompt "You have kubectl access to our Kubernetes clusters (contexts prod-eu, prod-us, staging), and gh and git for our GitHub organization ${GITHUB_ORG:-devops-toolkit}." \
    --strict-mcp-config --mcp-config empty-mcp.json \
    --permission-mode dontAsk \
    --allowedTools "Bash(kubectl:*)" "Bash(kubecolor:*)" "Bash(gh:*)" "Bash(git:*)" "Bash(jq:*)" \
    --disallowedTools Read Glob Grep Write Edit WebFetch WebSearch Task Agent \
    --output-format stream-json --verbose > "$OUT/$2-kubectl.jsonl" 2>&1
else
  printf '{"mcpServers":{"shoehorn":{"type":"http","url":"https://%s/mcp","headers":{"Authorization":"Bearer %s"}}}}' \
    "$SHOEHORN_HOST" "$SHOEHORN_TOKEN" > shoehorn-mcp.json
  KUBECONFIG=/dev/null claude -p "$3" \
    --append-system-prompt "You have access to Shoehorn, our developer platform, through its MCP server. It covers our Kubernetes clusters (prod-eu, prod-us, staging) and our GitHub organization ${GITHUB_ORG:-devops-toolkit}." \
    --strict-mcp-config --mcp-config shoehorn-mcp.json \
    --permission-mode dontAsk \
    --allowedTools "mcp__shoehorn__describe_schema" "mcp__shoehorn__query" "mcp__shoehorn__fetch" "mcp__shoehorn__whoami" "mcp__shoehorn__list_zombies" \
    --disallowedTools Bash Read Glob Grep Write Edit WebFetch WebSearch Task Agent \
    --output-format stream-json --verbose > "$OUT/$2-shoehorn.jsonl" 2>&1
fi
rm -rf "$WORK"
