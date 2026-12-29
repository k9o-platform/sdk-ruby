# frozen_string_literal: true

module K9o
  # The transport behind client.extensions.get(slug). It holds the client's configuration, sends only the routes and
  # functions its extension declares, only to the client's own gateway, and nothing can change it.
  class ExtensionTransport
    # A slug (extension or project) as it appears in a route.
    SLUG = /\A[a-z0-9-]+\z/.freeze
    # An extension slug as the gateway stores it in a function's name (<slug>_<manifest name>).
    FUNCTION_SLUG = /\A[a-z][a-z0-9-]{1,62}\z/.freeze
    PLACEHOLDER = /\{([a-z][a-z0-9_]*)\}/.freeze

    def initialize(config, project, slug, operations, functions, options = ExtensionRuns::Options.new)
      @options = options.dup.freeze
      @config = config
      @project = project.dup.freeze
      @slug = slug.dup.freeze
      @operations = operations.values.freeze
      # A client with no credential calls no function: the invoke route would only answer 401.
      @declared = !functions.empty?
      credential = config.api_key.is_a?(String) && !config.api_key.empty?
      @functions = (credential ? functions.values : []).freeze
      freeze
    end

    # Never the configuration: it holds the credential.
    def inspect
      "#<K9o::ExtensionTransport #{@slug}>"
    end

    # One route: <METHOD> /@<project>/extensions/<slug>/api<path>. The answer is the extension's own: parsed JSON, the
    # text of a text/* answer, the bytes of anything else, nil for 204. Every redirect is refused and nothing is retried.
    # A call that went on as a run is waited for; with no copy of its answer kept, the K9o::ExtensionRun is returned.
    def call(operation, path_params, query, body)
      raise unavailable('route') unless @operations.include?(operation)

      path = "extensions/#{@slug}/api#{fill(operation, path_params)}"
      json = raw = nil
      case operation.body
      when 'bytes'
        raise invalid('body', 'type', 'body must be a String of bytes') unless body.is_a?(String)

        raw = body.b
      when 'json'
        json = body
      else
        raise invalid('body', 'unexpected', 'this route takes no body') unless body.nil?
      end
      # A call that may write carries one key, so the platform knows a repeat of it. A read is safe to repeat.
      key = operation.http_method == 'GET' ? nil : ExtensionRuns.idempotency_key(@options.idempotency_key)
      headers = ExtensionRuns.call_headers(key, @options.run_after_sec)
      on_run = lambda do |run|
        ExtensionRuns.route_value(ExtensionRuns.follow(@config, @project, @slug, run, @options), run.url)
      end
      ExtensionRuns.keyed(key) do
        HttpTransport.passthrough(config: @config, method: operation.http_method, path: project_path(path),
                                  query: clean_query(query), json: json, raw: raw, headers: headers, on_run: on_run)
      end
    end

    # POST /@<project>/functions/<slug>_<name>/invoke; returns the invoke K9o::Envelope unchanged.
    def invoke(slug, function, payload)
      if @declared && @functions.empty?
        raise KError.new(code: 'K9O_UNAUTHENTICATED', message: "calling an extension's function requires an api_key on the client")
      end
      raise unavailable('function') unless slug == @slug && @functions.include?(function)

      path = project_path("functions/#{encode_segment("#{@slug}_#{function}")}/invoke")
      key = ExtensionRuns.idempotency_key(@options.idempotency_key)
      headers = ExtensionRuns.call_headers(key, @options.run_after_sec)
      on_run = lambda do |run|
        ExtensionRuns.function_value(ExtensionRuns.follow(@config, @project, @slug, run, @options), run.url)
      end
      ExtensionRuns.keyed(key) do
        HttpTransport.request(config: @config, method: 'POST', path: path, headers: headers,
                              body: payload.nil? ? {} : { 'payload' => payload }, refuse_redirects: true, on_run: on_run)
      end
    end

    private

    def project_path(sub)
      UrlGrammar.validate_slug(@project, 'project')
      UrlGrammar.project_path(@project, sub)
    end

    def invalid(field, reason, message)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "extensions: #{message}",
                 context: { 'field' => field, 'reason' => reason })
    end

    def unavailable(what)
      KError.new(code: 'K9O_EXTENSION_BINDING_UNAVAILABLE', message: "the extension \"#{@slug}\" declares no such #{what}")
    end

    # Everything but the RFC 3986 unreserved characters.
    def encode_segment(value)
      value.b.gsub(/[^A-Za-z0-9\-._~]/n) { |c| format('%%%02X', c.ord) }
    end

    # A literal part of a path template keeps what may stand in a path, so "?" and "#" never start a query or fragment.
    def literal(text)
      text.b.gsub(%r{[^A-Za-z0-9\-._~!$&'()*+,;=:@/%]}n) { |c| format('%%%02X', c.ord) }
    end

    def fill(operation, values)
      unless values.is_a?(Hash) && values.keys.sort_by(&:to_s) == operation.params.sort
        raise invalid('path', 'count', 'the path values do not match the route')
      end

      parts = operation.path.split(PLACEHOLDER, -1)
      # A brace between placeholders is one nothing fills: it is never sent, encoded or not.
      if parts.each_with_index.any? { |part, i| i.even? && part.match?(/[{}]/) }
        raise KError.new(code: 'K9O_INTERNAL_ERROR', message: 'the operation table holds a placeholder that cannot be filled')
      end
      parts.each_with_index.map do |part, i|
        next literal(part) if i.even?

        value = values.fetch(part)
        raise invalid(part, 'required', "#{part} must be a non-empty string") unless value.is_a?(String) && !value.empty?
        # A URL parser collapses "." and ".." (also as %2e) out of the path. The value is never echoed.
        raise invalid(part, 'dot_segment', "#{part} must not be a dot segment") if Extensions.dot_segment?(value.b)

        encode_segment(value)
      end.join
    end

    def clean_query(query)
      return nil if query.nil?
      unless query.is_a?(Hash) && query.keys.all? { |k| k.is_a?(String) || k.is_a?(Symbol) }
        raise invalid('query', 'type', 'query must be a Hash with String keys')
      end

      query.reject { |_, v| v.nil? }
    end
  end
end
