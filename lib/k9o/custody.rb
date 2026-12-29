# frozen_string_literal: true

module K9o
  # Key custody: k9o.custody.* reads how the project's keys are held. Changing custody is a Console action.
  #
  #   status()    GET /@<slug>/custody/status        (project admin or auditor)
  #   trust()     GET /@<slug>/vault/custody-trust   (project admin, a person's credential)
  #
  # +data+ is { 'mode', 'attached', 'provider', 'last_job', 'hsm' }: +mode+ is a string such as "PLATFORM_MANAGED",
  # +attached+ a boolean, +provider+ "platform", "external_kms", "hsm" or nil, +last_job+ nil or
  # { 'kind', 'status', 'completed_at' }. +hsm+ is nil unless the provider is "hsm"; then it is
  # { 'vendor', 'cluster_id', 'region', 'attestation' => { 'status', 'verified_at' }, 'keys' }, where
  # +attestation+ values and +keys+ are nil for now. An answer without an +hsm+ key reads as +hsm+ nil.
  # Errors: 403 for another role, 404 when the caller is not a project member, 502 K9O_UPSTREAM_UNAVAILABLE when the
  # key manager cannot answer for an attached project.
  class Custody
    def initialize(config)
      @config = config
    end

    def status
      path = UrlGrammar.project_path(Studio.require_project_slug(@config, 'custody'), 'custody/status')
      envelope = HttpTransport.request(config: @config, method: 'GET', path: path)
      data = envelope.data
      data['hsm'] = nil if data.is_a?(Hash) && !data.key?('hsm')
      envelope
    end

    # What your key service's trust must name before you attach your own key (BYOK or HYOK): +data+ is
    # { 'external_id', 'tenant_subject', 'aws_principal', 'tenant_issuer' }. +external_id+ is the AWS role's
    # +sts:ExternalId+, fixed for the project; +tenant_subject+ is the only subject GCP and Azure accept;
    # +aws_principal+ and +tenant_issuer+ are nil until the deployment has one. The first read creates the project's
    # +external_id+; every later read returns the same value. Identifiers, none secret.
    # Errors: 403 K9O_RBAC_DENY (other credential or role), 410 K9O_PROJECT_ZEROIZED, 502 K9O_UPSTREAM_UNAVAILABLE.
    def trust
      path = UrlGrammar.project_path(Studio.require_project_slug(@config, 'custody'), 'vault/custody-trust')
      envelope = HttpTransport.request(config: @config, method: 'GET', path: path)
      data = envelope.data
      %w[aws_principal tenant_issuer].each { |k| data[k] = nil unless data.key?(k) } if data.is_a?(Hash)
      envelope
    end
  end
end
