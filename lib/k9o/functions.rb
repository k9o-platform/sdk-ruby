# frozen_string_literal: true

module K9o
  # Function lifecycle namespace — k9o.functions.*.
  #
  # Upload the function's bytes first (+upload_artifact+ returns the +artifact_key+), then +deploy+ references that
  # artifact. Deploy requires PROJECT_ADMIN and returns with status +deploying+; the function is ready when status
  # flips to +active+.
  class Functions
    ARTIFACT_CONTENT_TYPES = { 'tar' => 'application/x-tar', 'bundle' => 'application/javascript' }.freeze
    # Largest bundle the gateway stores: 32 MiB. A tar is up to 256 MiB.
    BUNDLE_MAX_BYTES = 32 * 1024 * 1024
    PACKAGINGS = %w[bundle image].freeze

    attr_reader :triggers

    def initialize(config)
      @config = config
      @triggers = FunctionTriggers.new(config)
    end

    # POST /@<slug>/functions/artifacts with the raw bytes. +kind+ picks the Content-Type:
    #   'tar' (default): application/x-tar, an OCI image archive up to 256 MiB, for packaging: 'image'.
    #   'bundle': application/javascript, the ONE UTF-8 file `bun build --target=bun --outfile` writes (non-empty,
    #   up to 32 MiB), for packaging: 'bundle' on the bun runtime. Assets and native modules cannot ride in it.
    # The media types themselves are accepted as +kind+ too. An empty or over-cap bundle raises KError K9O_INVALID_FIELD_VALUE and any other kind (.wasm
    # included) raises ArgumentError, both before anything is sent. Uploading the same bytes again returns the same key.
    # The envelope's data is { 'artifact_key' => String }.
    def upload_artifact(bytes, kind = 'tar')
      resolved = { 'application/x-tar' => 'tar', 'application/javascript' => 'bundle' }.fetch(kind.to_s, kind.to_s)
      content_type = ARTIFACT_CONTENT_TYPES[resolved]
      raise ArgumentError, "kind must be 'tar' or 'bundle'" if content_type.nil?

      bytes = bytes.read if bytes.respond_to?(:read)
      raise ArgumentError, 'bytes must be a String or an IO' unless bytes.is_a?(String)

      if resolved == 'bundle'
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: 'a bundle must not be empty', context: { field: 'bytes', kind: 'bundle' }) if bytes.bytesize.zero?
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "a bundle is limited to #{BUNDLE_MAX_BYTES} bytes", context: { field: 'bytes', kind: 'bundle', limitBytes: BUNDLE_MAX_BYTES }) if bytes.bytesize > BUNDLE_MAX_BYTES
      end

      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'POST',
                            path: UrlGrammar.project_path(slug, 'functions/artifacts'),
                            raw_body: bytes, headers: { 'content-type' => content_type })
    end

    # POST /@<slug>/functions — deploy or redeploy from an uploaded artifact.
    #   Functions run in the sandbox. tier: 'sandbox'; runtime: bun rust go tinygo zig assemblyscript c cpp (any other
    #   value is refused with 400 K9O_INVALID_FIELD_VALUE; bun runs on the Bun guest, the rest on the Wasmtime guest; only bun is deployable today).
    #   Any other tier, 'gateway' included, raises ArgumentError before a request is sent.
    #   artifact_key: the key +upload_artifact+ returned (.tar for an image, .bundle for a bundle); version: label for
    #   this deploy (1 to 64 characters)
    #   packaging: 'bundle' (the ONE JavaScript file bun build writes; bun runtime only; upload with kind 'bundle') or
    #   'image' (an OCI image archive). Left out, the gateway resolves it from the runtime: bundle for bun, image for
    #   every other runtime. So a bun deploy of a .tar key must send packaging: 'image', or the gateway refuses the
    #   key. 'bundle' with another runtime, or any other value, is refused with 400 K9O_INVALID_FIELD_VALUE
    #   (context.field 'packaging'). The SDK sends the field only when you set it.
    def deploy(name:, runtime:, tier:, artifact_key:, version:, description: nil, packaging: nil)
      slug = require_project_slug
      raise ArgumentError, "tier must be 'sandbox': the gateway tier is retired and every function runs in the sandbox tier" unless tier.to_s == 'sandbox'

      body = { 'name' => name, 'runtime' => runtime, 'tier' => tier, 'artifact_key' => artifact_key,
               'version' => version }
      body['description'] = description unless description.nil?
      body['packaging'] = packaging unless packaging.nil?
      HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.project_path(slug, 'functions'), body: body)
    end

    # GET /@<slug>/functions (cursor pagination). The filters are +status+ (deploying, active, error or retired; omit
    # it for every state), +tier+ (sandbox), +source+ (+developer+ for functions you deployed, +extension:<slug>+ for
    # ones an installed extension owns) and +module+ (only the operations of that module, named <module>:<operation>).
    # The gateway checks each value and answers 400 K9O_INVALID_FIELD_VALUE for one it does not accept.
    def list(status: nil, limit: nil, cursor: nil, module: nil, tier: nil, source: nil)
      slug = require_project_slug
      q = {}
      q['status'] = status unless status.nil?
      q['tier'] = tier unless tier.nil?
      q['source'] = source unless source.nil?
      q['limit'] = limit unless limit.nil?
      q['cursor'] = cursor unless cursor.nil?
      mod = binding.local_variable_get(:module) # `module` is a keyword, so it cannot be read as a bare name
      q['module'] = mod unless mod.nil?
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, 'functions'), query: q)
    end

    def get(name)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, "functions/#{enc(name)}"))
    end

    # Retire a function; its name enters a 24h cooldown.
    def delete(name)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'DELETE', path: UrlGrammar.project_path(slug, "functions/#{enc(name)}"))
    end

    # POST /@<slug>/functions/<name>/invoke. +payload+ is sent as the +payload+ field of the request body and passed
    # to the function runtime verbatim. Optional controls: +background+ (run asynchronously), +delegation+
    # ({ 'token' => ..., 'invoke_session_id' => ... }), +on_behalf_of+, +confined_to+.
    #
    # A slow call to a function of an installed extension (<slug>_<name>) goes on as a run. The method waits for it, then
    # returns the function's own envelope; +data+ is the ExtensionRun when the platform keeps no copy of the answer (BYOK
    # and HYOK projects). +max_wait_sec+, +run_after_sec+, +on_update+ and +idempotency_key+ are as on
    # <tt>extensions.get</tt>, and none is sent in the body. A key is sent only when you give one.
    def invoke(name, payload = nil, background: nil, delegation: nil, on_behalf_of: nil, confined_to: nil,
               max_wait_sec: nil, run_after_sec: nil, on_update: nil, idempotency_key: nil)
      slug = require_project_slug
      body = {}
      body['payload'] = payload unless payload.nil?
      body['background'] = background unless background.nil?
      body['delegation'] = delegation unless delegation.nil?
      body['on_behalf_of'] = on_behalf_of unless on_behalf_of.nil?
      body['confined_to'] = confined_to unless confined_to.nil?
      key = idempotency_key.nil? ? nil : ExtensionRuns.idempotency_key(idempotency_key)
      headers = ExtensionRuns.call_headers(key, run_after_sec)
      options = ExtensionRuns::Options.new(max_wait_sec, run_after_sec, on_update, idempotency_key)
      on_run = lambda do |run|
        # An extension's slug has no underscore, so what comes before the first one is the slug.
        extension = name.to_s.split('_', 2).first
        ExtensionRuns.function_value(ExtensionRuns.follow(@config, slug, extension, run, options), run.url)
      end
      ExtensionRuns.keyed(key) do
        HttpTransport.request(config: @config, method: 'POST',
                              path: UrlGrammar.project_path(slug, "functions/#{enc(name)}/invoke"), body: body,
                              headers: headers, on_run: on_run)
      end
    end

    private

    def require_project_slug
      Studio.require_project_slug(@config, 'functions')
    end

    def enc(s)
      ::URI.encode_www_form_component(s).gsub('+', '%20')
    end
  end

  # Event triggers: k9o.functions.triggers.* run a function when a record is inserted, updated, deleted or upserted
  # in a collection. They need the project admin role. For triggers on a timetable see +k9o.schedules+.
  #
  #   list(name)                                   GET    /@<slug>/functions/<name>/triggers
  #   create(name, collection:, events:, ...)      POST   /@<slug>/functions/<name>/triggers
  #   update(name, trigger_id, **fields)           PATCH  /@<slug>/functions/<name>/triggers/<id>
  #   delete(name, trigger_id)                     DELETE /@<slug>/functions/<name>/triggers/<id>   (204, no body)
  class FunctionTriggers
    EVENTS = %w[insert update delete upsert].freeze
    COLLECTION_RE = /\A[a-zA-Z_][a-zA-Z0-9_]{0,127}\z/.freeze
    UPDATE_FIELDS = %i[events filter enabled log_ok_invocations].freeze

    def initialize(config)
      @config = config
    end

    # Every trigger of the function, newest first. Not paginated.
    def list(name)
      call('GET', path(name))
    end

    # Create an event trigger; answers 201 with the trigger. +events+ lists 1 to 4 of insert, update, delete, upsert.
    # +filter+ is a predicate Hash over the record; leave it out to fire on every matching event.
    def create(name, collection:, events:, filter: nil, enabled: nil, log_ok_invocations: nil)
      unless collection.is_a?(String) && COLLECTION_RE.match?(collection)
        raise ApprovalChecks.invalid('collection must match ^[a-zA-Z_][a-zA-Z0-9_]*$ (1 to 128 characters)',
                                     collection: collection)
      end

      body = { 'collection' => collection, 'events' => check_events(events) }
      body['filter'] = filter unless filter.nil?
      body['enabled'] = enabled unless enabled.nil?
      body['log_ok_invocations'] = log_ok_invocations unless log_ok_invocations.nil?
      call('POST', path(name), body: body)
    end

    # Change a trigger; send at least one of +events+, +filter+, +enabled+, +log_ok_invocations+. A Hash +filter+
    # replaces the filter and an explicit +filter: nil+ clears it. The collection cannot be changed.
    def update(name, trigger_id, **fields)
      unknown = fields.keys - UPDATE_FIELDS
      raise ApprovalChecks.invalid("unknown field: #{unknown.join(', ')}") unless unknown.empty?
      raise ApprovalChecks.invalid("patch needs at least one of: #{UPDATE_FIELDS.join(', ')}") if fields.empty?

      body = {}
      body['events'] = check_events(fields[:events]) if fields.key?(:events)
      body['filter'] = fields[:filter] if fields.key?(:filter)
      body['enabled'] = fields[:enabled] if fields.key?(:enabled)
      body['log_ok_invocations'] = fields[:log_ok_invocations] if fields.key?(:log_ok_invocations)
      call('PATCH', path(name, "/#{ApprovalChecks.id_segment(trigger_id, 'trigger')}"), body: body)
    end

    # Delete a trigger. Answers 204, so +data+ is nil; deleting again is a 404.
    def delete(name, trigger_id)
      call('DELETE', path(name, "/#{ApprovalChecks.id_segment(trigger_id, 'trigger')}"))
    end

    private

    def check_events(events)
      list = events.is_a?(Array) ? events.map { |e| e.is_a?(Symbol) ? e.to_s : e } : nil
      return list if list && list.size.between?(1, 4) && list.all? { |e| EVENTS.include?(e) }

      raise ApprovalChecks.invalid('events must list 1 to 4 of insert, update, delete, upsert', events: events)
    end

    def call(method, route, body: nil)
      HttpTransport.request(config: @config, method: method, path: route, body: body)
    end

    def path(name, tail = '')
      slug = Studio.require_project_slug(@config, 'functions')
      UrlGrammar.project_path(slug, "functions/#{ApprovalChecks.id_segment(name, 'function')}/triggers#{tail}")
    end
  end
end
