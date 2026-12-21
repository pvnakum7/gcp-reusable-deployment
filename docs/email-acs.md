# E-mail notifications with Azure Communication Services (ACS)

All notifications are sent through the ACS Email REST API by `scripts/acs_email.py` (Python standard library,
no SDK needed). `scripts/notify.py` builds the messages.

## 1. Settings

| Secret | Example | Where to find it |
|---|---|---|
| `ACS_HOST` | `myacs.india.communication.azure.com` (with or without `https://`) | Communication Services resource → *Overview* → Endpoint |
| `ACS_KEY` | Base64 access key | Communication Services resource → *Settings → Keys* → Primary key |
| `ACS_FROM` | `DoNotReply@<guid>.azurecomm.net` or `noreply@notify.acme.com` | Email Communication Service → *Provision domains* → domain → *MailFrom addresses* |

Optional: `ACS_FROM_NAME` (display name), `ACS_API_VERSION` (default `2023-03-31`),
`ACS_CONNECTION_STRING` instead of host + key (`endpoint=https://...;accesskey=...`).

Store them as **GitHub secrets** (organisation level, shared with the central repository and the application
repositories that send deployment e-mails), or export them locally. They are never written to any file.

## 2. One-time Azure setup

1. Create an **Email Communication Service** and add a domain: either the free *Azure managed domain*
   (`<guid>.azurecomm.net`, for tests and low volume) or your **custom domain** (verify SPF/DKIM DNS records;
   recommended for production so the mail is not marked as spam).
2. Create (or reuse) a **Communication Services** resource and **connect the email domain** to it
   (*Email → Domains → Connect domain*).
3. Copy the endpoint and a key (`ACS_HOST`, `ACS_KEY`) and pick the MailFrom address (`ACS_FROM`).
4. Test from any machine:
   ```bash
   export ACS_HOST=myacs.india.communication.azure.com ACS_KEY='<key>' ACS_FROM='DoNotReply@<guid>.azurecomm.net'
   python3 scripts/acs_email.py --to you@acme.com --subject "ACS test" --text "Hello from the patch pipeline"
   ```
   It prints the operation id and `"status": "Succeeded"` once ACS has accepted the message for delivery.

## 3. Notifications

| E-mail | When | To | CC | Attachments |
|---|---|---|---|---|
| Repository patch result | after each repository's patch run | `poc_email` | `mail_cc` | `<Repo>-patch-updated-report-DD-MM-YYYY.txt` |
| Repository **failure** (separate e-mail) | the repository status is FAILED/ERROR/PARTIAL, or any dependency failed | `poc_email` | `mail_cc` | same report |
| Consolidated summary | after all repositories finished | `manager_to` (`consumerx_lead@accenture.com`) | `all_mail_cc` | `summary-patch-version-update-report.xlsx`, `All-repo-auto-patch-update-summery-DD-MM-YYYY.txt`, `repository-reports.zip` |
| Deployment result | after every deployment / rollback (reusable workflows) | target row `poc_email` | target row `mail_cc` + `deployment_cc` | `deployment-record.json`, `health.json` |

Recipients come from `config/repositories.csv`, `config/deploy-targets.csv` and `config/email-config.json`:

```json
{
  "subject_prefix": "[Auto Patch]",
  "manager_to": ["consumerx_lead@accenture.com"],
  "all_mail_cc": ["delivery-manager@acme.example", "platform-lead@acme.example"],
  "reply_to": [],
  "send_repository_emails": true,
  "send_failure_emails": true,
  "send_summary_email": true,
  "send_deployment_emails": true,
  "deployment_cc": ["release-mgmt@acme.example"]
}
```

Every message has a plain-text and an HTML body. The HTML is escaped, so package names or error text cannot
inject markup.

## 4. Address handling and de-duplication

* Addresses are lowercased, de-duplicated (order kept), empty and invalid ones dropped (and reported).
* Any To address is removed from CC (for example a POC who is also in `mail_cc`).
* **No duplicate e-mails for the same execution.** Each message has a key such as
  `<run id>:<repository>:repo` or `<run id>:summary`. Sent messages are recorded in the e-mail ledger
  (`output/email-ledger*.json`, kept as a workflow artifact and restored on re-runs), and the key is also sent as ACS
  `repeatability-request-id`, so a retried request is not delivered twice. A new execution (new run id) e-mails again.
* The delivery status (`Succeeded`, `Failed`, `NOT_CONFIGURED`, `DUPLICATE_SKIPPED`, `PREVIEW`) is written to
  `output/results/<repo>.json` (`email`) and `artifacts/execution-results.json` (`summary.email`).

## 5. Reliability and limits

* HMAC-SHA256 request signing (`x-ms-date;host;x-ms-content-sha256`) per the ACS REST documentation.
* `429` and `5xx` are retried with `Retry-After` / exponential back-off; network errors are retried. `401/403`
  stop immediately with a clear credential message.
* Sending is asynchronous: the client polls the `Operation-Location` until `Succeeded` or `Failed` (5 minutes max).
* Attachment types are limited to ones ACS accepts (`.txt .csv .json .zip .xlsx .pdf .log .xml`). The total
  message is kept under ~7 MB (ACS's ~10 MB limit includes Base64 overhead). When it would be larger, the largest
  attachments are left out and the e-mail says so; everything is still in the workflow artifacts.
* Notifications never fail a pipeline (unless `notify.py --require`); a missing configuration produces a warning
  and `NOT_CONFIGURED`.

## 6. Dry run

`scripts/patch-all.sh --email-dry-run` (or `notify.py --dry-run ...`) builds every message and writes previews
to `output/email-preview/*.json` (recipients, subject, text, HTML) without contacting ACS.

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
| `ACS rejected the credentials (HTTP 401)` | wrong key, or the key belongs to another resource than `ACS_HOST` |
| `ACS_KEY is not valid Base64` | copy the *key*, not the connection string (or use `ACS_CONNECTION_STRING`) |
| HTTP 400 `InvalidSenderUserName` / `DomainNotLinked` | `ACS_FROM` must be a MailFrom address of a domain **connected** to this resource |
| Status `Failed` with a recipient error | the address bounced or is suppressed; check *Insights* in the ACS resource |
| Mail lands in spam | use a verified custom domain with SPF and DKIM |
| `NOT_CONFIGURED` | one of `ACS_HOST`, `ACS_KEY`, `ACS_FROM` missing in that job |
| A re-run sent nothing | expected for the same execution (`DUPLICATE_SKIPPED`); start a new run to send again |
