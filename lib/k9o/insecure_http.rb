# frozen_string_literal: true

require 'uri'
require 'net/http'

module K9o
  # Plain http off loopback: the one rule every Ruby client takes (Ruby parallel of +@k9o/core+ +insecure-http+).
  #
  # A base URL that is +http:+ and whose host is not loopback is refused when a client is built, unless the caller opts
  # in on purpose. Loopback is a string match on the host, never a DNS answer: +localhost+, +127.0.0.1+, +[::1]+ and any
  # +*.localhost+. +localhost.evil.com+ is not loopback, and neither is +127.0.0.2+.
  #
  # The opt-in is the environment variable +K9O_ALLOW_INSECURE_HTTP+ set to exactly +1+ or +true+, or the client option
  # +allow_insecure_http: true+. An explicit option (+true+ or +false+) wins over the environment. The opt-in is never
  # read from or written to a stored profile. When it lets a non-loopback http host through, one warning per process per
  # host names the host and nothing else.
  #
  # Redirects follow one policy (+classify_same_origin_redirect+, +send_following+): a redirect to plain http off loopback
  # is refused unless the hop is http to http under the opt-in, an https to http hop is always refused, a redirect to
  # another origin is refused (K9O_REDIRECT_REFUSED, reason cross_origin, naming the origin only), and a same-origin hop
  # keeps every header. The one exception is a presigned read (PRESIGNED_READ_ROUTES, +presigned_read_path?+): its one
  # hop to the object store is followed as a GET with no body and only a short allow-list of headers.
  module InsecureHttp
    ENV_NAME = 'K9O_ALLOW_INSECURE_HTTP'
    CODE = 'K9O_INVALID_BASE_URL'
    REDIRECT_REFUSED_CODE = 'K9O_REDIRECT_REFUSED'
    MAX_REDIRECTS = 5
    HINT = 'Use an https:// base URL. An install that serves only plain http can opt in with K9O_ALLOW_INSECURE_HTTP=1 ' \
           'or the client option allow_insecure_http: true; credentials and tokens then travel unencrypted.'

    # The fixed hint on a refused address that never takes the opt-in (a Vault address, a key-set URL). Names no opt-in.
    STRICT_HINT = 'Use an https:// address. This address does not take the plain-http opt-in.'

    # Headers a cross-origin redirect hop keeps. Everything else (authorization, dpop, cookie, x-api-key, x-k9o-*, any
    # header not named here) is dropped, so a credential header added later is dropped too.
    REDIRECT_KEEP_HEADERS = %w[
      accept accept-encoding accept-language cache-control pragma
      if-none-match if-modified-since if-match if-unmodified-since if-range
      range user-agent traceparent tracestate k9o-api-version
    ].freeze

    FOLLOWED = [301, 302, 303, 307, 308].freeze

    # The routes whose answer is a redirect to a presigned object URL on another origin: the only calls that follow a
    # redirect to another origin. Each route is a list of segment patterns: '@' is one segment starting with '@' followed
    # by at least one character (a project root), '*' is one non-empty segment, '**' is one or more non-empty segments
    # (last position only), and any other entry is a literal segment.
    PRESIGNED_READ_ROUTES = [
      # GET /@<projectSlug>/storage/public/<bucket>/<object key>: the public storage read.
      %w[@ storage public * **].freeze
    ].freeze

    WHY = {
      'no_location' => 'the response has no Location',
      'bad_location' => 'the Location is not an http(s) URL',
      'downgrade' => 'it leaves https for plain http',
      'insecure_http' => 'it goes to plain http off loopback',
      'body_cross_origin' => 'it would send the request body to another origin',
      'loop' => 'it loops',
      'too_many' => "more than #{MAX_REDIRECTS} redirects",
      'cross_origin' => 'it goes to another origin, and this call stays on one origin',
      'presigned_one_hop' => 'a presigned read follows one redirect, as a GET without a body',
      'not_a_redirect' => 'this status is not a redirect the client follows',
      'not_home_region' => "the target is not this organization's home-region gateway host for the same request",
      'refused_here' => "this route's answer is never followed as a redirect: it would send the request to a host the route chose"
    }.freeze

    @warned = {}
    @warned_mutex = Mutex.new

    module_function

    def loopback_host?(hostname)
      h = hostname.to_s.downcase
      return true if ['localhost', '127.0.0.1', '[::1]'].include?(h)

      h.length > '.localhost'.length && h.end_with?('.localhost') && !h.start_with?('.')
    end

    # True only for the exact strings "1" and "true".
    def parse_opt_in(value)
      value == '1' || value == 'true'
    end

    def opt_in_from_env(env = ENV)
      parse_opt_in(env[ENV_NAME])
    end

    # An explicit true or false wins over the environment; nil leaves it to the environment; anything else is off.
    def resolve_opt_in(option = nil, env = ENV)
      return true if option == true
      return false unless option.nil?

      opt_in_from_env(env)
    end

    def parse_url(url)
      u = URI.parse(url.to_s)
      scheme = u.scheme.to_s.downcase
      return nil unless %w[http https].include?(scheme)
      return nil if u.host.nil? || u.host.empty?

      u
    rescue URI::Error
      nil
    end

    def hostport(uri)
      host = uri.host.to_s.downcase
      uri.port && uri.port != uri.default_port ? "#{host}:#{uri.port}" : host
    end

    # "allowed", "refused" or "allowed-with-warning". Pure.
    def classify_base_url_transport(base_url, opt_in)
      u = parse_url(base_url)
      return 'refused' if u.nil?
      return 'allowed' if u.scheme.downcase == 'https'
      return 'allowed' if loopback_host?(u.host)

      opt_in ? 'allowed-with-warning' : 'refused'
    end

    def refusal(host, strict = false)
      KError.new(
        code: CODE,
        message: "Plain http to #{host} is refused: it is not a loopback host, so credentials and tokens would travel unencrypted.",
        context: { host: host },
        recommendation: strict ? STRICT_HINT : HINT
      )
    end

    def warning(host)
      "warning: #{host} is reached over plain http; credentials and tokens travel unencrypted. Set up TLS where you can."
    end

    # Print the warning once per process per host (to standard error, or +sink+). True when it printed.
    def warn_once(host, sink = nil)
      key = host.downcase
      first = @warned_mutex.synchronize do
        next false if @warned.key?(key)

        @warned[key] = true
      end
      return false unless first

      line = warning(host)
      sink ? sink.call(line) : $stderr.puts(line)
      true
    end

    # Tests only.
    def reset_warnings_for_test
      @warned_mutex.synchronize { @warned.clear }
    end

    # Apply the rule to a base URL at client construction.
    # Raises K9o::KError (K9O_INVALID_BASE_URL) for plain http off loopback without the opt-in.
    def assert_secure_base_url(base_url, allow_insecure_http = nil, env = ENV, warn_sink = nil, strict: false)
      # +strict+ is for an address that never takes the opt-in (a Vault address, a key-set URL).
      opt_in = strict ? false : resolve_opt_in(allow_insecure_http, env)
      verdict = classify_base_url_transport(base_url, opt_in)
      u = parse_url(base_url)
      host = u.nil? ? '' : hostport(u)
      case verdict
      when 'allowed-with-warning' then warn_once(host, warn_sink)
      when 'refused' then raise refusal(host, strict)
      end
      nil
    end

    # --- redirects ---------------------------------------------------------------------------------------------

    def credential_header?(name)
      !REDIRECT_KEEP_HEADERS.include?(name.to_s.downcase)
    end

    # A copy of +headers+ (name => value) with only the allow-listed names, lower-cased.
    def strip_credential_headers(headers)
      headers.each_with_object({}) do |(k, v), acc|
        acc[k.to_s.downcase] = v unless credential_header?(k)
      end
    end

    def origin_of(uri)
      "#{uri.scheme.downcase}://#{uri.host.to_s.downcase}:#{uri.port}"
    end

    # "follow-keep-credentials", "follow-drop-credentials" or "refuse". Pure.
    def classify_redirect(from_url, to_url, opt_in)
      f = parse_url(from_url)
      t = parse_url(to_url)
      return 'refuse' if f.nil? || t.nil? || !t.userinfo.nil?

      if t.scheme.downcase == 'http'
        return 'refuse' unless f.scheme.downcase == 'http'
        return 'refuse' if !loopback_host?(t.host) && !opt_in
      end
      origin_of(f) == origin_of(t) ? 'follow-keep-credentials' : 'follow-drop-credentials'
    end

    # The decision for one hop of an ordinary call: a hop to another origin is refused instead of followed without
    # credentials. Same-origin hops decide as +classify_redirect+ does. Pure.
    def classify_same_origin_redirect(from_url, to_url, opt_in)
      d = classify_redirect(from_url, to_url, opt_in)
      d == 'follow-drop-credentials' ? 'refuse' : d
    end

    # True when a request path is one of PRESIGNED_READ_ROUTES. The query and fragment are ignored. The path must be
    # absolute with no empty segment and no '.' or '..' segment (percent-encoded or not), so an object key or slug
    # cannot turn another route into a match. The match is exact and case-sensitive. Pure.
    def presigned_read_path?(path)
      p = path.to_s.split(/[?#]/, 2).first.to_s
      return false unless p.start_with?('/')

      rest = p[1..]
      segs = rest.empty? ? [''] : rest.split('/', -1)
      return false if segs.any? { |x| x.empty? || ['.', '..'].include?(x.gsub(/%2e/i, '.')) }

      PRESIGNED_READ_ROUTES.any? do |route|
        next false if route.last == '**' ? segs.length < route.length : segs.length != route.length

        route.each_with_index.all? do |pat, i|
          case pat
          when '@' then segs[i].length > 1 && segs[i].start_with?('@')
          when '*', '**' then true
          else segs[i] == pat
          end
        end
      end
    end

    def origin_label(url)
      u = URI.parse(url.to_s)
      return nil if u.scheme.nil?

      if %w[http https].include?(u.scheme.downcase) && u.host
        "#{u.scheme.downcase}://#{u.host.downcase}#{u.port && u.port != u.default_port ? ":#{u.port}" : ''}"
      else
        u.scheme.downcase
      end
    rescue URI::Error
      nil
    end

    def resolve_location(base, location)
      loc = location.to_s.strip
      return nil if loc.empty?

      URI.join(base, loc).to_s
    rescue URI::Error
      nil
    end

    def redirect_refusal(status, location_origin, reason)
      where = location_origin.nil? ? 'no usable Location' : "Location #{location_origin}"
      KError.new(
        code: REDIRECT_REFUSED_CODE,
        message: "The server answered #{status} (#{where}); not followed: #{WHY.fetch(reason)}.",
        context: { status: status, locationOrigin: location_origin, reason: reason },
        recommendation: %w[downgrade insecure_http].include?(reason) ? 'Serve the redirect target over https.' : nil,
        status: status
      )
    end

    # Refuse an answer a caller's +http_client+ fetched from another origin than +asked+ (a URI) by following a
    # redirect itself. Net::HTTP never follows, and the SDK follows each hop by hand, so a client that answers for
    # another origin has followed one on its own. Seen only when the response reports where it came from
    # (+response.uri+, set by Net::HTTP for a request built from a URI); the request has then already gone to the
    # redirect target with its headers and body, and only the answer is withheld.
    def refuse_answer_from_elsewhere!(response, asked)
      got = response.respond_to?(:uri) ? response.uri : nil
      return if got.nil?

      a = parse_url(asked.to_s)
      g = parse_url(got.to_s)
      return if a.nil? || g.nil? || origin_of(a) == origin_of(g)

      reason = a.scheme.downcase == 'https' && g.scheme.downcase == 'http' ? 'downgrade' : 'cross_origin'
      raise redirect_refusal(0, origin_label(got.to_s), reason)
    end

    # Send +req+ (a Net::HTTP request for +uri+) and follow redirects by hand under the policy. +http_for+ answers the
    # Net::HTTP object for a URI (the injected client in tests, a fresh one otherwise). 304 and every non-3xx answer
    # come back as they are. A 3xx the client does not follow, a missing or unusable Location, a loop, more than
    # MAX_REDIRECTS hops, or a hop the policy refuses raises K9o::KError (K9O_REDIRECT_REFUSED). A hop to another
    # origin is refused as cross_origin before anything is sent there; a hop the policy refuses for another reason keeps
    # that reason. With +presigned_read: true+ (+presigned_read_path?+) one hop to another origin is followed, as a GET
    # with no body and only REDIRECT_KEEP_HEADERS; a body-carrying hop is refused (body_cross_origin), and no redirect
    # after it is followed (presigned_one_hop).
    def send_following(uri:, req:, opt_in:, http_for:, presigned_read: false)
      visited = { uri.to_s => true }
      hops = 0
      left_origin = false
      method = req.method
      headers = req.each_header.to_h { |k, v| [k.downcase, v] }
      body = req.body
      current = uri
      http = http_for.call(current)
      loop do
        response = http.request(req)
        refuse_answer_from_elsewhere!(response, current)
        status = response.code.to_i
        return response if status < 300 || status > 399 || status == 304

        location = HttpTransport.header_of(response, 'location')
        unless FOLLOWED.include?(status)
          raise redirect_refusal(status, location.nil? ? nil : origin_label(resolve_location(current.to_s, location)), 'not_a_redirect')
        end
        raise redirect_refusal(status, nil, 'no_location') if location.nil? || location.strip.empty?

        nxt = resolve_location(current.to_s, location)
        raise redirect_refusal(status, nil, 'bad_location') if nxt.nil?

        label = origin_label(nxt)
        decision = classify_redirect(current.to_s, nxt, opt_in)
        if decision == 'refuse'
          np = parse_url(nxt)
          reason = if np.nil? || !np.userinfo.nil?
                     'bad_location'
                   elsif current.scheme.downcase == 'https'
                     'downgrade'
                   else
                     'insecure_http'
                   end
          raise redirect_refusal(status, label, reason)
        end
        raise redirect_refusal(status, label, 'presigned_one_hop') if left_origin
        raise redirect_refusal(status, label, 'cross_origin') if decision == 'follow-drop-credentials' && !presigned_read
        raise redirect_refusal(status, label, 'too_many') if hops + 1 > MAX_REDIRECTS
        raise redirect_refusal(status, label, 'loop') if visited.key?(nxt)

        visited[nxt] = true
        hops += 1
        if (status == 303 && method != 'HEAD') || ([301, 302].include?(status) && method == 'POST')
          method = 'GET'
          body = nil
          headers = headers.reject { |k, _| %w[content-type content-length].include?(k) }
        end
        if decision == 'follow-drop-credentials'
          raise redirect_refusal(status, label, 'body_cross_origin') unless body.nil?
          raise redirect_refusal(status, label, 'presigned_one_hop') unless method == 'GET'

          headers = strip_credential_headers(headers)
          left_origin = true
        end
        current = URI.parse(nxt)
        req = Net::HTTPGenericRequest.new(method, !body.nil?, method != 'HEAD', current.request_uri)
        headers.each { |k, v| req[k] = v }
        req.body = body unless body.nil?
        http = http_for.call(current)
      end
    end

    # One exchange for a route whose answer is the callee's own: every 3xx (304 too) raises K9O_REDIRECT_REFUSED, and
    # Net::HTTP's own resend of an idempotent request is switched off.
    def send_refusing(uri:, req:, http_for:)
      http = http_for.call(uri)
      resends = http.max_retries if http.respond_to?(:max_retries=)
      begin
        http.max_retries = 0 if resends
        response = http.request(req)
      ensure
        http.max_retries = resends if resends
      end
      refuse_answer_from_elsewhere!(response, uri)
      status = response.code.to_i
      return response if status < 300 || status > 399

      location = HttpTransport.header_of(response, 'location')
      origin = location.nil? ? nil : origin_label(resolve_location(uri.to_s, location))
      raise redirect_refusal(status, origin, 'refused_here')
    end

    # --- the home-region redirect ------------------------------------------------------------------------------

    # True when +target+ is another gateway host of the same organization, family and apex as +asked+, and a regional one.
    def same_org_regional_host?(asked, target)
      from = UrlGrammar.parse_api_host(asked)
      to = UrlGrammar.parse_api_host(target)
      !from.nil? && !to.nil? && !to.region.nil? && !from.org_slug.nil? && to.org_slug == from.org_slug &&
        to.family == from.family && to.apex == from.apex
    end

    # The URL a 308 may send the request to, or raises the refusal. Only an https URL with no userinfo, port or
    # fragment, on another regional gateway host of the same organization, for the same path and query, is accepted.
    def home_target(asked, location, status)
      raise redirect_refusal(status, nil, 'no_location') if location.nil? || location.strip.empty?

      nxt = resolve_location(asked.to_s, location)
      raise redirect_refusal(status, nil, 'bad_location') if nxt.nil?

      label = origin_label(nxt)
      to = parse_url(nxt)
      from = asked
      if to.nil? || to.scheme.to_s.downcase != 'https' || to.host.to_s.empty? || !to.userinfo.nil? ||
         to.port != to.default_port || !to.fragment.nil?
        raise redirect_refusal(status, label, 'bad_location')
      end
      if to.host.downcase == from.host.to_s.downcase || to.request_uri != from.request_uri ||
         !same_org_regional_host?(from.host, to.host)
        raise redirect_refusal(status, label, 'not_home_region')
      end
      to
    end

    # Send +req+ to a route that answers only at the project's home region. A 308 is followed once, with the same
    # method, headers (the credential included) and body, only to an https regional gateway host of the same
    # organization for the same path and query. Every other redirect, a second 308 and any other target raise
    # K9o::KError (K9O_REDIRECT_REFUSED) before the credential is sent there. 304 and every non-3xx answer come back.
    def send_home_region(uri:, req:, http_for:)
      response = http_for.call(uri).request(req)
      current = uri
      refuse_answer_from_elsewhere!(response, current)
      [false, true].each do |followed|
        status = response.code.to_i
        return response if status < 300 || status > 399 || status == 304

        location = HttpTransport.header_of(response, 'location')
        if status != 308 || followed
          origin = location.nil? ? nil : origin_label(resolve_location(current.to_s, location))
          raise redirect_refusal(status, origin, followed && status == 308 ? 'too_many' : 'not_a_redirect')
        end

        target = home_target(current, location, status)
        headers = req.each_header.to_h { |k, v| [k.downcase, v] }
        body = req.body
        req = Net::HTTPGenericRequest.new(req.method, !body.nil?, req.method != 'HEAD', target.request_uri)
        headers.each { |k, v| req[k] = v }
        req.body = body unless body.nil?
        current = target
        response = http_for.call(current).request(req)
        refuse_answer_from_elsewhere!(response, current)
      end
      response
    end
  end
end
