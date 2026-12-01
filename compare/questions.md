# Comparison questions

Run each with both agents, e.g. `compare/ask.sh kubectl q1 "<question>"` and `compare/ask.sh shoehorn q1 "<question>"`.

1. What's broken in production right now across all our clusters, and why? Be concise.
2. Something happened to payments-api in prod-eu about an hour ago. What happened, when, and why? Be concise.
   (Run `./dot.nu incident` first and wait at least an hour, so Kubernetes has expired the events.)
3. Who owns payments-api, what would break if I changed it, and where is its runbook? Be concise.
4. Is payments-api configured the same in every production cluster? List every difference. Be concise.
