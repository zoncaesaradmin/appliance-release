# Release API verification

## R01: separate local verification

Deployment does not run local unit/integration tests, React tests or coverage by
default. Set `ZON_WS` and run `make verify-api` from appliance-release to
explicitly forward the complete suite to appliance-code. The direct command
uses the same checkout.

```sh
export ZON_WS="$HOME/ws"
make -C "$ZON_WS/appliance-code" verify-api
```

Append `--verify-local` to `run-release-from-devhost.sh` or `run-release-loop.sh`
to opt in to the same suite before deployment. Failure stops before remote work;
output is retained in `logs/local-verification.log`. The release runners use
`$ZON_WS/appliance-code` for local verification.
The loop runs the requested suite before its commit/push step on each attempt.
It forwards `--verify-local` and that attempt's successful result to the child
runner, so the suite runs once per attempt. Its log survives repository cleanup
and is copied into the child run's `logs/local-verification.log`. A failed suite
stops before commit/push, dependency seeding, build, publish or target operations.
The product-owned suite retains its SQL, contract, workflow and coverage checks
and evidence. It is independent of deployment receipts; there is no automatic
test gate, required local-test receipt, or claim that deployment ran these tests.

Deployment still validates source/ref identity, signed artifacts, installed
health and the short public API smoke checks. Local test failures cannot be
silently treated as success when `--verify-local` was explicitly requested.

## R03: honest status and response assertions

`verify-target.sh` preserves original remote command exit codes. One classifier
interprets the structured status/verify envelopes, including pretty JSON. Healthy
verification produces no ingress warning. Empty artifact failures with a valid
receipt do not establish an ingress-only diagnostic failure.

The configured ingress exception applies only to status evidence identifying the
absent ingress-route condition, with other health checks healthy. It cannot clear
verify, smoke, UI, artifact/DNS readiness, or cluster failures. Invalid envelopes,
failed verification, and the former null `entriesFailed` schema error fail closed.
The existing `allow_verify_schema_bug` key is accepted for configuration continuity
but no longer permits invalid verification evidence.

The client checks require HTTP 200 and JSON responses for login, session, and
operator list requests. Session identity must match the requested user, and
the operator list must be an array. Unexpected redirects, unexpected 2xx
statuses, authorization failures, and malformed response shapes fail. Client
evidence starts failed and becomes
passed only after all checks, including the artifact checks, finish.

The summary includes installed API revision/evidence, preserves genuine warning
states, and treats failed/missing required evidence as failure. Shell fixtures
prove a warning-only run and an independent smoke failure with exit code 7. Local
HTTP fixtures cover redirects, unexpected successes, unauthorized/forbidden
responses, wrong session identity and invalid list shape.

## R02: installed client integration boundary

The agreed route requires no new product pack: the public contract at
`docs/openapi/public/api-contract-v1.json` is delivered through the
existing signed UI image. Private paths stay out of that public artifact.

The external read-only client belongs to appliance-code/e2etests. A trusted,
revision-matched local checkout may run that client on the devhost; no source,
test tooling, or public dependency download belongs on the target. Local client
execution resolves the module-selected Go toolchain from the local cache with
`GOPROXY=off GOSUMDB=off`, then runs with `GOTOOLCHAIN=local GOWORK=off` and readonly
module resolution. Missing tools fail; no runtime download or target-side client
installation is introduced.

`verify-client-access.sh` calls `installed-api-checks.py` after authenticated
checks. It invokes the product-owned `cmd/api-smoke --product-smoke` mode with
`--base-url`, `--contract-file`, `--expected-profile`, `--expected-revision`, and the existing connect-IP
and self-signed TLS policy. The adapter requires a clean source checkout matching
`origin/main` before and after execution, independently of local tests. It records
`metadata/installed-api.json` with revision, contract digest and individual results.
Product requests use `install.public_origin`, or the appliance-name/DNS origin
when available, falling back to the client base URL for standalone checks without
that install identity. A configured/resolved target IP controls the connection,
while HTTP Host and TLS SNI retain the public hostname. Thus an IP-based console
check does not accidentally test host-scoped customer APIs using an IP Host header.
The receipt records the actual product origin separately from the console URL.
With Cloudflare TLS termination and an explicit direct HTTP client URL, product
checks retain HTTP for the origin's web entrypoint while preserving the public
hostname. Normal Traefik TLS checks retain HTTPS and TLS SNI.
Explicit `install.provider_origin` and `install.operator_origin` are forwarded
through the release adapter as `--provider-origin` and `--operator-origin` to
the product-owned smoke client. Empty values remain absent: audience default
resolution belongs to zonctl/product runtime evidence, never a second release
hostname derivation. Direct Cloudflare checks apply the same HTTP transport
conversion to explicit audience origins, retaining their configured hostnames.
For direct target probes, external HTTPS ports are removed: console, public,
provider, operator and artifact probes use HTTP port 80. Explicit HTTP probe URLs
already name a direct listener, so their supplied ports remain intact. Without
an explicit target connection (or IP URL), external HTTPS origins retain their
configured ports. This affects verification URLs only, never install config or
business origins.
Install metadata records the requested public/provider/operator/channel origins;
the installed API receipt records both requested and resolved audience origins.
When provider management is installed, the product client consumes the existing
`/host-metadata.js` bootstrap JSON prefix, rather than deriving audience DNS
labels. Empty installed hostnames use shared-host login paths; configured
distinct hosts use root documents. The resolved provider endpoint must expose
its protected API (401); operator reads and console-authority rejection use the
resolved operator origin. Explicit differing ports come from configured flags.
Missing, empty, mismatched or failed product evidence cannot become success.
Failed product checks retain a bounded `failureCode` and a `failedCheck` with
name, HTTP status and `ok: false`, including failures before the first successful
check. For example, a missing public contract reports `public-contract`, HTTP 404
and `unexpected_status`. The adapter formats only recognized codes/check names;
raw response bodies, subprocess stderr and credentials remain excluded. A client
that fails before emitting valid evidence is reported as a tooling/build/input
failure rather than being confused with a particular HTTP assertion.

The product client compares `/api-contract-v1.json` byte-for-byte by SHA256 with
the local tested public contract. It reads installed capabilities/profile, checks
console session access when supplied, checks that the provider route is protected
from anonymous access at the configured application origin, checks commerce
protected-route rejection (or disabled routes), and, when provider management
is enabled, uses a supplied operator session for provider/catalog reads and
rejects supplied console authority there. The provider API may correctly return
either 404 (route not exposed) or 401 (route exposed but unauthenticated) on
that origin; both deny provider data. The separate resolved provider-host check
requires 401 when provider management is enabled, and publicly reachable audience
login documents are checked without creating sessions.
With an operator session, one additional `operator-overview` GET validates the
bounded dashboard projection on `/api/v1/operator/overview`: nonnegative exact
counts, explicit provider-statistics availability, and at most five recent rows.
It retains the existing service/catalog reads and does not claim to measure SQL
queries; owner integration tests enforce the SQL budget. Absent operator sessions
record this check as unrun rather than issuing an unauthenticated request.
The signed UI contract must be anonymously accessible with JSON MIME; denied,
redirected, missing or stale assets fail verification. The client also checks
the runtime `/version` commit independently of contract identity, so a previous
build with an unchanged specification fails. Existing builds stamp an abbreviated
Git commit; release resolves it uniquely in the trusted checkout and requires the
full commit to equal the source revision. Missing/unknown/ambiguous revisions
fail. Installed capabilities must explicitly include the required `base` capability.

The console token is supplied as `APPLIANCE_ACCESS_TOKEN`. The operator token is
supplied as `APPLIANCE_OPERATOR_TOKEN`, or obtained from the normal operator login
using the existing configured bootstrap operator username and shell password.
Console authority is never substituted for operator membership. The product
client performs GETs only; release authentication creates sessions but no provider
OTP, profile, catalog, approval or customer data. Bootstrap remains optional.
When bootstrap is requested its credentials remain required. Otherwise, absent
credentials leave the corresponding authenticated checks explicitly unrun;
provided credentials must pass login and all applicable assertions. Public
contract, runtime/profile and anonymous authorization checks always run.
The product report, client metadata and final JSON/Markdown report retain the
unrun checks with `warning` status, never full authenticated success. Missing
operator credentials do not prevent testing supplied console authority rejection.
Login passwords stay out of command arguments, and retained login responses
redact tokens/cookies. No new personal config file or key is needed.

Installed client verification runs after fresh and retained-data/upgrade installs,
independently of whether bootstrap ran. The final report includes `installedAPI`;
missing required evidence fails. It does not claim authenticated provider/customer
workflow coverage when those sessions were not supplied; stateful workflow
coverage remains in the full local API lane.

Fixture-client tests are local evidence only. No actual installed ingress,
provider/operator/customer session, or real target verification is claimed by
this work. The primary UI ingress and development proxy reserve `/api` at path
boundaries so public `/api-contract*` assets reach the signed UI static host.
Other protocol routes and their authorization policy remain unchanged. No image
pin, runtime-config, storage, bootstrap creation, install or reset changes are
needed for this correction.

## Installed Water Can and Bills smoke

The client selects supported app-specific probes from the successful target
verification run. `zonctl status` emits mini-app workload checks from the
install receipt, which records the selection resolved from the verified signed
catalog for the installed profile. Water Can and Bills have dedicated probes
today. A profile without either app has no Water Can or Bills checks or
credential requirement. A profile with one app runs only its probes. Future
apps can add their own certification checks without changing the base appliance
verification requirements. For a standalone client run, use the same run
directory as `verify-target.sh`.

For selected apps the client sends customer and provider GET requests through
ingress and requires HTTP 401 or 403 without a session. Authorized Water Can
requests check the deployed workspace response. Authorized Bills
requests check the customer bills response and the provider or Admin Team
billing context. The Admin Team check reads the current UTC month. A supplied
denied scope must return HTTP 403 even with the billing session.

Enable the authenticated mini-app gate in the **disposable certification**
install role file:

```yaml
client_verification:
  mini_apps:
    require_authenticated: true
    sessions_file: /absolute/path/mini-app-sessions.json
```

All authenticated probes for the selected, supported mini apps must then run
and pass, including the Bills scope denial when Bills is installed. Missing
credentials or incomplete evidence fail `clientVerify` and preserve the
installed appliance and report. In production, leave
`require_authenticated: false` (the default). The verifier completes the
mandatory public checks and installed-app anonymous denial checks independently
of optional test sessions. Expired or invalid supplied mini-app sessions and
other authenticated probe failures are retained as warnings with check evidence;
failures of mandatory public or anonymous checks still fail the verification.

For event-delivery appliances, use dedicated test accounts and a protected
session file with mode `0600`, outside the repo. The existing
`APPLIANCE_MINI_APP_SESSIONS_FILE` environment variable overrides `sessions_file`.
Use existing browser
session **values**, with the intended HTTPS origin for each. The customer
session uses `__Host-app_session`. Provider and Admin Team sessions use
`__Host-provider_session`. The file may contain the following entries.

```json
{
  "customer": {"origin": "https://app.example.test", "session": "<customer session value>"},
  "provider": {"origin": "https://provider.example.test", "session": "<Water Can provider session value>"},
  "bills": {
    "origin": "https://provider.example.test",
    "session": "<Bills staff session value>",
    "zonityId": "<Zonity assigned to this Admin Team member>",
    "deniedScopeId": "<another Zonity outside that assignment>"
  }
}
```

For a deployment using the existing Internal Provider billing path, supply
`providerId` in place of `zonityId` and use a provider ID outside that
session's access for `deniedScopeId`. Omitted sessions or denied scopes appear
as unrun checks with warning status in optional mode and fail the disposable
certification gate. Browser
credentials go only to the specified HTTPS workspace host. With direct HTTP
probes behind a TLS-terminating edge, authorized checks use the configured
HTTPS endpoint. Reports retain check names and outcomes without cookies,
scope IDs, or billing response bodies.

### Automated sessions on disposable appliances

When the appliance is explicitly installed with
`install.auth_service_otp_delivery_mode: local`, the release verifier can
authenticate pre-enrolled test actors on every run without retaining browser
sessions. Configure an absolute, protected `local_otp_actors_file` in place of
`sessions_file`:

```yaml
client_verification:
  mini_apps:
    require_authenticated: true
    local_otp_actors_file: /absolute/path/mini-app-test-actors.json
```

The actor file contains test phone numbers and the Bills scope to test:

```json
{
  "customer": {"phone": "+12025550101"},
  "provider": {"phone": "+12025550102"},
  "bills": {
    "phone": "+12025550103",
    "zonityId": "<assigned Zonity ID>",
    "deniedScopeId": "<other Zonity ID>"
  }
}
```

The `providerId` alternative is supported for a legacy Internal Provider
billing actor. The actors and memberships must already exist on the disposable
appliance. The verifier checks the deployed auth-service delivery mode and
uses its configured HTTPS origins, dials the configured target IP, requests
normal OTP challenges, and retrieves their codes through the existing
node-local development inbox. It passes temporary cookie sessions to the
product-owned read-only smoke client and revokes those sessions on completion.
Local OTP requires the devhost config, direct target connection, and SSH access
to the disposable node. The local inbox is never used on an event-delivery
appliance. For event delivery, renew dedicated test sessions through the normal
sign-in flow when they expire.

The installed API receipt records the authentication policy and credential
source along with each check result. Business data is only read during the
checks; disposable session acquisition does not submit orders, deliveries,
bills, or payments.

## Local validation

`make verify` in appliance-release includes source fixture repositories, target
shell fixtures with a local fake SSH executable, HTTP client fixtures, and report
fixtures. It does not execute the source product full gate or contact real hosts.
The full product suite runs only through its explicit target or `--verify-local`.

The existing JSON/Markdown release report includes stage durations and reasons
for build/reuse decisions. `metadata/stages-*.jsonl` retains stage boundaries,
exit status and recovery state even when a command fails before writing its
normal receipt. Failed or incomplete recorded stages cannot become success.
Retry summaries use the current attempt while the journal retains earlier
failures. Build-host stages arrive through `build-publish.json`; no extra remote
probe or cache bypass is introduced. Timings are measurements of the executed
stages, not a claim of measured deployment speedup.

Post-install verification failures stop the release loop. They do not trigger
another install, data-discard reset or dependency seed. Install-stage failures
can still reuse the verified signed bundle, and known build-input recovery keeps
its existing bounded retries. This avoids repeating a full installation for the
same failed API assertion without weakening any required check.
