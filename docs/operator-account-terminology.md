# Operator-account terminology

The appliance has one business boundary: the **operator account**. The operator
owns the appliance and its control-plane users. The tenant concept is removed
from installer and product workflows.

`default-operator-account` is an internal stable marker used by Geo and
application-identity records. It is not an installation prompt, a user-entered
value, or a console field. Operator users are created through the control-plane
operator-user API and receive the operator-member role.

Fresh-install requirements:

- Do not create or configure tenant records, tenant members, or tenant roles.
- Create the default operator account during initialization and use
  `operator_account_id` for Geo and application-identity records.
- Forward only trusted operator-account headers between the control plane, Geo,
  and application identity.
- Keep packaging capabilities, operator-enabled offerings, zones, providers,
  and offerings as separate concepts. This terminology decision does not
  change the signed bundle or capability model.

See the product implementation record in
`appliance-code/docs/adr/0014-single-operator-account.md`.
