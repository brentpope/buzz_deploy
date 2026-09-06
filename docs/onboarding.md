# Guided setup
Run `./buzz-deploy setup` over SSH with an interactive terminal. It guides owner identity, local/public exposure, ports/domain, final review, private config creation, static validation, optional Docker preflight/launch, and client connection instructions. Enter back or quit at prompts; Ctrl-C/EOF preserve draft answers. Re-run setup to resume. Existing secrets are handled by native reconfigure, never copied into onboarding.json.

`./buzz-deploy setup --status` exits 3 until the wizard has validated a configuration whose fingerprint still matches. The runtime health field explicitly requires a current native status check. Historical init scripts remain supported; setup never claims they completed the guided workflow.

The deployed package is a Buzz relay stack, not an installed coding-agent workstation. LLM subscriptions, coding tools and client identity private keys are configured in the connected client. No unused LLM credential form is added. Owner/member authentication and a real client connection require the user's identity and remain manual validation after local tests.

Nonsecret progress is stored privately in .buzz-deploy/onboarding.json. Public exposure is reconfirmed before applying. Native initialization generates secrets and uses its existing operation lock; no services start just from answering questions. A configured stack is distinct from a running stack. This branch builds on wip/rejected-release-review and does not approve that baseline for release.
