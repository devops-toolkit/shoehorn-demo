# Checkout pages are down

1. If pods are restarting, check the liveness probe first. The health endpoint must answer within one second.
2. Check the Payments API. Checkout can't take payments without it.
3. Page `#checkout-oncall`.
