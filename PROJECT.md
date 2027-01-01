# Zon Appliance / Zonited Project Context

The platform implementation consumes two public developer repositories alongside the four appliance repositories.

| Repository | Responsibility |
| --- | --- |
| `zon-api` | Public OpenAPI contracts and validation |
| `zonapp-kit` | Public SDK, simulator, starter and packaging tools |
| `appliance-code` | Product services, private API bindings, catalogs and Helm charts |
| `appliance-ui` | Internal platform UI and its runnable image |
| `appliance-ctl` | `zonctl`, signed-bundle validation, K3s/Helm lifecycle, storage and diagnostics |
| `appliance-release` | Build/publish orchestration, signed offline bundle assembly and release verification |

The handoff is:

```text
reviewed Zonapp builds → locked release staging → appliance-code release-input
→ appliance-release signed packs → appliance-ctl target install
```

Signed builds pair the platform and standalone UI commits in
`configs/signed-sources.env`. Release assembly checks the UI's platform
revision and generated API contract against the pinned platform checkout.

## Functional model

- The bootstrap appliance administrator is a console administrator, not an
  operator staff member.
- Initialization creates one persisted `default-operator-account`.
- Bootstrap operator credentials create a human operator user linked to that
  account. Multiple operator staff users can share the account.
- Ordinary appliance users remain supported separately.
- `provider-svc` owns provider profiles, provider staff and platform business
  tools. `offering-svc` owns offering definitions, operator availability,
  provider participation and approval history.
- Provider profile completion needs no approval. Offering participation is
  auto-approved and enabled by default for the current stage; manual approval
  and history remain supported.
- Business tools are platform-wide and independent of operator offerings.
- The foundation contains no water-can business logic. Future applications use
  explicit APIs or isolated modules and own their own rules, data and UI.
- Console, operator, provider and customer sessions are separate audiences.
  Hostnames select entrypoints but never grant authorization.
- The planned Zonity Admin Team shares the Provider login and work WhatsApp
  destination while keeping Admin Team authority scoped to the Zonity. Follow
  [the product ADR](https://github.com/zoncaesaradmin/appliance-code/blob/main/docs/adr/0015-zonity-office.md)
  for phone exclusivity, approval policy and shared entry rules. Use
  [the cutover plan](https://github.com/zoncaesaradmin/appliance-code/blob/main/docs/zonity-office-plan.md)
  for release dependencies and fresh-install verification.

## API and UI rules

- OpenAPI is the stable product boundary for UI, clients and services.
- Public OpenAPI sources live in `zon-api`. Appliance-code imports pinned
  contracts and owns private definitions and implementation bindings under
  `docs/openapi/source/`.
- API routing uses stable service/domain prefixes, not endpoint-suffix
  exceptions.
- UI mutations refresh only the affected card/resource or bounded collection;
  avoid full-page reloads and redundant fetches.
- Console UI keeps the appliance palette. Operator, provider and customer
  application UI uses the Zonited brand palette.

## Release and verification rules

- The production package is a signed, pinned, air-gapped bundle.
- Target installation and runtime must not require public internet access.
- Product artifacts, release packaging and `zonctl` must be changed as one
  producer/consumer chain when a shared contract changes.
- `make verify` is required in every edited repository.
- Local API tests and coverage are separate from deployment and run only when
  `--verify-local` is explicitly supplied. Installed health/API checks remain
  part of the release loop.
- Fresh factory-reset installation is the development data baseline. Do not
  add historical application-data migration work unless explicitly requested.
- Do not run real target/build-host release commands unless the user explicitly
  authorizes the exact run in the current chat.

## Change checklist

1. Identify the owning service/module and every producer/consumer.
2. Update the API contract, implementation, route mapping, client and tests
   together when an API changes.
3. Walk product source → release-input → signed bundle → `zonctl` preload →
   Helm values → running service → API/UI verification for packaging changes.
4. Review the complete diff for unrelated changes before handoff.
