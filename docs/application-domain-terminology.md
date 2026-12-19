# Application domain terminology

> Superseded for appliance scope by
> [operator-account-terminology.md](operator-account-terminology.md). The product
> has one operator account; references to tenants below are historical planning
> material and must not be used for new APIs, UI, or installer workflows.
>
> For the planned Zonity Admin Team and Service Provider work types, use
> [the product ADR](https://github.com/zoncaesaradmin/appliance-code/blob/main/docs/adr/0015-zonity-office.md).
> It defines the shared Provider entry and the exclusive work type for each
> verified phone.

This document is the terminology contract for the customer and provider sides
of Zonited. It is a naming and ownership contract only. It does not add
provider onboarding behavior.

## Canonical nouns

| Term | Meaning | Ownership |
| --- | --- | --- |
| Operator | Organization that operates one or more application tenants. Zonited Solutions is the initial operator, not a provider. | Operator/platform administration |
| Tenant | Technical isolation and policy boundary for one operator context. `tenant_id` remains the stable partition key; the current fallback is `default-tenant`. | Identity and application policy |
| Zone / microzone | Authoritative small physical area, boundary, center, tenant scope, type, and Geo-created opaque ID. Within the platform, “zone” always means this microzone. | GeoData |
| Zonity | User-facing logical community represented by a Geo microzone in the current model. Its physical type is currently `residential` or `commercial`. | Application domain, using GeoData references |
| Member | Application user with membership in zero or more zonities. | Identity/application membership |
| Provider | Independent organization that delivers one or more offerings. A provider may participate in multiple operators, tenants, or zonities only through explicit assignments. | Provider domain |
| Offering | Customer-facing thing a provider makes available. Use this instead of “service” for business catalog items. | Provider/catalog domain |
| Capability | Application functionality enabled for a tenant or zonity. It is not a provider or an offering. | Application policy |
| Channel | A web entrypoint or communication endpoint with a stable `channel_id` and an audience policy. | Identity/channel integration |

“Service” remains valid for a deployable backend service such as Ordering or
GeoData. It is not the preferred name for a customer-facing provider item.

## Identity relationship

There is one application user identity. Member and provider roles are scoped
relationships, not mutually exclusive user types.

The same person may be:

- a member of one or more zonities;
- a representative of a provider organization;
- a provider representative in one tenant or zonity; and
- an ordinary member in another tenant or zonity.

A phone number is a login attribute. It is not a provider ID, tenant ID,
microzone ID, or authorization grant.

## Operator, tenant, and provider boundaries

`tenant_id` identifies the operator-controlled application boundary. A
provider is not a tenant and must not be represented by the operator's
`tenant_id`.

Zonited Solutions owns and operates the initial tenant. It is not seeded or
treated as a provider. Providers are independently onboarded organizations
that receive explicit, scoped approval and offering assignments.

Provider participation is explicit at the relevant scope:

```text
operator/tenant
  -> zonity / Geo microzone
  -> offering enabled for that scope
  -> provider approved for that offering
  -> provider enrollment in that zonity
```

Provider organizations may participate in more than one tenant or zonity only
when each relationship is explicitly assigned and authorized.

## GeoData and zonity IDs

GeoData creates the stable opaque identifier for a physical microzone. Within
the platform, the canonical technical concept is `zone`, and the semantic
cross-service identifier is `geo_zone_id`.

The current application implementation still uses compatibility names such as
`identity_zones`, `zone_id`, and `/zones` in database tables and wire paths.
Those names carry the same Geo-created microzone identity; new cross-service
contracts should use `geo_zone_id`. They do not define a second
`geo_microzone_id`, `zone_zone_id`, or application-generated `zonity_id`.

New domain documentation should use:

- **zone** or **microzone** for the technical GeoData concept;
- **geo_zone_id** for the semantic cross-service identifier;
- **zonity** for the user-facing logical community; and
- **zonity name** for user-visible selection and messaging.

The technical ID normally does not need to be displayed to an end user.
Geometry, center coordinates, and physical identity remain owned by GeoData.
Identity and other application services keep references and policy state; they
must not copy the authoritative geometry.

### Zonity type

The current physical zonity types are `residential` and `commercial`. The type
is stored with the physical Geo zone so the tenant scope and classification
are assigned atomically at zone creation. Identity keeps a synchronized
onboarding reference; it does not make a second classification decision.

New zones default to `residential`. The platform does not infer the type from
coordinates, boundary shape, zonity name, or the user's location. When an
authorized tenant/platform staff workflow creates or classifies a zonity, it
must explicitly choose `commercial` when applicable. Tenant scope is selected
from trusted server-side context; the Geo UI currently displays the resolved
tenant read-only and falls back to `default-tenant`.
There is no public customer type picker in the current onboarding flow.

## Channels and the provider app

The customer application remains at `/app` with its existing customer channel.
The future provider-facing application is a separate presentation surface,
currently named **Partner** for a short user-facing label:

- future web origin: `partner.zonited.com`;
- future web route: `/partner/login`; and
- future channel IDs: `partner-web` and `partner-whatsapp-main`.

“Partner” is only the entrypoint/channel label. The backend audience and
domain entity remain `provider`. A channel ID selects policy and onboarding
context; it never grants provider authority by itself.

The provider WhatsApp number is a separate channel endpoint from customer
WhatsApp. Both channels must call shared application contracts, while
provider-specific message translation remains inside Channel Integration.

## Provider management boundary

Provider Management is a separate application service, like Ordering. It may
use Identity for authentication, principal resolution, user IDs, tenant
context, roles, and channel policy, but it owns provider organizations,
provider representatives, approval state, offerings, and provider
enrollments.

This terminology pass does not create that service or any provider workflow.
It only ensures that existing identity, channel, UI, and architecture
contracts do not reserve “vendor” for the future provider domain or confuse a
Geo microzone with a user-facing zonity.

## Naming rules

- Use `provider`, never `vendor`, for the business participant.
- Use `partner` only for the short provider-facing UI/channel surface.
- Use `zone` for the platform's technical microzone concept and `geo_zone_id`
  for the semantic cross-service identifier. Preserve `zone_id` in existing
  database and wire contracts until a deliberate migration. “Microzone” may be
  used when clarity requires the physical meaning.
- Use `zonity` in user-facing application prose.
- Use `offering` for a provider's customer-facing catalog item.
- Use `service` for a deployable/runtime software service.
- Do not introduce `geo_microzone_id`, `zone_zone_id`, or a separate
  `zonity_id`. `geo_zone_id` is the semantic name for the shared Geo-created
  identity.
