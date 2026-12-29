# frozen_string_literal: true

module K9o
  # Read-only views of the project's key vault: k9o.vault.*
  #
  #   status()              GET /@<slug>/vault
  #   ledger_signing_keys() GET /@<slug>/vault/ledger-signing-key
  #
  # +status+ data is { 'custody_mode', 'active_key_id', 'active_since', 'last_key_rotation', 'ledger_event_count',
  # 'attestation', 'byok_ref', 'hyok_ref', 'last_completed_job' }. A field the key service leaves out reads as nil; the
  # mode-specific refs are set only for the matching +custody_mode+.
  # +ledger_signing_keys+ data is { 'keys' => [{ 'key_id', 'algorithm', 'public_key_pem', 'effective_from',
  # 'effective_to' }] }: the active key and the retired ones; a missing list reads as []. Verify a ledger with the key
  # its +key_id+ names in the +X-K9O-Ledger-Signature+ header.
  # Errors: 401, 403, 404 K9O_NOT_FOUND, 502 K9O_UPSTREAM_UNAVAILABLE.
  class VaultView
    STATUS_NULLABLE = %w[active_key_id active_since last_key_rotation attestation byok_ref hyok_ref last_completed_job].freeze

    # k9o.vault.wrapped_keys: the wrapped-keys download (see K9o::WrappedKeys).
    attr_reader :wrapped_keys

    def initialize(config)
      @config = config
      @wrapped_keys = WrappedKeys.new(config)
    end

    def status
      envelope = HttpTransport.request(config: @config, method: 'GET', path: path('vault'))
      data = envelope.data
      STATUS_NULLABLE.each { |k| data[k] = nil unless data.key?(k) } if data.is_a?(Hash)
      envelope
    end

    def ledger_signing_keys
      envelope = HttpTransport.request(config: @config, method: 'GET', path: path('vault/ledger-signing-key'))
      data = envelope.data
      data['keys'] = [] if data.is_a?(Hash) && !data['keys'].is_a?(Array)
      envelope
    end

    private

    def path(suffix)
      UrlGrammar.project_path(Studio.require_project_slug(@config, 'vault'), suffix)
    end
  end

  # k9o.exit.attestations.*: the signed deletion receipts of a project (read-only; project auditor or higher).
  #
  #   attestations.list()    GET /@<slug>/exit/attestations     (an Array of ledger events; not paged)
  #   attestations.get(id)   GET /@<slug>/exit/attestations/<id>
  #
  # A ledger event is { 'sequenceNumber', 'eventId', 'projectId', 'orgId', 'eventType', 'payload',
  # 'canonicalPayloadBytes', 'actorId', 'timestamp', 'hash', 'previousHash' }. An exit attestation is the
  # +KEY_PURGED+ event. An empty id is refused before anything is sent (K9O_INVALID_FIELD_VALUE).
  # Errors: 401, 403, 404 K9O_NOT_FOUND, 501 K9O_NOT_IMPLEMENTED (no key service), 502 K9O_UPSTREAM_UNAVAILABLE.
  class Exit
    attr_reader :attestations

    def initialize(config)
      @attestations = ExitAttestations.new(config)
    end
  end

  # k9o.exit.attestations
  class ExitAttestations
    def initialize(config)
      @config = config
    end

    def list
      envelope = HttpTransport.request(config: @config, method: 'GET', path: path('exit/attestations'))
      return envelope if envelope.data.is_a?(Array)

      Envelope.new(data: [], meta: envelope.meta)
    end

    def get(attestation_id)
      segment = ApprovalChecks.id_segment(attestation_id, 'attestation')
      HttpTransport.request(config: @config, method: 'GET', path: path("exit/attestations/#{segment}"))
    end

    private

    def path(suffix)
      UrlGrammar.project_path(Studio.require_project_slug(@config, 'exit'), suffix)
    end
  end
end
