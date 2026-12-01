#!/bin/bash
# usage: [FULL=1] compare/summary.sh compare/out/*.jsonl
for f in "$@"; do
  echo "=== $(basename "$f" .jsonl)"
  grep '^{' "$f" | jq -s -r '
    ([.[] | select(.type=="assistant") | .message.content[]? | select(.type=="tool_use")] | length) as $calls |
    ([.[] | select(.type=="result")] | last) as $r |
    "tool calls: \($calls)  turns: \($r.num_turns)  cost: $\($r.total_cost_usd*100|round/100)  duration: \($r.duration_ms/1000|floor)s" + (if env.FULL then "\n--- answer:\n\($r.result)" else "" end)'
done
