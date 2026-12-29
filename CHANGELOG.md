# Changelog — k9o (Ruby)

## 1.6.0

### Upgrading from 1.5

- The platform's address is now `api.k9o.dev`. The old address, `api.k9o.io`, has been switched off, so earlier versions cannot connect on their default address: upgrade, or set the base URL to `https://api.k9o.dev` (your organization's own address is `https://<org>.api.k9o.dev`). Change any `k9o.io` address in your configuration, network allow-lists and content security policies too.
- The custody mode `CONFIDENTIAL_WORKLOAD` is called `SKR`. The old name is gone, with no alias.
- A project no longer has a product scope: `product_scope` is gone from the project record and from creating and updating a project. Every product can be used in every project.
- Binds Kibo core 2.18.1. A KMS or Vault redirect is refused with `K9O_REDIRECT_REFUSED`. New optional `provider_config[:vault_redirect_allow_origins]` (Vault only, unset by default) lists the node origins a redirect may be followed to.
- Upgrade the gateway first or together: the wire JSON is snake_case, this release needs a gateway of the same generation, and the gateway refuses the old camelCase spellings (400 `K9O_RETIRED_WIRE_KEY`).
- Values handed to you as the gateway sent them (answer hashes and `KError#context`) carry snake_case names; typed names are unchanged.
- A step-up hook returns `proof` as an object (`{ code: }`, `{ jws: }` or `{ response: }`), not a string.
- Anything of yours that reads the step-up challenge reads `scope_set_root`, `min_tier`, `max_age_sec`, `single_use` and `rp_id`.
- A migration's bucket rules are `policy.buckets`; the old storage type is gone.
- A new migration uses snake_case names throughout: `owner_column` and `cross_border_basis` in `residency`, `depends_on` and `target_column` in `references`. The gateway refuses the camelCase forms and names the right one. Leave a migration that is already applied as it is, old key names included: the gateway skips it when it is sent again unchanged, and refuses it when it was edited.
- Functions deploy to the `sandbox` tier only, and a `bun` deploy of a `.tar` artifact must set `packaging` to `image`.
- The `audit.query` filter for the event type is `type`; the old event type filter is gone.
- Kibo on Linux needs glibc 2.34 or newer on x86-64 (Red Hat Enterprise Linux 9, Ubuntu 22.04, Debian 12) and glibc 2.28 or newer on arm64 (Red Hat Enterprise Linux 8, Ubuntu 20.04, Debian 11). Alpine and other systems without glibc are not supported.
- The gateway answers 400 `unknown_descriptor_key` when a new migration, its `policy` or its `create_table` carries a key it does not know; it used to ignore such keys. A migration takes `version`, `slug`, `up`, `down` and `policy`; `policy` takes `collections` and `buckets`; `create_table` takes `name`, `columns` and `indexes`. If you keep your own notes in a migration file, take them out of new migrations.
- Barbican: the metering hint that `inspect` takes is `governed_op_class:`, and the verdict's field is `governed_op_class_hint`. The classes are `standard`, `semantic` and `brokered`. Any other value is refused with `K9O_BARBICAN_INPUT_INVALID` (reason `unknown_governed_op_class`) and there is no verdict; the earlier names and values are gone, with no alias.

### Breaking (names and ids in requests)

- Names and ids are always escaped in request addresses, and a name that is only dots is refused.
- `update()` and `delete()` take one filter, on `id`, and refuse any other filter, `limit`, `cursor` or `count`; a query refuses a second filter on the same column and a filter on a column with a reserved name.

### Breaking (project id)

- `K9o::Kibo.encrypt` and `K9o::Kibo.decrypt`: `EncryptInput` and `DecryptInput` have a new required field, `project_id:`: the id of the project the client uses. It is bound into the envelope, so an envelope sealed for one project does not open for another. An empty one raises `K9O_INVALID_FIELD_VALUE` before the core is called.
- Envelopes made by `K9o::Kibo.encrypt` in earlier versions do not open with this version. Open them with the earlier version and seal them again. Ciphertexts of `K9o::KiboClientCore` still open.
- The credential field of these records is `kms_credential:` (before: `kms_cred:`).
- `K9o::Kibo.encrypt` and `K9o::Kibo.decrypt` refuse a Kibo core that does not declare that it binds the project id (`K9O_CRYPTO_PROJECT_BINDING_UNSUPPORTED`), before the core is called. They need `zk-bundle-v2.18.0` or later.
- The core refuses an `encryption_context` key that starts with `kibo:` with `K9O_INVALID_FIELD_VALUE`.
- `K9o::KiboClientCore` hands its `core:` the credential as `kms_credential:`, so it needs the same core. A `core:` object of your own reads that name.

### Security (Rampart receipts)

- `rampart.verify_receipt` checks the Ed25519 key and signature itself before OpenSSL or the built-in verifier evaluates it: it refuses a public key of small order, a non-canonical key or R, a signature that is not 64 bytes and an S that is not below the group order. Both verifiers accepted small-order keys, for which one signature can verify for any receipt. The refusal reason is `:signature`, as before. `K9o::Ed25519.verify` is the only public verifier: `verify_native` and `Pure.verify`, which do not refuse a small-order key on their own, are private.

### Fixed (wire names)

- The gems for Linux (x86-64 and arm64), macOS (Apple silicon and Intel) and Windows (x86-64) include the Barbican engine, so `K9o::Barbican.new` works after `gem install k9o`. On Linux, the Barbican engine needs glibc 2.34 or newer on x86-64 and arm64. Alpine and other systems without glibc are not supported.
- Every account can read the files of the platform gems. The platform gems of 1.4.0 to 1.5.2, installed by root, could not be loaded by another user.
- A step-up refusal that no proof can meet (`context.step_up.unsatisfiable`, or reason `session_required`) is returned at once: the step-up hook is not called, and an authentication migration's export is not sent.
- The approval request is sent as `require_approval`, an upload sends its type as `content_type` and reads `last_modified`, and the raw SQL answer is read as `truncated_by`, `raw_query` and `row_count`, the names the gateway uses. Public names are unchanged.

### Breaking (wire names)

- An event-trigger function's payload names the project, the commit time and the delivery id `project_id`, `triggered_at` and `event_id` (before: `projectId`, `triggeredAt`, `eventId`). A function that reads them reads the new names.
- Live stream frames are read with the gateway's snake_case names (`event_type`, `occurred_at`, `event_id`), the names replay answers already use. The old camelCase frames are not read. The SDK's own event names are unchanged, and the platform's keys of an `audit.*` payload (`actor_id`, `actor_kind`, `target_kind`, `target_id` on the wire) are `actorId`, `actorKind`, `targetKind` and `targetId`, live and replayed. Row `values` and your own payloads are untouched. A replayed event has `eventId`, as a live one does.
- A rollup stream reads `cell_key` (still `cellKey` in the SDK) and sends its start position as `?from_sequence=`.
- The `manifest` of `analytics.upload` is sent with `display_name`, `partition_by`, `residency_class` and `storage_target.binding_id`, the spelling of the JSON create body.
- The step-up challenge is read, and the `x-k9o-step-up-proof` header is sent, with the gateway's snake_case names (`scope_set_root`, `min_tier`, `max_age_sec`, `single_use`, `rp_id`). The SDK's own names do not change; the old spellings are not read.
- A `query` result's `meta.truncated_by` is read as the gateway sends it.
- `K9o::Realtime::CollectionRow` is a frozen `Struct`, so the gem loads on a Ruby without `Data`.

### Breaking

- The gateway's JSON is now snake_case and it refuses the old camelCase spellings (400 `K9O_RETIRED_WIRE_KEY`), so this release needs a gateway of the same generation. Method names and keyword parameters are unchanged; the SDK sends the new names. What changes for your code:
  - Answers are the gateway's own hashes, so you read `created_at`, `custody_mode`, `next_cursor`, `affected_ids` and so on, and the RBS signatures say the same. A pending migration has the fields the gateway sends (`id`, `status`, `queued_at`, `queued_by` and the rest). The hashes from `crypto.crypts_list` read `created_at` and `retired_at`.
  - Hashes you pass through take the new names: studio create and update bodies, the patch of an organization identity provider, `delegation.invoke_session_id` on a function, a token's `scope_manifest.resource_classes` and `showroom_locale.money_scale`. Vector rows, auth-migration users and hash parameters, compute `params` and storage bucket options accept either spelling and are sent in snake_case.
  - The `manifest` of `analytics.upload` and the `storage_target` of a dataset refuse a key they do not know.
  - `KError#context` carries the gateway's names (`step_up`, `timeout_seconds`, `resealable_until`, `custody_mode`). Contexts the SDK writes itself are unchanged.
  - Filter operators are sent as `not_in`, `starts_with` and `ends_with`; the old spellings are still accepted.
  - `realtime.replay` events and `audit.tail` / `audit.replay` events keep the names they had.

### Fixed (model reply streams)

- `compute.llms.invoke_stream` raises a `KError` when the gateway ends the stream with an error, with the gateway's code, message and context (for example `K9O_PROMPT_TOO_LONG_FOR_MODEL` or `K9O_LLM_PROVIDER_UNAVAILABLE`). Before, the stream ended as if the reply were complete.
- It does the same, with `K9O_UPSTREAM_UNAVAILABLE`, when the stream closes before the reply is complete. In both cases discard the text received so far.

### Fixed (regional address)

- When your organization or its project is in another region, the gateway answers `421 K9O_WRONG_REGION` with the regional address. The client now remembers that address and, for a call that is safe to repeat (`GET`, `HEAD`, `PUT`, `DELETE`), sends it there once. Any other call fails with `K9O_WRONG_REGION`, and the next one goes to the right address. The address is used only if it is your organization's own regional address, over https; a call that carries a step-up proof is never sent again, and a `421` from an extension, a function, an MCP server or a model is left alone. So is a `421` to the request for the Rampart key set. When the answer gives no address, the call fails with `K9O_WRONG_REGION`: nothing is remembered or sent again.
- A `429` or a `5xx` answer to the regional address lookup is no longer remembered: that call uses the address you configured, and the next one asks again. Before, one such answer kept the client on the short address (`https://<org>.api.<domain>`), where calls with credentials are refused, until a new client was created.

### Added (change-feed values and end-user subscriptions)

- `K9o::Realtime.collection_row(event)` returns the typed `CollectionRow` of a collection row event: `values`, `sealed` (protected columns, in opaque stored form), `changed` and `values_omitted` (`too_large`: read the row by id). No old values; `row_deleted` has none.
- `realtime.subscribe` works with an end user's access token on collection topics. The token is sent in the `Authorization` header only. An `event: error` frame (`K9O_SESSION_EXPIRED`, `K9O_ACCESS_DENIED`, `K9O_METER_UNAVAILABLE`) ends the subscription with that code.

### Added (wrapped-keys download)

- `k9o.vault.wrapped_keys.download` starts the wrapped-keys download (`POST /@<project>/vault/wrapped-keys/download`, no body, `Accept: application/x-ndjson`) and returns the id from `x-k9o-download-id` and the body as a stream of chunks. Nothing is buffered, nothing is retried and the SDK sets no read limit of its own. A fresh step-up is needed: pass `step_up:` (the `keys.rotate` hook, sent once more with the proof) or `step_up_handoff:` (sent once in `x-k9o-step-up-handoff`), not both. Errors before the first byte are `KError` with the gateway's code.
- `K9o::WrappedKeysFileChecker` (`update(chunk)`, `finish`) and `k9o.vault.wrapped_keys.check(source)` read the file one chunk at a time, holding one line, and return `state` (`complete`, `incomplete` or `invalid`), `reason`, `message`, `download_id`, `item_count`, `no_keys`, `computed_sha256` and `stated_sha256`. The file is not signed, so a complete file is not compared with anything until you call `compare`.
- Wrapped-keys download: new end reasons `gateway_shutdown`, `subject_erased`, `idle_limit` and `time_limit`, the status field `bytes_delivered` (the gateway's claim, never proof the tenant has the bytes), and the step-up action `key_export.zk_download`.
- `k9o.vault.wrapped_keys.status(download_id)` reads the audit record of a download (`GET /@<project>/vault/wrapped-keys/downloads/<id>`), and `compare(check, status)` says `matches_audit_record` only for a complete file whose digest equals the one in a `generated` status.
- The wrapped-keys status carries `staged_rows_deleted_at` and `gateway_report`; `compare` returns `gateway_report` as `the gateway reported: ...` (or `nil`), the gateway's claim, shown through `K9o::WrappedKeys.gateway_report_text`, and it never changes `result`.
- Wrapped-keys download: the file does not hold protected values. The status counts them in `planned.excluded_protected_values`, and the platform's own message-bus credentials in `planned.excluded_bus_seeds`. The project export covers protected values. It may hold them in plain form, so protect that file. On our cloud, this isn't available yet for a project that uses its own key (BYOK or HYOK). A count is missing when the platform does not say; it is never 0 for a number that is not known.

### Added (vault reveal step-up)

- `kibo.vault.secrets.reveal` takes `step_up:` and `step_up_handoff:`. The reveal now needs a fresh step-up: without a proof the 401 `K9O_STEP_UP_REQUIRED` is raised with the challenge in `error.step_up`. The hook (the `keys.rotate` hook) is called once and the same GET is sent once more with the same `X-K9O-Reveal-Challenge` and `x-k9o-step-up-proof`; whatever that answers is raised or returned. The hand-off proof is sent once in `x-k9o-step-up-handoff`; it must match `[A-Za-z0-9_-]{16,512}`, and passing both is refused before any request (`K9O_INVALID_FIELD_VALUE`).

### Added

- Helpers and RBS types for the migration operations `rename_column`, `add_reference`, `validate_reference`, `drop_reference` and `drop_policy` on `K9o::Migrations::Build`, and for the optional dependent part of a reference (`Build.depends_on`, `references(depends_on:)`), sent as `depends_on` with `target_column`. A plain hash with these keys was already sent as written.
- Helpers and RBS types for the collection access settings of a migration: `Build.collection_policy` with `residency`, `display`, `gate_scope`, `audit`, `end_user_access:` (`'own'`, `'read'`, or `nil`, which sends `null`; leaving it out changes nothing) and `end_users` write grants, and `Build.column(audit:)`.
- RBS signatures for `K9o::Envelope` and `K9o::Meta`, so a type checker can load the whole `sig` folder. A migration's bucket rules are typed as `policy.buckets`, the key the gateway reads.
- Slow extension calls: a call that takes longer than the platform holds a request open goes on as a run, and the method waits for its answer. `extensions.get` takes `max_wait_sec`, `run_after_sec`, `on_update` and `idempotency_key`; `extensions.runs` reads, waits for and cancels a run, and `K9o::ExtensionRun` describes it. A call that may write now sends an idempotency key. `functions.invoke` waits in the same way for a function of an installed extension, and takes the same four options.
- Barbican: signed rulesets and key manifests are verified as ES256 (P-256 with SHA-256, a raw 64-byte `r||s`), against roots pinned by key id and SPKI SHA-256. Key manifests have `typ` `k9o.barbican.keys.v2`; `K9o::Barbican.trust_root_pins` lists the pinned roots, and `load_key_manifest`. New refusal reasons: `trust_root_unavailable`, `header_member_refused`, `wrong_typ`, `upgrade_required`, `root_pin_mismatch`, `payload_not_canonical`, `key_conflict`, `kid_mismatch`, `sequence_conflict`, `manifest_expired`.
- Barbican: `verify_manifest` takes the host clock in epoch seconds and refuses a manifest past its `valid_until` as `manifest_expired`. A key manifest with the same sequence as the one in force but other contents is refused as `sequence_conflict`. A key manifest signed by a root the engine has not pinned is refused as `unknown_kid`.
- Extension bindings for 22 AI agent extensions, beside `paperless`.
- Extension bindings for the `openai`, `anthropic-claude` and `openrouter` connectors: `models.infer` and `models.usage`.
- Extension bindings for 24 connectors and compliance extensions, called through their routes, `<group>.<verb>`: `bigquery-connector`, `databricks-connector`, `figma`, `gdpr-sar-workflow`, `github`, `gitlab`, `hipaa-audit-exporter`, `hubspot`, `infobip`, `jira`, `linear`, `notion`, `pci-dss-scanner`, `sendgrid`, `shopify`, `slack`, `snowflake-connector`, `soc2-evidence-collector`, `stripe`, `telnyx`, `twilio`, `vonage`, `whatsapp`, `zendesk`.
- Extension bindings for `bitbucket` and `vercel`, called through their routes. `sentry` (`issues.get`, `issues.acknowledge`, `issues.resolve`) and `woocommerce` (records, orders, products, variations, customers, coupons, payment gateways, store settings and sync) now have route methods beside their functions. WooCommerce has no refund method yet.
- Extension bindings for 12 extensions you call through their functions, `functions.<name>`: `aws-ses`, `cloudflare-r2`, `mailchimp`, `mailgun`, `mixpanel`, `opentelemetry-exporter`, `postmark`, `resend`, `segment`, `sentry`, `serpapi`, `woocommerce`.
- Extension calls: `k9o.extensions.get(slug)` returns the handle for one extension, `handle.<group>.<verb>(...)` for its routes and `handle.functions.<name>(payload)` for its functions. A route goes to `/@<project>/extensions/<slug>/api<path>` with the client's credential; path parameters are single encoded segments and `.`/`..` are refused; every redirect is refused (`K9O_REDIRECT_REFUSED`); nothing is retried. The Paperless 1.2.5 binding (fifteen routes, `submissions.list` and `submissions.delete` among them) is included.
- `functions.deploy(packaging:)` (`"bundle"` or `"image"`), sent only when set, and `functions.upload_artifact(bytes, "bundle")`, which sends `application/javascript` (one file from `bun build --target=bun --outfile`, non-empty, at most 32 MiB; an empty or larger bundle raises `KError` `K9O_INVALID_FIELD_VALUE` before a request). `kind` now defaults to `"tar"` (`application/x-tar`, unchanged). The gateway resolves an unset `packaging` to `bundle` for `bun` and `image` for every other runtime, so a `bun` deploy of a `.tar` key now passes `packaging: "image"`.
- `k9o.projects.mode.get` (`GET /@<project>/settings/mode`) reads whether the project is `test` or `live`; `data` is `{ 'mode' => ... }`. It needs a bound `project_slug` and sends nothing without one. A person changes the mode in the Console, one way from test to live; the SDK cannot set it, so there is no setter.
- `k9o.messaging.end_user_devices(end_user_id)` (`GET /@<project>/messaging/end-users/<id>/devices`, operator key): how many push devices an end user has, in total and by platform (`data` is `end_user_id`, `count`, `platforms`); it never carries a device id or a token. An empty id, one over 67 characters, `.`, `..` or a `%2e` spelling of either raises `K9O_INVALID_FIELD_VALUE` (reasons `required`, `too_long`, `dot_segment`) before anything is sent, and the value is not echoed. The route answers only at the project's home region; the client follows its `308` once, with the token, only to a regional gateway host of the same organization over https for the same path and query, and refuses any other redirect with `K9O_REDIRECT_REFUSED`.
- `functions.list(tier:, source:)`: the two filters the gateway's list route declares and the client lacked. `tier` is `sandbox`; `source` is `developer` or `extension:<slug>`. Both are sent as query parameters only when given; the gateway checks the values.
- `k9o.auth_migrations` (`create`, `get`, `create_users`, `set_hash_parameters`, `upload_secrets`, `rollback`, `finalize`, `end_run`), `k9o.extensions.install_config` (`list`, `set`, `get`, `set_key`), `k9o.extensions.read_config` and `k9o.extensions.erasure.matches`: fourteen gateway operations. Hash parameters and the vendor export go in a request body only and never appear in an error; a signer key given in clear, an out-of-range value, an unknown field or a bad upload (not `.csv` or `.json`, empty, over 50 MB) is refused before anything is sent, naming the field and the reason. `upload_secrets` and `rollback` take a `step_up:` hook as `keys.rotate` does.
- `K9o.create_client(allow_insecure_http:)`: a plain `http://` base URL to a host that is not loopback is refused with `K9O_INVALID_BASE_URL` when the client is built, unless the caller opts in with `allow_insecure_http: true` or `K9O_ALLOW_INSECURE_HTTP=1` (or `true`). Loopback is `localhost`, `127.0.0.1`, `[::1]` and `*.localhost`. With the opt-in, one warning per process per host goes to standard error. An explicit `false` wins over the environment.
- The client follows redirects itself: a redirect from `https` to `http` or to plain http off loopback is refused, a redirect to another origin drops the `Authorization`, DPoP, API-key, cookie and `x-k9o-*` headers, and a body is never sent to another origin. A refused redirect raises `K9O_REDIRECT_REFUSED`.
- A Vault address given to the Kibo client core, and the Rampart key set the SDK fetches, never take the opt-in: each needs `https://` for any host that is not loopback and is refused with `K9O_INVALID_BASE_URL` otherwise, the key set also refuses a redirect to another origin or to plain http. Keys you pass yourself need no fetch.
- Five read-only calls: `vault.status` (`GET /@<project>/vault`), `vault.ledger_signing_keys` (`GET /@<project>/vault/ledger-signing-key`), `custody.trust` (`GET /@<project>/vault/custody-trust`; project admin and a person's credential, the first read creates the project's `external_id`), `exit.attestations.list` and `exit.attestations.get(id)` (`GET /@<project>/exit/attestations[/<id>]`; project auditor or higher, 501 `K9O_NOT_IMPLEMENTED` without the key service). Answers are the wire hashes; fields the service leaves out read as `nil`. `vault.status` needs a person's sign-in: service, workload and `tok_` tokens, extensions, end users and delegated callers are refused. Its `byok_ref` is `provider`, `region` and the key fingerprint (`nil` unless the caller is an administrator or auditor), its `hyok_ref` is `provider` and the cluster id, and its last completed job has `job_id`, `completed_at` and `to_mode`. Any field inside these objects can be null.
- `query(sql, params, limit:, timeout_seconds:)`: the row cap (1 to 10000, gateway default 1000) and the run-time cap in seconds (gateway default 60), sent as body fields only when set; out of range raises `K9O_INVALID_FIELD_VALUE`. The result's `meta` gains `limit`, `truncated` and `truncated_by` (`"rows"` or `"bytes"`, `nil` unless truncated). A timeout is 504 `K9O_QUERY_TIMEOUT` as an ordinary `K9o::KError`, `context["timeout_seconds"]` set. A named value called `limit` or `timeout_seconds` goes in an explicit hash.
- `functions.list(module:)`: return only the operations of one module, sent as the `module` query parameter. The docs for the `generate` call now say a model that needs your own provider key is refused with 400 `K9O_INVALID_FIELD_VALUE` and context reason `tenant_key_only`, the Rampart calibration is named `rampart-launch-v2`, and the Rampart docs state that `input` is an object.

- `auth_migrations.upload_secrets` with a `step_up:` hook asks for the step-up challenge with the same request sent without the file, then sends the export once with the proof: the vendor export no longer travels twice. If that first request answers anything but a challenge, the export is sent once, without a proof, and the answer is returned or raised.
- `auth_migrations.create` and the entries of `create_users` refuse an unknown field with `K9O_INVALID_FIELD_VALUE` (reason `unknown_field`) before sending; the field is not named in the error.

### Changed

- A 502 whose `context.reason` is `kibo_rejected` is no longer retried: the key service refused the call, so sending it again gives the same answer.
- Rampart receipts: verifies `k9o.rampart.classify.v3` with snake_case claims (`input_sha256`, `risk_bp`, `confidence_bp`, `project_id`, `calibration_version`). The camelCase `.v2` typ, the `.v1` typ and a receipt that carries camelCase claim names instead are refused.
- `org.audit_log.query` takes the project audit log's filters (`actor_id:`, `actor_kind:`, `outcome:`, `target_kind:`, `target_id:`, `after:`, `before:`, `cursor:` join `type:` and `limit:`).
- `audit.query` filters are `type:` (a literal prefix), `actor_id:`, `actor_kind:`, `outcome:`, `target_kind:`, `target_id:`, `after:`, `before:`, `limit:` and `cursor:`; `event_type:` is gone.
- Functions run in the sandbox tier only: `functions.deploy` raises `ArgumentError` before any request for a `tier:` other than `sandbox`, `gateway` included. `upload_artifact` raises `ArgumentError` for `wasm`. The gateway refuses both as well.
- Step-up proof is an object, as the gateway reads it: the `proof` a `step_up:` callable returns is a non-empty Hash, `{ jws: ... }` for dpop, `{ response: ... }` for webauthn, `{ code: ... }` for an OTP. A bare string is refused with `K9O_INVALID_FIELD_VALUE` before any request.
- Step-up: `mtls` is no longer a proof method (documentation only, no code change).
- `storage.delete_bucket(name)` no longer takes `empty:`. The gateway refuses a bucket that still holds objects (409 `bucket_not_empty`) and has no purge option; delete the objects first. The result carries `triggers_dropped`, not an objects-deleted count.
- The doc comment on `deploy`'s `runtime` names the eight labels the deploy API accepts (`bun`, `rust`, `go`, `tinygo`, `zig`, `assemblyscript`, `c`, `cpp`); any other value is refused with 400 `K9O_INVALID_FIELD_VALUE`. Only `bun` can be deployed; the gateway refuses a deploy under any of the other labels. No code change.
- `K9o::Compute::LLM_MODEL_IDS` is removed. The gateway decides which models exist and retires them, so a fixed list in the SDK went stale; read the ids from `llms.list()` (the `id` field).
- The documentation of `compute.llms.list` and `read` describes the model the gateway sends: `id`, `provider`, `provider_class`, `modality`, `invocable`, `reason`, `price_in`, `price_out` and `price_unit`; the per-million cost fields it named are not sent by the gateway.
- `realtime.subscribe` raises `K9o::KError` with the gateway's code when the gateway ends the stream with `event: error` (a filter that timed out, a column that became reveal-gated). The events before it are yielded and the enumerator does not reconnect. The metadata, rollups and audit feeds read the same way.
- The `filter` of `realtime.subscribe` is documented as the `/data` filter without `or`: a bare value is `eq`, `nil` is `is null`, an operator hash is ANDed, and `{ "not" => { ... } }` negates one column. The gateway refuses an unknown, protected or reveal-gated column with 400 `K9O_INVALID_FILTER` before the stream opens.

### Fixed (a space in a name on the path)

- A space in a secret name, or in any other name or id the client puts in a URL path, is sent as `%20`. It was sent as `+`, which a path reads as a literal plus.

### Fixed (role grants filter)

- `end_users.role_grants.list(end_user_id:)` sends `end_user_id`, the name the gateway reads.

### Fixed

- Ending one of your own sessions (`me.sessions.revoke`) now works; it was refused as not implemented.
- `audit.tail` and `audit.replay` read the audit event the gateway sends (`id`, `actor_kind`, `ts`); they dropped every event.
- An answer a caller's `http_client:` fetched from another origin by following a redirect itself (its `response.uri` names another origin) is refused with `K9O_REDIRECT_REFUSED` instead of returned, on every call and on streams.

### Fixed (Kibo and Barbican loading)

- When the Kibo or Barbican library cannot be loaded, the error gives the system's own reason.

## 1.5.2

### Changed

- `K9O_TIER_FEATURE_GATED` is no longer documented as an error to expect: the platform no longer gates features by plan.
- The `tierGating` option is removed from sign-in provider creation; the platform no longer gates features by plan.
- README: Architecture at a glance, illustrations, and the package table lists only the packages for that SDK.

## 1.5.0

### Added

- `approvals.comments.add(pending_id, body:, visibility:)` and `approvals.comments.list(pending_id, limit: nil, cursor: nil)`: comment on a pending change (`POST` and `GET /@<project>/pending-approvals/<id>/comments`). `body` is 1 to 4000 characters and `visibility` is `"everyone"` or `"approvers_only"`, fixed once posted; `pending_id`, `body`, `visibility` and `limit` (1 to 200) are checked before anything is sent (`K9O_INVALID_FIELD_VALUE`). `list` answers the comments the caller may see, oldest first, as a page with `next_cursor` (`nil` on the last page). Posting needs a session; a personal access token alone is refused (`K9O_RBAC_DENY`). `K9O_APPROVAL_COMMENT_NOT_ELIGIBLE` and `K9O_APPROVAL_COMMENT_CLOSED` arrive as `K9o::KError`.
- `realtime.replay(topic, from_sequence: nil, until_sequence: nil, limit: nil)`: read a batch of past events for a realtime topic (`POST /@<project>/realtime/replay`), the catch-up for `realtime.subscribe`. `topic` is required; `from_sequence` and `until_sequence` are whole numbers (0 or more) and `limit` is 1 to 10000 (`K9O_INVALID_FIELD_VALUE` before anything is sent). `data` is `{ "events", "nextCursor", "hasMore" }`, plus `"resync"` (`"reread-source"`) when the topic keeps no history, so re-read the current state. Events keep the gateway's spelling that `subscribe` yields. `audit.replay` is unchanged.
- `gate.sign_in` asks the project which region holds the email first (`POST /@<project>/gate/locate`, the email only, no credential) and sends the password to that region's host. The located host is used only if it is `https`, has no userinfo, port, path, query or fragment, and is your own org, gateway family and apex with the region code added or swapped in; otherwise the base URL is used. The answer is never cached; `refresh_token` and `sign_out` go to the host that issued the session, from a bounded in-memory hint. If the locate step answers 404, the base URL is used. A 429 `K9O_RATE_LIMITED` or 503 `K9O_GATE_REGION_UNAVAILABLE` from that step raises as `K9o::KError`, nothing else is sent, and the call is safe to retry.
- `crypto.mode` and `crypto.mode(crypt:)` return the gateway's `route` (`"client"` or `"server"`) as `Mode#route`, `nil` on older gateways or for an unknown value; follow it, not `custody_mode`.
- The custody check before each `crypto.encrypt` names the crypt (`GET /crypto/mode?crypt=<crypt>`), so a personal access token or workload policy scoped to named crypts can encrypt. `crypto.mode` sends no query.
- `crypto.mode(crypt: nil)`: an optional crypt for the public mode read (`GET /crypto/mode?crypt=<crypt>`); the crypt is checked before sending (`K9O_INVALID_FIELD_VALUE`), and `crypto.mode` is unchanged.
- `crypto.encrypt` follows the `route` in the project's mode answer. On a BYOK or HYOK project only an explicit route `"server"` sends plaintext to the platform (the answer then needs an epoch, otherwise `K9O_CRYPTO_CUSTODY_UNKNOWN`); a missing route uses your client core. A route that is not `"server"` or `"client"` raises `K9O_CRYPTO_CUSTODY_UNKNOWN` and nothing is sent. The mode is read on every call. `decrypt` and `rewrap` are unchanged.
- `crypto.crypts_list`, `crypto.crypts_create(name)` and `crypto.crypts_retire(name)`: list, register and retire crypt names. `create` sends only `{ name }`; a name outside 1 to 64 characters of a-z, 0-9 and `-` (or `actions`) raises `K9O_INVALID_FIELD_VALUE` (`field: name`) before anything is sent. Each answers a crypt as `{ "name", "status" ("active" or "retired"), "createdAt", "retiredAt" }`; a malformed gateway answer raises `K9O_INTERNAL_ERROR`. `K9O_CRYPT_ALREADY_EXISTS`, `K9O_CRYPT_LIMIT_EXCEEDED`, `K9O_CRYPT_RETIRED`, `K9O_CRYPT_NOT_FOUND` and access refusals arrive as `K9o::KError`. A retired or unregistered name only makes `encrypt` refuse it; `decrypt` and `rewrap` never read the registry. Needs `crypto:manage_crypts` (project admins by default); a personal access token is refused on retire.
- `K9o::KiboClientCore`: the client core for `k9o.crypto` on a BYOK or HYOK project. It opens and seals data on this machine against your own KMS or HSM, so the platform never sees plaintext or the key. Register it with `crypto.use_client_core`. The key, provider, region, role and endpoint all come from the configuration you pass; `expected_key_refs:` is required and non-empty, and the configured key must be in it. Before any token is fetched it checks that the bound core lists `expected_key_refs` (otherwise `K9O_CRYPTO_KEY_PIN_UNENFORCED`) and exports the 2.15.0 functions (otherwise `KIBO_WASM_ERROR`). A federated-token response that names another provider or project is refused with `K9O_INVALID_FIELD_VALUE` and nothing is exchanged. The exchange has a deadline (30 s, `exchange_deadline:`; `KIBO_EXCHANGE_TIMEOUT`); the exchanged credential is reused until 60 s before it expires, and a federated token is fetched on every call. A failed item is `{ "ok" => false, "code", "message" }` with the core's code (`UPSTREAM_KMS_ERROR` is your own KMS); a pin, capability, token or exchange problem raises `K9o::KError`. No token or credential appears in an error, `inspect` or `to_s`. A call whose own `expected_key_refs` does not contain the configured key is refused per item with `K9O_CRYPTO_UNEXPECTED_KEY` before the federated token is fetched and before the exchange.
- `K9o::KiboFfiCore`: a built-in bound core for `K9o::KiboClientCore` that works with the generated Ruby binding (`KiboKmsRestFfi`, zk-bundle-v2.16.3 or later). Pass `core: K9o::KiboFfiCore.new`. It converts the SDK's plain data to the binding's typed records, integer enums and federation variant, and the binding's errors to `CODE: detail` (`UPSTREAM_KMS_ERROR` for your own KMS failing); the cryptography stays in the native core. Requiring `k9o` does not load the binding; building the adapter without it raises `K9o::KError` (`KIBO_WASM_ERROR`). `library:` takes the absolute path of the native library, `binding_path:` the path of the binding file. The Vault federation field for the JWT login is `jwt_auth_mount` (the name Vault serves the JWT login under, `jwt` for `auth/jwt`; not the transit mount); the core receives it as its own `mount` field, and `vault_addr`, `jwt_auth_mount` and `role` are required for `provider: "vault"`.
- `K9o::Crypto::FederatedToken#provider` and `#project_id`: set when the gateway names them in the federated-token response, otherwise `nil`. They are only checked against your configuration.
- `crypto.federated_token(crypt, op)`: ask for a short-lived RS256 token (valid for at most 15 minutes) for one crypt and one operation (`"encrypt"`, `"decrypt"` or `"rewrap"`), answered as `K9o::Crypto::FederatedToken` (`token`, `expires_at`, `issuer`, `subject`, `audience`, `kid`). `crypt` and `op` are checked before sending (`K9O_INVALID_FIELD_VALUE`); the call is never retried; a response without any of the six fields raises `K9O_INTERNAL_ERROR`. The token is left out of `inspect`, `to_s` and `pp`.
- `expected_key_refs:` client option: an `Array` of the key identifiers (from your own cloud configuration) your BYOK or HYOK key may be. It is checked when the client is built (non-empty, no blanks, spaces or `*`; `K9O_INVALID_FIELD_VALUE` otherwise) and passed to the client core as the keyword `expected_key_refs:` on every `crypto.encrypt`, `decrypt` and `rewrap` call when set, so the core refuses any other key (version ignored) before it uses a token or makes a network call. A core declares that it does with a method `enforces_expected_key_refs?` that returns `true`; with the option set and no declaration the call raises `K9O_CRYPTO_KEY_PIN_UNENFORCED` before the core is called. `K9o::Crypto.key_ref_matches?(key_ref, expected, provider:)` is the comparison for core authors (`provider:` is required, one of `:aws`, `:gcp`, `:azure` or `:vault`, and is never guessed from the reference): AWS compares the whole reference; GCP without the version; Azure the first five parts in lower case; Vault `<path>/<key>` without `:<version>`.
- `custody.status`: read how the project's keys are held (`mode`, `attached`, `provider`, `lastJob`, and `hsm` for a hardware security module); read-only.
- `KError#retry_after_sec`: the wait the gateway asks for (seconds), or `nil`.
- `KError#request_id` is filled from the gateway's `x-k9o-request-id` response header (any letter case) when the error body carries no request id, on every error built from a non-2xx response, including a stream open; a request id in the body still wins, and it stays `nil` when neither is present.
- `require_approval` on single-record writes: `insert(record, require_approval: true)`, and `.require_approval` on `update` and `delete` builders. The write is sent with `?requireApproval=true` and may answer a queued change (HTTP 202); `K9o.queued_write?(result)` tells it from an applied row. `Meta#approval` carries `meta.approval`.
- `functions.triggers`: `list`, `create`, `update` and `delete` for event triggers.
- `schedules` namespace: `list`, `get`, `create`, `update`, `delete`, `runs` and `run_now`.
- `vectors` namespace: `nearest` and `upsert` for vector collections (names start with `_`), sending the embedding in the request body.
- `metadata` namespace: `filter`, `set`, `search`, `vectors.nearest`, `subscribe`, and `index.get` / `index.declare` for the columns you declare on a collection. Column names in `where`, `search` and `nearest` get the `metadata.` prefix when you leave it out; `set` writes declared columns only. `subscribe` uses the same reconnecting reader as `realtime.subscribe` (events carry the record id only) and takes `from_sequence:`. The SDK checks the surface grammar, limits, cursor rule and the 64-column limit before sending. Gateway codes such as `K9O_METADATA_FIELD_NOT_INDEXED`, `K9O_UNKNOWN_SURFACE` and `K9O_QUERY_RESULT_TOO_LARGE` arrive as `K9o::KError`.
- `rampart` namespace: `classify(input, label:)` answers the verdict and its signed receipt (advisory; a classifier outage raises `K9O_RAMPART_CLASSIFIER_UNAVAILABLE`), `jwks` reads the public key feed, and `verify_receipt(result_or_receipt, input)` checks a receipt locally (EdDSA, `typ`, issuer, project, clock skew, and the SHA-256 of the canonical `input`) and returns the verified verdict or raises `K9o::Rampart::ReceiptRefusal` with a closed `reason`. The issuer comes from the key feed (`issuer:` overrides it); the project is the `projectId` of the `classify` result (or `project_id:`), and a bare receipt string with neither is refused as `project_unknown`. Keys are cached for the client's life and refetched once on an unknown key id. `K9o::Jcs` (the platform's canonical form: keys sorted by UTF-8 byte order, integers only up to 2^53 - 1, so an input with a fractional number cannot be classified or verified) and `K9o::Ed25519` (openssl, with a built-in fallback) are included, with no new dependency. A long input is scored in overlapping windows and the highest injection score decides; past 16 windows (about 6,000 tokens) the answer is `413 K9O_RAMPART_INPUT_TOO_LONG` with no verdict, and `503 K9O_RAMPART_CLASSIFIER_UNAVAILABLE` still means the classifier could not answer. The thresholds (calibration `rampart-launch-v1`) are a starting calibration and may move; a change is a new `calibrationVersion`.
- `analytics` namespace for datasets: `list`, `query`, `create`, `get`, `delete`, `materialize`, `read` (cursor paging), `write`, `upload` (raw or multipart with a manifest), `download_original` (answers a `K9o::Download`), plus `analytics.rollups` and `analytics.schedules` (`create`, `list`, `delete`, `reattest`) and the project-wide `rollups` namespace (`list`, `read`, `subscribe`). `reattest` is for people only: a service, workload or extension token gets `403 K9O_RBAC_DENY` (`reason: human_only`), and a rollup or schedule that is not re-attested pauses when its interval ends.
- `keys` namespace: `list`, `get` and `rotate` for the project's encryption keys (metadata only; `list` takes `status:` `active` or `all` and is not paged). `rotate(key_id, step_up: hook)`: on `401 K9O_STEP_UP_REQUIRED` the SDK calls your hook with the challenge (`KError#step_up`), the HTTP method and the URL, sends the same request once more with the `x-k9o-step-up-proof` header built from its `{ method:, proof: }` answer, and never loops; without a hook the error carries the challenge. Rotation is never retried otherwise, and answers `409 K9O_STATE_CONFLICT` or `429 K9O_RATE_LIMITED` (at most 3 per rolling 24 hours) as `K9o::KError`.
- `audit.tail(types:, on_resync:)`: live audit events (`auditEventId`, `type`, `actorType`, `occurredAt`, `outcome`, and the frame's `eventId`) read from the gateway's frames (the audit event sits in `payload`; the frame's SSE `id` is the publisher's own id and the `Last-Event-ID` for a resume), on the reconnecting reader of `realtime.subscribe`; on a `replay-ledger` resync it reads the missed events through the new `audit.replay` after the last `auditEventId` delivered, page by page, and yields them once. `audit.replay` answers the typed page `{ events, nextCursor, hasMore }` (events flattened, `sequence` a string).
- `audit.tail` after a `resync` is gapless: it reconnects fresh and buffers that connection, replays from the last delivered `auditEventId`, then merges replay, buffered and live frames, each event once (a repeated resync backs off). `audit.replay` sends `limit: 1000` when you give none and refuses a limit above 10000 or below 1 with `K9O_INVALID_FIELD_VALUE`. A new connection starts at the live head and may re-send the last few seconds of events (each yielded once), and the informational `resync` that opens it is ignored.
- `rollups.subscribe` yields the cell from each `cell` frame's `payload` (with `eventId` and a `suppressed` flag for cells below the cohort threshold), resumes with the frame's `id`, and calls `on_resync` on `reread-source`.
- `crypto` namespace for server-side encryption with the project's key: `encrypt`, `decrypt` and `rewrap` (`POST /crypto/encrypt|decrypt|rewrap`), batches of up to 100 items, bytes in and out with the base64 done for you, `K9o::Crypto.text`, and client-side checks (`K9O_INVALID_FIELD_VALUE`, `K9O_PAYLOAD_TOO_LARGE`) before anything is sent. Never retried automatically. `encrypt` checks the custody mode (`crypto.mode`) on every call and never sends plaintext when the key is in your own KMS or HSM; `decrypt` and `rewrap` try the platform first and reroute client-side on `409 K9O_ZK_STORE_FLOW_REQUIRED`. Register the Kibo client core with `crypto.use_client_core`; without one those calls raise `K9O_ZK_CLIENT_CORE_UNAVAILABLE` (501). An unknown mode or a failed check raises and sends nothing. The gateway route is not live yet.
- `Rampart::Verdict#windows`: the number of windows the classifier scored, read from the signed `windows` claim (`nil` when absent); unknown claims are ignored. `413 K9O_RAMPART_INPUT_TOO_LONG` raises as `K9o::KError`.
- `KError#retry_after_sec` also reads the `Retry-After` response header (whole seconds) when the body gives none.
- `K9o::Moat`: a local guard for one model call with no network access. It pins the system prompt, refuses role and system markers in untrusted input, checks input and output against a documented JSON Schema subset, and runs an optional PII filter you pass in. Refusals raise `K9o::Moat::Refusal` with `reason` `role_marker`, `input_schema`, `output_schema` or `pii`.
- `K9o::Moat` role-marker scan follows the shared normalisation rule: NFKC, combining marks ignored, default-ignorable and format code points removed, a small set of Cyrillic and Greek look-alikes of the marker letters read as the Latin letter (not general homoglyph detection), case-folded, horizontal whitespace collapsed, then matched line by line; it passes the shared marker vectors.
- `end_users` namespace: `list`, `get` and `role_grants` (`list`, `grant`, `revoke`).
- `approvals.list` pages: optional `cursor:` (from `meta.cursor.next`, `nil` on the last page) beside `status:` and `limit:`.
- `approvals.bulk` result carries `failed`, a list of `{ "id", "code", "reason" }` for rows that did not apply (empty when none); the call answers HTTP 200 even when rows fail.

- `realtime.subscribe` resumes: it reconnects with `Last-Event-ID` when the stream ends or the network fails (backoff up to 30 seconds), drops duplicate events by `eventId`, ignores heartbeats, abandons a connection idle for 45 seconds, and calls the new optional `on_resync:` handler (without yielding the frame) before continuing from a fresh connection. Events carry `eventId`.
- README: what an event-trigger function receives (the JSON payload, redaction, `triggeredAt`, and deduping on `eventId`).

### Changed

- The read timeout is 120 seconds (was 30), as in the Python SDK, so a long call such as Rampart `classify` on a long input is not cut off. A client you pass in with `http_client:` keeps being set to the same value.

- `vector_search` on the select builder sends the embedding in the request body (`POST data/<collection>/search`), so real embeddings work. It cannot be combined with `text_search`.
- The approval policies README no longer says the builders do not send `requireApproval`.

### Fixed

- `realtime.subscribe`, `metadata.subscribe` and `rollups.subscribe` no longer reconnect forever on a fresh connection. The gateway opens such a connection with an informational `event: resync` frame and then streams events on the same connection; the reader treated that frame as a lost position, so no event was delivered. A `resync` that is the first data of a connection sent with no `Last-Event-ID` and no `fromSequence` is now ignored (`on_resync` is not called and the connection is kept). A `resync` after an event, or on a connection sent with `Last-Event-ID` or `fromSequence`, is still a lost position: `on_resync` is called and the reader reconnects fresh. `audit.tail` is unchanged.
- `require "k9o"` no longer fails on Ruby 3.4 and later with `cannot load such file -- base64`: the vault code encodes and decodes base64 without the `base64` gem, which is no longer a default gem there and was not declared as a dependency.
- `audit.tail` and `audit.replay` read the gateway's real frames: the tail used to deliver no events, and a replay returned an empty list, because the decoders looked for the five audit fields at the top of the frame and took the SSE `id` for the audit event id. `rollups.subscribe` yielded the frame, not the cell.
- `Rampart#classify` raises `K9O_INVALID_FIELD_VALUE` for an `input` that is not a Hash, with a test; the gateway is going to refuse it with a 400.
- `keys.list` no longer exposes `nextCursor` (the list is not paged).

- `KError#recommendation` is always a string or `nil`. An object recommendation from the gateway (`{"action": ...}` or `{"retryAfterSec": ..., "note": ...}`) used to arrive as a Hash; it now gives its `action`, else its `note`.

## 1.4.0 — 2026-10-26

### Added

- `query(sql, params)`: one read-only SQL statement; an array binds `$1, $2, ...`, a hash binds `:name` placeholders.
- `search(collection, column:, q:)`: full-text search over one column, plus `text_search` and `vector_search` on `select`.
- `ai.generate`: text generation from a prompt (verb sugar over `compute.llms.invoke`; `model` defaults to the org's default LLM).
- `streams` namespace for user data streams: `create`, `list`, `get`, `delete`, `publish`, `replay` and `subscribe`.
  `subscribe` tails live events over SSE and reconnects from the last sequence when the server closes the connection.

- `approvals` namespace for the pending-change queue: `list`, `get`, `approve`, `reject` and `bulk`.
- `approval_policies` namespace: `list`, `create` and `delete`.
- `schema.collections.list`: the project's collections with row counts and last migration, paged by cursor.

### Changed

- The README description now covers streams and realtime, and the platform overview moved to an "About Kilimanjaro" appendix.
- Function deploy examples use the sandbox tier.

## 1.3.0 — 2026-10-26

Every method now matches the gateway.

### Changed

- `projects.create` takes `display_name:` (and optional `slug:`, `region:`, `custody_mode:`, ...);
  `projects.get` and `projects.update` use the projects routes.
- `functions.deploy` takes `name:`, `runtime:`, `tier:` (`gateway` or `sandbox`), `artifact_key:`, `version:` and `description:`.
  Inline code is gone.
- `functions.invoke` sends the payload as `{payload}`.
- `policies.create`, `update` and `validate` take a `policy:` document (plus optional `rules:`, `editor_mode:`);
  `policies.list` takes only `status:`.
- `audit.query` filters are `event_type:`, `actor_id:`, `after:`, `before:`, `limit:` and `cursor:`.
- Org roles, identity providers and default model use the current routes; `smtp.set` uses `password_ref:` and `from_address:`;
  `smtp.test` takes `to:` and `subject:`.
- `me.api_tokens.create` takes `label:` and `scope_manifest:` (and `ttl_seconds:`); `me.sessions.revoke` and `revoke_all` use new routes.
- `compute.llms.invoke` settings are sent flat, and the result has `content` and `usage`.
- `studio.workflows.trigger` sends the context as `triggerContext`.
- `gate.sign_out` requires the refresh token.
- The API host comes from the base URL: any `<org>.api.<apex>` host works and no apex is hardcoded.
  `https://api.k9o.io` is only the default.

### Removed

- `gate.verify_session`, `gate.hosted`, `realtime.replay` and `realtime.subscribe_poll`.
- `me.notifications`, `me.audit_log` and `me.data_export`.
- `org.groups.create`, `org.groups.delete`, `org.members.get` and `org.smtp.get`.

### Added

- `functions.upload_artifact(bytes, kind)` uploads a build and returns the `artifactKey` for `deploy`.
- `UrlGrammar.parse_api_host` reads the org, region and apex from any gateway host.
- A contract test checks every method against the gateway's API description.

## 1.2.0 — 2026-10-25

- The README now introduces the Kilimanjaro building blocks (Keep, Pulse, Gate, Kibo). No change to the public API.

## 1.1.1 — 2026-10-25

- Documentation links corrected: the documentation hub is https://docs.kilimanjaro.dev, with the website, platform API and console listed in a Links section. Package metadata points at the same places.

## 1.1.0 — 2026-10-25

- Documentation rewritten with runnable examples and expected output; internal cross-references removed from the published sources. No change to the public API.
- Error text for `update()` / `delete()` without an `id` filter no longer mentions a version or a roadmap.

## 1.0.0 — 2026-10-23

First public release. See the README for the full API overview.
