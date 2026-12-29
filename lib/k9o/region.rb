# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

module K9o
  # Regional host resolution.
  #
  # A region-free org host `<org>.api.<rest>` (or `<org>.api-staging.<rest>`)
  # redirects GET/HEAD only and REFUSES a request carrying a body /
  # Authorization / cookie, so credentials must go to `<org>.api-<rgn>.<rest>`.
  # The SDK learns the region with ONE unauthenticated HEAD to the configured
  # host (Net::HTTP never follows redirects, so the 308 is read, not followed),
  # takes the 308 `Location`, and caches the regional origin per client config.
  #
  # Nothing here knows an apex: the host comes from the configured base URL and
  # `<rest>` is whatever follows the gateway label, so public-cloud,
  # internal-apex, air-gapped and localhost deployments all work.
  #
  # - Only a region-free org host (see UrlGrammar.parse_api_host) is ever
  #   probed; any other base URL is used exactly as given.
  # - The probe carries no Authorization, cookie or default header.
  # - The Location is trusted only if https, no userinfo, no port, and host is
  #   exactly the same org and the same remainder with a region code
  #   ([a-z]{2}\d{2}) appended to the gateway label.
  # - Any other status or failure keeps the configured base URL. A definite
  #   answer is cached; a network failure of the probe is not.
  # - `421 K9O_WRONG_REGION` (the organization or its project is in another
  #   region): see +follow_refusal+.
  module Region
    # The registry's address, exactly: no user information, port, path, query or fragment can be spelled this way.
    REGISTRY_ADDRESS = %r{\Ahttps://([a-z0-9.-]+)/?\z}.freeze

    # Routes whose answer can come from code behind the gateway (an extension, a function, an MCP server, a model,
    # billing): a 421 there is not the gateway's. The key set is read from one address only.
    PASS_THROUGH = %r{\A(/@[^/]+)?/(billing(/|\z)|(extensions/|mcp/?\z|mcp/servers/[^/]+/call/?\z|functions/[^/]+/invoke/?\z|
                     compute/llms/[^/]+/invoke(-stream)?/?\z|ai/|data/[^/]+/actions/[^/]+/?\z|showroom/agent/invoke/?\z|rampart/jwks/?\z))}x.freeze

    # A dot segment, a backslash or a control character can move a path to another route.
    MOVES_THE_PATH = %r{[\x00-\x1f\\\x7f]|(\A|/)\.\.?(/|\z)}.freeze
    PLAIN_ESCAPE = /%(2[de]|3[0-9]|4[0-9a-f]|5[0-9af]|6[1-9a-f]|7[0-9ae])/i.freeze

    PROOF_HEADERS = %w[x-k9o-step-up-proof x-k9o-step-up-handoff].freeze
    REPEATABLE_METHODS = %w[GET HEAD PUT DELETE].freeze

    # One per call: a call follows one 421 at most, however often it is retried for other reasons.
    Turn = Struct.new(:followed)

    module_function

    # The regional origin `location` may name for `host`, or nil. Pure.
    def origin_from_location(host, location, base)
      from = UrlGrammar.parse_api_host(host)
      return nil if from.nil? || from.org_slug.nil? || !from.region.nil?

      begin
        u = URI.join(base.sub(%r{/+\z}, '') + '/', location)
      rescue URI::Error, ArgumentError
        return nil
      end
      return nil unless u.is_a?(URI::HTTPS) && u.scheme == 'https'
      return nil unless u.userinfo.nil? && u.user.nil? && u.password.nil?
      return nil unless u.port == u.default_port

      h = u.host.to_s.downcase
      to = UrlGrammar.parse_api_host(h)
      return nil if to.nil? || to.region.nil?
      return nil unless to.org_slug == from.org_slug && to.family == from.family && to.apex == from.apex

      "https://#{h}"
    end

    # The regional address `base_url` (a 421's `context.base_url`) names for
    # the organization `asked` was sent to, or nil. Pure.
    def origin_from_refusal(asked, base_url)
      return nil unless base_url.is_a?(String) && base_url.valid_encoding?

      named = REGISTRY_ADDRESS.match(base_url)
      return nil if named.nil?

      begin
        asked_host = URI.parse(asked).host.to_s.downcase
      rescue URI::Error
        return nil
      end
      host = named[1]
      from = UrlGrammar.parse_api_host(asked_host)
      to = UrlGrammar.parse_api_host(host)
      return nil if from.nil? || from.org_slug.nil? || to.nil? || to.region.nil? || host == asked_host
      return nil unless to.org_slug == from.org_slug && to.family == from.family && to.apex == from.apex

      "https://#{host}"
    end

    # Decided on the path as a server may read it. In doubt it passes through: the only cost is a 421 that is not
    # followed.
    def passes_through?(path)
      read = path.to_s.b.split(/[?#]/, 2).first.to_s
      read = read.gsub(PLAIN_ESCAPE) { Regexp.last_match(1).hex.chr }.gsub(%r{/{2,}}, '/').downcase
      MOVES_THE_PATH.match?(read) || PASS_THROUGH.match?(read)
    end

    # True for a call that is safe to send twice and carries no single-use proof.
    def may_send_again?(method, headers)
      REPEATABLE_METHODS.include?(method.to_s.upcase) && headers.none? { |name, _| PROOF_HEADERS.include?(name.to_s.downcase) }
    end

    # Answer the gateway's `421 K9O_WRONG_REGION`: remember the regional address
    # it names for this client, and give back the URL to send the same call to
    # once, or nil when the answer stays the caller's. A call that is not safe
    # to repeat gets nil, and the next call goes to the new address. Nothing is
    # sent to an address that is not this organization's own, nor again to the
    # host that answered. `track: false` is for a call sent to an origin of its
    # own, which must not move the client.
    def follow_refusal(config, status, content, method:, url:, path:, headers:, turn:, request_body: nil, track: true, answered: url)
      return nil if status != 421 || turn.followed || passes_through?(path)

      begin
        body = JSON.parse(content.to_s.dup.force_encoding(Encoding::UTF_8))
      rescue JSON::ParserError, EncodingError
        return nil
      end
      return nil unless body.is_a?(Hash) && body['code'] == 'K9O_WRONG_REGION' && body['message'].is_a?(String)

      context = body['context']
      origin = origin_from_refusal(url, context.is_a?(Hash) ? context['base_url'] : nil)
      return nil if origin.nil?

      turn.followed = true
      config.region_mutex.synchronize { config.regional_origin = origin } if track
      # A followed redirect may already have ended at that address.
      return nil if URI.parse(answered).host.to_s.downcase == origin.delete_prefix('https://')

      # A stream or a file-like body is consumed by the first send.
      return nil unless may_send_again?(method, headers) && (request_body.nil? || request_body.is_a?(String))

      # A connection the caller supplied may be bound to the host that answered.
      own = config.http_client
      return nil if own.respond_to?(:address) && own.address != origin.delete_prefix('https://')

      "#{origin}#{URI.parse(url).request_uri}"
    end

    # The address a request is sent to. A "." or ".." segment in the path, percent-encoded or not, is refused before
    # anything is sent; the query is not checked.
    def request_url(config, path, origin: nil)
      if path.split(/[?#]/, 2).first.to_s.split('/').any? { |s| ['.', '..'].include?(s.b.gsub(/%2e/i, '.')) }
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: 'request path must not contain a dot segment')
      end

      "#{(origin || resolve_origin(config)).sub(%r{/\z}, '')}#{path}"
    end

    # The origin requests for this client go to: the cached regional origin
    # once learned, else the configured base URL. Never raises.
    def resolve_origin(config)
      config.region_mutex.synchronize do
        cached = config.regional_origin
        return cached unless cached.nil?

        origin, cacheable = probe(config)
        config.regional_origin = origin if cacheable
        origin
      end
    end

    def probe(config)
      configured = config.base_url
      begin
        uri = URI.parse(configured)
        host = uri.host.to_s.downcase
      rescue URI::Error
        return [configured, true]
      end
      parsed_host = UrlGrammar.parse_api_host(host)
      return [configured, true] if parsed_host.nil? || parsed_host.org_slug.nil? || !parsed_host.region.nil?

      begin
        probe_uri = URI.parse("#{configured.sub(%r{/+\z}, '')}/")
        http = config.http_client || ::Net::HTTP.new(probe_uri.host, probe_uri.port)
        http.use_ssl = (probe_uri.scheme == 'https')
        http.read_timeout = 30
        # Deliberately NOT built from default_headers / api_key / org slug.
        req = ::Net::HTTP::Head.new(probe_uri.request_uri)
        req['accept'] = '*/*'
        res = http.request(req)
        # A 429 or a 5xx says nothing about the address.
        return [configured, false] if res.code.to_i == 429 || res.code.to_i >= 500

        if res.code.to_s == '308'
          loc = res['location']
          origin = loc.nil? ? nil : origin_from_location(host, loc.to_s, configured)
          return [origin, true] unless origin.nil?
        end
        [configured, true]
      rescue StandardError
        [configured, false]
      end
    end
  end
end
