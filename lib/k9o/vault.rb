# frozen_string_literal: true

require 'uri'

module K9o
  # `k9o.kibo.vault.secrets.*` - the typed secrets surface.
  # Full family: list / get /
  # create / reveal_challenge / reveal / update / rotate / move / delete.
  #
  #   - `region` is OPTIONAL on every named-secret operation: the gateway
  #     ignores any caller-supplied region and uses its own. It is sent on the
  #     query string only when the caller passes one (never by `get`, which
  #     reads the list route).
  #   - The wire `value` field is base64 in BOTH directions. `create`/`update`
  #     take plaintext as a normal Ruby String and base64-encode it here;
  #     `reveal` base64-decodes the wire `value` back to plaintext before
  #     returning it - callers never see base64 on either side.
  #   - `update`/`rotate`/`move` responses are narrower than a full summary -
  #     see the comment on each method below.
  #
  # `data` is returned as the raw wire Hash (snake_case string keys), matching
  # this package's existing convention; `reveal` is the one exception, where
  # the `value` key is base64-decoded in place.
  class VaultSecrets
    MAX_GET_PAGES = 20

    def initialize(config)
      @config = config
    end

    # List secrets (metadata only — never lists ciphertext).
    # `GET /@<project_slug>/vault/secrets`.
    def list(prefix: nil, cursor: nil, limit: nil)
      slug = require_project_slug
      q = {}
      q['prefix'] = prefix if prefix
      q['cursor'] = cursor if cursor
      q['limit'] = limit if limit
      HttpTransport.request(
        config: @config, method: 'GET',
        path: UrlGrammar.project_path(slug, 'vault/secrets'),
        query: q
      )
    end

    # Read a secret's metadata (never its value - use `reveal_challenge` +
    # `reveal` for that).
    #
    # `GET /@<project>/vault/secrets/<name>` is a reveal and always demands an
    # `X-K9O-Reveal-Challenge` header, so metadata is read from the list route:
    # list with the exact name as `prefix` (limit 100, following `next_cursor`
    # for up to MAX_GET_PAGES pages) and return the secret whose `name` equals
    # the argument. Raises `KError` `K9O_NOT_FOUND` (status 404) when none
    # matches. `region` is accepted for symmetry and not sent.
    def get(name, region: nil) # rubocop:disable Lint/UnusedMethodArgument
      cursor = nil
      MAX_GET_PAGES.times do
        env = list(prefix: name, cursor: cursor, limit: 100)
        data = env.data || {}
        secret = (data['secrets'] || []).find { |s| s['name'] == name }
        return Envelope.new(data: secret, meta: env.meta) if secret

        cursor = data['next_cursor']
        break if cursor.nil? || cursor.to_s.empty?
      end
      raise KError.new(
        code: 'K9O_NOT_FOUND',
        message: "No secret named '#{name}' in this project.",
        context: { 'name' => name },
        status: 404
      )
    end

    # Create a secret under the caller's own auth.
    # `POST /@<project_slug>/vault/secrets/<name>` (+ `region` when given) -> the
    # full `sec_<base62>` summary.
    #
    # `visibility` (`{'kind' => 'private'}` or
    # `{'kind' => 'shared', 'principals' => [...], 'roles' => [...]}`) and
    # `metadata` (`Hash[String, String]`) are passed through verbatim.
    def create(name:, value:, region: nil, visibility: nil, metadata: nil)
      slug = require_project_slug
      body = { 'value' => [value].pack('m0') }
      body['visibility'] = visibility if visibility
      body['metadata'] = metadata if metadata
      HttpTransport.request(
        config: @config, method: 'POST',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region),
        body: body
      )
    end

    # Mint a single-use reveal challenge — present it as
    # `X-K9O-Reveal-Challenge` on the immediately-following `reveal` call.
    # `POST .../<name>?op=reveal-challenge`.
    def reveal_challenge(name, region: nil)
      slug = require_project_slug
      HttpTransport.request(
        config: @config, method: 'POST',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region, 'op' => 'reveal-challenge')
      )
    end

    STEP_UP_HANDOFF_HEADER = 'x-k9o-step-up-handoff'
    HANDOFF_FORMAT = /\A[A-Za-z0-9_-]{16,512}\z/

    # Reveal a secret's plaintext value using a single-use challenge from
    # `reveal_challenge`. `GET .../<name>` with
    # `X-K9O-Reveal-Challenge`. Base64-decodes the wire's `value` back to
    # plaintext (the reveal response's `value` is base64, symmetric with
    # `create`'s encode) before returning it to the caller.
    #
    # The reveal needs a fresh step-up. Without a proof it raises 401
    # K9O_STEP_UP_REQUIRED (the challenge is K9o::KError#step_up). The gateway
    # checks this before the reveal challenge is used, so the reveal challenge
    # stays unspent: prove, then reveal again with the SAME challenge (do not
    # mint a new one). A 401 whose context marks the step-up unsatisfiable
    # (reason "secret_id_unresolved") has no challenge to answer.
    #
    # +step_up:+ is the same hook as Keys#rotate (call(challenge, method, url)
    # returning { method:, proof: }): on the 401 it is called once and the same
    # GET is sent once more with the same X-K9O-Reveal-Challenge and the
    # +x-k9o-step-up-proof+ header. +step_up_handoff:+ is a person's
    # browser-approved hand-off proof (action vault.reveal), sent once in
    # +x-k9o-step-up-handoff+. Either way the proof is one try: whatever the
    # gateway answers (a second 401 or K9O_STEP_UP_PROOF_MALFORMED included) is
    # raised or returned. The step-up challenge expires (max_age_sec), so
    # approve promptly. Both together, or a hand-off that is not
    # [A-Za-z0-9_-]{16,512}, raise K9O_INVALID_FIELD_VALUE before any request.
    # The proof is never logged or put into an error.
    def reveal(name, challenge:, region: nil, step_up: nil, step_up_handoff: nil)
      unless step_up.nil? || step_up.respond_to?(:call)
        raise ApprovalChecks.invalid('kibo.vault.secrets.reveal: step_up must respond to call(challenge, method, url)')
      end
      unless step_up_handoff.nil?
        if step_up
          raise ApprovalChecks.invalid('kibo.vault.secrets.reveal: step_up and step_up_handoff cannot be used together: a request proves in one way')
        end
        unless step_up_handoff.is_a?(String) && HANDOFF_FORMAT.match?(step_up_handoff)
          raise ApprovalChecks.invalid('kibo.vault.secrets.reveal: step_up_handoff must be the proof string from the approved hand-off')
        end
      end

      slug = require_project_slug
      path = UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}")
      headers = { 'X-K9O-Reveal-Challenge' => challenge }
      headers[STEP_UP_HANDOFF_HEADER] = step_up_handoff if step_up_handoff
      envelope = begin
        HttpTransport.request(config: @config, method: 'GET', path: path, query: region_query(region), headers: headers)
      rescue KError => e
        raise unless step_up && e.code == 'K9O_STEP_UP_REQUIRED' && e.status == 401

        step_challenge = e.step_up
        raise unless step_challenge

        url = "#{Region.resolve_origin(@config).sub(%r{/\z}, '')}#{path}"
        proof_header = Keys::StepUp.header(step_challenge, step_up.call(step_challenge, 'GET', url))
        # Exactly once, with the same reveal challenge: whatever this answers is final.
        HttpTransport.request(config: @config, method: 'GET', path: path, query: region_query(region),
                              headers: { 'X-K9O-Reveal-Challenge' => challenge, Keys::STEP_UP_HEADER => proof_header })
      end
      data = envelope.data
      if data.is_a?(Hash) && data.key?('value')
        data = data.merge('value' => data['value'].unpack1('m'))
      end
      Envelope.new(data: data, meta: envelope.meta)
    end

    # Update a secret's value (bumps version) — owner-only.
    # `PUT .../<name>`.
    #
    # Narrower than a full summary: the gateway returns only
    # `{id, name, version}` — call `get` afterward if the full summary is
    # needed.
    def update(name, value:, region: nil, metadata: nil)
      slug = require_project_slug
      body = { 'value' => [value].pack('m0') }
      body['metadata'] = metadata if metadata
      HttpTransport.request(
        config: @config, method: 'PUT',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region),
        body: body
      )
    end

    # Rotate a secret's wrapping key (re-wraps under a fresh `kid`; content
    # unchanged) — owner-only. `POST .../<name>?op=rotate`.
    #
    # Response shape: `{id, name, version, rotated_at,
    # ledger_sequence_number}`.
    def rotate(name, region: nil)
      slug = require_project_slug
      HttpTransport.request(
        config: @config, method: 'POST',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region, 'op' => 'rotate')
      )
    end

    # Move (rename) a secret's hierarchical path — owner-only.
    # `POST .../<name>?op=move` with `{new_path}`.
    #
    # Response shape: `{id, name, event}` (`event` is
    # `"SECRET_PATH_CHANGED"`; treat it as a plain String, not a closed enum).
    def move(name, new_path:, region: nil)
      slug = require_project_slug
      HttpTransport.request(
        config: @config, method: 'POST',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region, 'op' => 'move'),
        body: { 'new_path' => new_path }
      )
    end

    # Retire a secret - owner-only. `DELETE .../<name>`; any 2xx is success
    # (204 No Content maps to `data: nil`).
    def delete(name, region: nil)
      slug = require_project_slug
      HttpTransport.request(
        config: @config, method: 'DELETE',
        path: UrlGrammar.project_path(slug, "vault/secrets/#{enc(name)}"),
        query: region_query(region)
      )
    end

    private

    def region_query(region, extra = {})
      q = extra.dup
      q['region'] = region if region
      q
    end

    def require_project_slug
      Studio.require_project_slug(@config, 'kibo.vault.secrets')
    end

    def enc(s)
      ::URI.encode_www_form_component(s).gsub('+', '%20')
    end
  end

  # `k9o.kibo.vault.*` — the Kibo vault surface (member-plane, project-scoped).
  # Only `secrets` is here. This SDK has no `zk_deks` accessor
  # (`POST vault/zk-deks` / `GET vault/zk-deks/<id>`).
  class KiboVault
    attr_reader :secrets

    def initialize(config)
      @secrets = VaultSecrets.new(config)
    end
  end

  # `k9o.kibo.*` — per-client namespace root for the Kibo vault REST surface.
  # Distinct from the module-level `K9o::Kibo` (native ZK `encrypt`/`decrypt`
  # FFI bindings, called directly as
  # `K9o::Kibo.encrypt`/`.decrypt` since that surface needs no per-client HTTP
  # config): this class exists so `client.kibo.vault.secrets.*` is reachable
  # per client instance, mirroring the TS reference's
  # `client.kibo.vault.{zk_deks, secrets}` shape.
  class KiboNamespace
    attr_reader :vault

    def initialize(config)
      @vault = KiboVault.new(config)
    end
  end
end
