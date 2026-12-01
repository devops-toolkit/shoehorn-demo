# Payments API is failing

1. Check whether the Ledger is healthy. Payments fail when the Ledger does.
2. Check `PAYMENT_TIMEOUT`. It must be `5s` in every production cluster.
3. Roll back to the previous image if the failure started with a deployment.
4. Page `#payments-oncall` if card captures fail for more than five minutes.
