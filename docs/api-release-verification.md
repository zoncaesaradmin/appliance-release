# Release API verification

## R01: required local preflight

The normal devhost build/publish path runs `make verify-api` in the existing
local appliance-code checkout before its first SSH/scp operation. The release
loop uses the same path. No personal configuration key or additional config
file is required. The existing `APPLIANCE_CODE_DIR` override selects the checkout;
otherwise it is the sibling of appliance-release.

The checkout must exist, be clean, and have HEAD exactly equal to the locally
available `origin/main` commit. This guard intentionally has no dirty-tree bypass
and rejects missing tracking refs, ahead, behind, or divergent revisions. It does
not fetch private source. The product-owned target must fail for missing test
prerequisites, failed SQL/contract/workflow/coverage checks, or omitted mandatory
lanes; release does not duplicate its implementation.

Each invocation replaces `metadata/api-preflight.json`, recording the command,
exact revision, timestamps, exit code, and retained `logs/api-preflight.log`.
The revision and clean-tree guard are checked again after execution. Failure
stops the normal path before build-host access. A build-reuse attempt does not
rerun this gate against a newer source and claim evidence for the old bundle;
its report requires the preflight metadata from the original build run.

This proves the local tested revision. Installed runtime/source identity must
also be compared before claiming the same candidate was exercised remotely.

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

The client checks require HTTP 200 for login/session/operators and MCP success
responses, with JSON media type for the early authenticated checks. Session
identity must match the requested session user; the operator list must be an
array. Unexpected redirects, unexpected 2xx statuses, authorization failures,
and malformed response shapes fail. Client evidence starts failed and becomes
passed only after all checks, including the artifact checks, finish.

The summary includes API preflight revision/evidence, preserves genuine warning
states, and treats failed/missing required evidence as failure. Shell fixtures
prove a warning-only run and an independent smoke failure with exit code 7. Local
HTTP fixtures cover redirects, unexpected successes, unauthorized/forbidden
responses, wrong session identity and invalid list shape.

## R02: installed client integration boundary

The agreed route requires no new product pack: the public contract at
`services/controlplane-ui/public/api-contract-v1.json` is delivered through the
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
and self-signed TLS policy. The adapter requires matching successful preflight
evidence and a clean matching checkout before and after execution. It records
`metadata/installed-api.json` with revision, contract digest and individual results.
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
console session access when supplied, checks provider and commerce protected-route
rejection (or disabled routes), and, when provider management is enabled, uses a
supplied operator session for provider/catalog reads and rejects supplied console
authority there.
The signed UI contract must be anonymously accessible with JSON MIME; denied,
redirected, missing or stale assets fail verification. The client also checks
the runtime `/version` commit independently of contract identity, so a previous
build with an unchanged specification fails. Existing builds stamp an abbreviated
Git commit; release resolves it uniquely in the trusted checkout and requires the
full commit to equal the preflight revision. Missing/unknown/ambiguous revisions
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

## Local validation

`make verify` in appliance-release includes preflight fixture repositories, target
shell fixtures with a local fake SSH executable, HTTP client fixtures, and report
fixtures. It does not execute the source product full gate or contact real hosts.
The full gate runs when the actual devhost build/publish path is authorized.
