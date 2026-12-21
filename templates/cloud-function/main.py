"""Sample HTTP Cloud Function (gen2) onboarded to the central deployment platform.

New Relic: the Python agent is initialised from environment variables injected by the
platform (NEW_RELIC_APP_NAME from the management sheet, NEW_RELIC_LICENSE_KEY from
Secret Manager via secret_env). Without a license key the agent stays disabled.
"""
import json
import os

if os.environ.get("NEW_RELIC_LICENSE_KEY"):
    import newrelic.agent

    newrelic.agent.initialize()

import functions_framework  # noqa: E402

ALLOWED_CURRENCIES = {"USD", "EUR", "INR", "GBP"}


def validate_payment(body: dict) -> list[str]:
    errors = []
    amount = body.get("amount")
    if not isinstance(amount, (int, float)) or amount <= 0:
        errors.append("amount must be a positive number")
    if body.get("currency") not in ALLOWED_CURRENCIES:
        errors.append(f"currency must be one of {sorted(ALLOWED_CURRENCIES)}")
    return errors


@functions_framework.http
def handle_payment(request):
    if request.method == "GET":
        return ({"status": "ok", "revision": os.environ.get("K_REVISION", "local")}, 200)
    if request.method != "POST":
        return ({"error": "method not allowed"}, 405)
    body = request.get_json(silent=True) or {}
    errors = validate_payment(body)
    if errors:
        return ({"errors": errors}, 400)
    return (json.dumps({"accepted": True, "amount": body["amount"], "currency": body["currency"]}), 202,
            {"Content-Type": "application/json"})
