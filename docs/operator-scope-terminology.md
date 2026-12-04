# Operator-scope terminology

The appliance has one business boundary: the **operator scope**. The operator
owns the appliance and its control-plane users. The tenant concept is removed
from installer and product workflows.

`default-operator-scope` is an internal stable marker used by Geo and
application-identity records. It is not an installation prompt, a user-entered
value, or a console field. Operator users are created through the control-plane
operator-user API and receive the operator-member role.

Installer and upgrade requirements:

- Do not create or configure tenant records, tenant members, or tenant roles.
- Preserve existing users, roles, zones, channels, memberships, and onboarding
  state during upgrade.
- Ensure Geo migrations rename legacy `tenant_id` data to
  `operator_scope_id` and map the old tenant-only access value to `operator`.
- Forward only trusted operator-scope headers between the control plane, Geo,
  and application identity.
- Keep packaging capabilities, operator-enabled offerings, zones, providers,
  and offerings as separate concepts. This terminology decision does not
  change the signed bundle or capability model.

See the product implementation record in
`appliance-code/docs/adr/0014-single-operator-scope.md`.
