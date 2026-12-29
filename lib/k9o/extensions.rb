# frozen_string_literal: true

module K9o
  # client.extensions: extension install settings and the extension's own runtime reads.
  #
  #   install_config.list(slug)                                          GET /@<p>/extensions-admin/<slug>/install-config
  #   install_config.set(slug, expected_revision:, values:)              PUT /@<p>/extensions-admin/<slug>/install-config
  #   install_config.get(slug, key)                                      GET /@<p>/extensions-admin/<slug>/install-config/<key>
  #   install_config.set_key(slug, key, expected_revision:, value:)      PUT /@<p>/extensions-admin/<slug>/install-config/<key>
  #   read_config(slug)                                                  GET /@<p>/extensions/<slug>/config            (the extension's own plugin token)
  #   erasure.matches(slug, delivery_id)                                 GET /@<p>/extensions/<slug>/erasure/<delivery_id>/matches (the plugin token sent with the delivery)
  #   get(slug).<group>.<verb>(...)                                      <METHOD> /@<p>/extensions/<slug>/api<path>  (the extension's own route; its body, not the envelope)
  #   get(slug).functions.<name>(payload)                                POST /@<p>/functions/<slug>_<name>/invoke    (the invoke envelope, unchanged)
  #   runs.get(slug, run_id) / runs.wait(slug, run_id)                   GET /@<p>/extensions/<slug>/runs/<run_id>    (a slow call; see K9o::ExtensionRuns)
  #   runs.cancel(slug, run_id)                                          POST /@<p>/extensions/<slug>/runs/<run_id>/cancel
  #
  # Install settings are managed by a person: an extension or delegated token is refused with 403
  # K9O_EXTENSION_PERMISSION_DENIED. A write names the revision it read (+expected_revision:+); a stale one gets 409
  # K9O_STATE_CONFLICT and nothing is written. +data+ is the wire hash; field names are the wire's.
  class Extensions
    attr_reader :install_config, :erasure, :runs

    def initialize(config)
      @config = config
      @install_config = InstallConfig.new(config)
      @erasure = ExtensionErasure.new(config)
      @runs = ExtensionRunsNamespace.new(config)
    end

    # The handle for the extension with this slug: +handle.<group>.<verb>(...)+ calls one of its declared routes through
    # this client's gateway, credential and https rule, and +handle.functions.<name>(payload)+ one of its functions. It
    # sends nothing until a method is called. Raises K9O_INVALID_FIELD_VALUE for a slug that is not a plain slug,
    # K9O_MISSING_PROJECT_CONTEXT with no project bound, K9O_EXTENSION_BINDING_UNAVAILABLE for an extension this
    # version has no generated binding for.
    #
    # A call that takes longer than the platform holds a request open goes on as a run: the method waits for it, then
    # returns or raises what it would have if the answer had come at once. When the platform kept no copy of the answer
    # (BYOK and HYOK projects), the method returns the K9o::ExtensionRun (a function: as the envelope's +data+).
    # +max_wait_sec+ is the longest to wait (default 16 minutes), then K9O_EXTENSION_RUN_PENDING. +run_after_sec+ (1 to 30)
    # is how long the platform waits for an answer before the call goes on as a run. +on_update+ is called with the run
    # each time its status is known. +idempotency_key+ is for repeating a call whose answer was lost
    # (<tt>e.context['idempotencyKey']</tt>) without running it twice; a call that may write sends a fresh key of its own
    # otherwise.
    def get(slug, max_wait_sec: nil, run_after_sec: nil, on_update: nil, idempotency_key: nil)
      # Slugs are lower-case letters, digits and hyphens: no dot, slash, percent or empty value can move the route.
      unless slug.is_a?(String) && ExtensionTransport::SLUG.match?(slug)
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: 'the extension slug must be lower-case letters, digits and hyphens',
                         context: { 'field' => 'slug', 'reason' => 'grammar' })
      end
      project = Extensions.project_slug!(@config)
      unless ExtensionTransport::SLUG.match?(project)
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "the client's project_slug must be lower-case letters, digits and hyphens",
                         context: { 'field' => 'project_slug', 'reason' => 'grammar' })
      end
      generated = Extensions.generated_binding(slug)
      if generated.nil?
        raise KError.new(code: 'K9O_EXTENSION_BINDING_UNAVAILABLE',
                         message: "this version of the k9o SDK has no generated binding for the extension \"#{slug}\"",
                         recommendation: "Use a newer SDK, or call the extension's routes directly.")
      end
      functions = ExtensionsGenerated::FUNCTION_TABLES.fetch(slug, {})
      if !functions.empty? && !ExtensionTransport::FUNCTION_SLUG.match?(slug)
        raise Extensions.refuse('get', 'slug', 'grammar', 'the extension slug must start with a letter')
      end

      options = ExtensionRuns::Options.new(max_wait_sec, run_after_sec, on_update, idempotency_key)
      generated.bind(ExtensionTransport.new(@config, project, slug, ExtensionsGenerated::OPERATION_TABLES.fetch(slug, {}), functions, options))
    end

    # The generated module whose SOURCE names this slug, or nil.
    def self.generated_binding(slug)
      ExtensionsGenerated.constants.map { |c| ExtensionsGenerated.const_get(c) }.find do |m|
        m.is_a?(Module) && m.const_defined?(:SOURCE, false) && m::SOURCE['slug'] == slug
      end
    end

    # The calling extension's effective settings on this project, with its own plugin token: +data+ is { "values" =>
    # { key => value }, "revision", "manifest_version", "needs_review" => [keys] }. Errors: 401 K9O_UNAUTHENTICATED, 403
    # K9O_EXTENSION_PERMISSION_DENIED (not the extension's own plugin token), 404 K9O_NOT_FOUND (not the caller's own
    # install).
    def read_config(slug)
      p = Extensions.project_slug!(@config)
      ext = Extensions.segment!('read_config', 'slug', slug)
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(p, "extensions/#{ext}/config"))
    end

    def self.refuse(op, field, reason, message)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "extensions.#{op}: #{message}",
                 context: { 'field' => field, 'reason' => reason })
    end

    def self.project_slug!(config)
      Studio.require_project_slug(config, 'extensions')
    end

    # A non-empty string, percent-encoded for a path segment.
    def self.segment!(op, field, value)
      raise refuse(op, field, 'required', "#{field} must be a non-empty string") unless value.is_a?(String) && !value.empty?
      # A URL parser or HTTP client collapses "." and ".." (also as %2e) out of the path, which would reach a different
      # route. The value is never echoed.
      raise refuse(op, field, 'dot_segment', "#{field} must not be a dot segment") if dot_segment?(value)

      ApprovalChecks.id_segment(value, field)
    end

    # True when +value+, with every %2e (any case) read as ".", is "." or "..".
    def self.dot_segment?(value)
      decoded = value.gsub(/%2e/i, '.')
      decoded == '.' || decoded == '..'
    end

    def self.revision!(op, value)
      unless value.is_a?(Integer) && value >= 0
        raise refuse(op, 'expectedRevision', 'required', 'expected_revision must be the whole-number revision you read (0 or more)')
      end

      value
    end
  end

  # client.extensions.install_config: every declared setting of an install, with its stored and effective value.
  class InstallConfig
    def initialize(config)
      @config = config
    end

    # +data+ is { "install_id", "extension_slug", "revision", "manifest_version", "items" => [{ "key", "declaration",
    # "stored", "effective", "needs_review" }] }. Errors: 401, 403 K9O_EXTENSION_PERMISSION_DENIED, 404 K9O_NOT_FOUND.
    def list(slug)
      p = Extensions.project_slug!(@config)
      HttpTransport.request(config: @config, method: 'GET', path: base(p, Extensions.segment!('install_config.list', 'slug', slug)))
    end

    # Write several settings in one transaction against the revision you read. +values+ is a Hash of setting key to
    # value, at least one. Errors: 400 K9O_INVALID_FIELD_VALUE (nothing written), 401, 403 K9O_EXTENSION_PERMISSION_DENIED,
    # 404 K9O_NOT_FOUND, 409 K9O_STATE_CONFLICT (the revision moved: read again and retry).
    def set(slug, expected_revision:, values:)
      op = 'install_config.set'
      p = Extensions.project_slug!(@config)
      ext = Extensions.segment!(op, 'slug', slug)
      revision = Extensions.revision!(op, expected_revision)
      unless values.is_a?(Hash) && !values.empty?
        raise Extensions.refuse(op, 'values', 'required', 'values must be a Hash of at least one setting key to value')
      end

      HttpTransport.request(config: @config, method: 'PUT', path: base(p, ext),
                            body: { 'expected_revision' => revision, 'values' => values.transform_keys(&:to_s) })
    end

    # One declared setting: +data+ is { "install_id", ..., "item" => setting }. Errors: 401, 403
    # K9O_EXTENSION_PERMISSION_DENIED, 404 K9O_NOT_FOUND (also an undeclared key).
    def get(slug, key)
      p = Extensions.project_slug!(@config)
      ext = Extensions.segment!('install_config.get', 'slug', slug)
      k = Extensions.segment!('install_config.get', 'key', key)
      HttpTransport.request(config: @config, method: 'GET', path: "#{base(p, ext)}/#{k}")
    end

    # Write one setting against the revision you read; +value+ is the declared type's JSON value (+nil+ is a JSON
    # null). Errors as #set.
    def set_key(slug, key, expected_revision:, value:)
      op = 'install_config.set_key'
      p = Extensions.project_slug!(@config)
      ext = Extensions.segment!(op, 'slug', slug)
      k = Extensions.segment!(op, 'key', key)
      revision = Extensions.revision!(op, expected_revision)
      HttpTransport.request(config: @config, method: 'PUT', path: "#{base(p, ext)}/#{k}",
                            body: { 'expected_revision' => revision, 'value' => value })
    end

    private

    def base(project, encoded_slug)
      UrlGrammar.project_path(project, "extensions-admin/#{encoded_slug}/install-config")
    end
  end

  # client.extensions.erasure: with the plugin token sent with an erasure delivery.
  class ExtensionErasure
    def initialize(config)
      @config = config
    end

    # What an open erasure delivery matches in the extension's declared tables and collections: +data+ is
    # { "delivery_id", "matches" => [{ "kind", "name", "count", "key_column", "keys", "truncated" }] }; +keys+ holds at
    # most 1000. Errors: 401, 403 K9O_EXTENSION_PERMISSION_DENIED, 404 K9O_NOT_FOUND (unknown, settled or past its
    # deadline).
    def matches(slug, delivery_id)
      p = Extensions.project_slug!(@config)
      ext = Extensions.segment!('erasure.matches', 'slug', slug)
      d = Extensions.segment!('erasure.matches', 'deliveryId', delivery_id)
      HttpTransport.request(config: @config, method: 'GET',
                            path: UrlGrammar.project_path(p, "extensions/#{ext}/erasure/#{d}/matches"))
    end
  end
end
