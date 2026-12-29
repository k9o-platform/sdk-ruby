# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'
require 'time'
require_relative 'multipart'
require_relative 'insecure_http'

module K9o
  # Retry + backoff policy. Applied to idempotent methods
  # (GET/HEAD/OPTIONS/DELETE) on transient failures only (transport error /
  # 502 / 503 / 504 / 429); semantic 4xx and non-idempotent methods are
  # never retried.
  class RetryConfig
    attr_reader :max_retries, :backoff, :initial_delay_ms, :max_delay_ms

    # backoff: 'exponential' | 'linear' | 'none'
    def initialize(max_retries: 3, backoff: 'exponential', initial_delay_ms: 100, max_delay_ms: 5000)
      @max_retries = max_retries
      @backoff = backoff
      @initial_delay_ms = initial_delay_ms
      @max_delay_ms = max_delay_ms
    end

    def self.default
      new
    end
  end

  # Per-instance HTTP config bound on K9oClient.
  class HttpClientConfig
    attr_reader :base_url, :api_key, :org_slug, :project_slug, :default_headers, :http_client, :retry_config,
                :region_mutex, :expected_key_refs, :allow_insecure_http
    # Cached regional origin (see K9o::Region); nil until a definite answer.
    attr_accessor :regional_origin

    def initialize(base_url:, api_key: nil, org_slug: nil, project_slug: nil, default_headers: {}, http_client: nil,
                   retry_config: nil, expected_key_refs: nil, allow_insecure_http: false)
      @expected_key_refs = expected_key_refs
      # The resolved plain-http opt-in (see K9o::InsecureHttp). Only lets a redirect go http to http off loopback; the
      # base URL was checked when the client was built.
      @allow_insecure_http = allow_insecure_http == true
      @base_url = base_url
      @api_key = api_key
      @org_slug = org_slug
      @project_slug = project_slug
      @default_headers = default_headers.freeze
      @http_client = http_client
      @retry_config = retry_config
      @region_mutex = Mutex.new
      @regional_origin = nil
    end
  end

  # HTTP transport using Net::HTTP stdlib.
  module HttpTransport
    # Seconds to wait for a response, as in the Python SDK (120 s read). A long call, such as Rampart `classify` on a long input, can run about 20 s.
    DEFAULT_READ_TIMEOUT = 120
    RETRYABLE_METHODS = %w[GET HEAD OPTIONS DELETE].freeze
    RETRYABLE_STATUS = [502, 503, 504, 429].freeze

    # A run id as a path segment: nothing in it can move the route.
    RUN_ID = /\A[A-Za-z0-9_-]{1,128}\z/.freeze
    # A call the platform moved to a run, and where the call was sent.
    PlatformRun = Struct.new(:run_id, :retry_after_sec, :url)

    module_function

    # Seconds from a Retry-After header: a whole number of seconds or an HTTP date. nil when absent or unreadable.
    def parse_retry_after(value)
      seconds = KError.retry_after_from_header(value)
      return seconds if seconds || value.nil?

      [(Time.httpdate(value.strip) - Time.now).ceil, 0].max
    rescue ArgumentError
      nil
    end

    # The run a 202 names in the platform's K9O-Run header, or nil: a 202 without it is the extension's own answer.
    def platform_run(response, url)
      return nil unless response.code.to_i == 202

      run_id = header_of(response, 'k9o-run')
      return nil if run_id.nil?

      unless RUN_ID.match?(run_id.b)
        raise KError.new(code: 'K9O_INTERNAL_ERROR', message: "The answer from #{logged_url(url)} names a run id that is not one",
                         context: { url: logged_url(url), status: 202 }, status: 202,
                         request_id: KError.request_id_from_header(header_of(response, 'x-k9o-request-id')))
      end
      PlatformRun.new(run_id, parse_retry_after(header_of(response, 'retry-after')), url)
    end

    # A URL as errors name it: never the query or the fragment, which can carry personal data or tokens.
    def logged_url(url)
      url.to_s.split(/[?#]/, 2).first.to_s
    end

    # A transport error's text, with the query of any URL it quotes removed.
    def cause_text(message)
      message.to_s.gsub(/\?[^\s"'<>)\]]+/, '')
    end

    # Issue a request with retry on transient failures. Idempotent methods
    # are retried with backoff per config.retry_config;
    # semantic / non-idempotent failures raise immediately.
    #
    # `headers:` carries per-call header overrides on top of
    # `config.default_headers` — e.g. `client.kibo.vault.secrets.reveal`'s
    # single-use `X-K9O-Reveal-Challenge` header, which is per-request rather
    # than a client-wide default.
    #
    # `multipart:` is an array of parts (see K9o::Multipart) sent as a
    # multipart/form-data body instead of JSON.
    #
    # `authenticated: false` sends NO credential: no api_key bearer, and any
    # authorization / cookie header from `default_headers` or `headers:` is dropped.
    #
    # `origin:` sends the request to that origin instead of the client's regional base. Only the end-user credential
    # flows set it, after the rule in K9o::Locate.
    #
    # `bare: true` is for the few public feeds that answer `{ ...fields, meta }` without a `data` wrapper (the Rampart
    # key feed): the fields come back as `data`.
    #
    # `strict: true` is for a fetch that ignores the plain-http opt-in and never follows a redirect to another origin
    # (the Rampart key feed): the URL must be https unless it is loopback.
    #
    # Every call refuses a redirect to another origin (K9O_REDIRECT_REFUSED, reason cross_origin) and follows a
    # same-origin one with its credentials. The one exception is a presigned read (InsecureHttp.presigned_read_path?):
    # its one hop to the object store is followed as a GET with no body and no credential header.
    #
    # `home_redirect: true` is for a route that answers only at the project's home region and sends a 308 to that
    # region's host elsewhere: the one 308 is followed, with the credential, only to a regional gateway host of the same
    # organization over https for the same path and query. Any other redirect raises K9O_REDIRECT_REFUSED.
    #
    # `binary: true` is for download routes: a 2xx answer comes back as a K9o::Download (bytes and content type),
    # not parsed; an error answer is still the JSON error envelope.
    #
    # `on_run:` is set by the extension function calls: when the platform moves the call to a run, it is called with the
    # PlatformRun and gives the answer the run ends with. The call is not sent again for anything that goes wrong after that.
    def request(config:, method:, path:, body: nil, query: nil, headers: nil, authenticated: true, multipart: nil,
                raw_body: nil, bare: false, binary: false, origin: nil, strict: false, home_redirect: false, refuse_redirects: false,
                on_run: nil)
      turn = Region::Turn.new(false)
      answer = retry_with_backoff(method, config.retry_config || RetryConfig.default) do
        request_once(config: config, method: method, path: path, body: body, query: query, headers: headers,
                     authenticated: authenticated, multipart: multipart, raw_body: raw_body, bare: bare,
                     binary: binary, origin: origin, strict: strict, home_redirect: home_redirect, refuse_redirects: refuse_redirects,
                     turn: turn, follows_runs: !on_run.nil?)
      end
      # Outside the retries: nothing met while waiting for the run can send the call again.
      answer.is_a?(PlatformRun) ? on_run.call(answer) : answer
    end

    # A response header, or nil (also for response doubles that have no header table).
    def header_of(response, name)
      value = response[name]
      value.is_a?(String) ? value : nil
    rescue NameError, IndexError, TypeError
      nil
    end

    # Run a block with retry-with-backoff. Extracted so the retry policy is
    # unit-testable without a live HTTP round-trip.
    def retry_with_backoff(method, retry_config)
      last_error = nil
      attempt = 0
      while attempt <= retry_config.max_retries
        begin
          return yield
        rescue KError => e
          last_error = e
          raise e if attempt == retry_config.max_retries || !retryable?(e, method)

          delay_ms = compute_delay_ms(retry_config, attempt)
          sleep(delay_ms / 1000.0) if delay_ms > 0
          attempt += 1
        end
      end
      raise last_error
    end

    def retryable?(error, method)
      return false unless RETRYABLE_METHODS.include?(method.to_s.upcase)
      # The key service refused the call: sending it again can't change that.
      return false if error.context.is_a?(Hash) && (error.context['reason'] || error.context[:reason]) == 'kibo_rejected'
      return true if error.code == 'K9O_UPSTREAM_UNAVAILABLE'

      RETRYABLE_STATUS.include?(error.status)
    end

    def compute_delay_ms(config, attempt)
      return 0 if config.backoff == 'none'

      base = if config.backoff == 'linear'
               config.initial_delay_ms * (attempt + 1)
             else
               config.initial_delay_ms * (2**attempt)
             end
      capped = [base, config.max_delay_ms].min
      jitter = capped * 0.25 * (rand * 2 - 1)
      [(capped + jitter).to_i, 0].max
    end

    # Single-attempt request. `request` wraps this in retry-with-backoff.
    def request_once(config:, method:, path:, body: nil, query: nil, headers: nil, authenticated: true, multipart: nil,
                     raw_body: nil, bare: false, binary: false, origin: nil, strict: false, home_redirect: false,
                     refuse_redirects: false, turn: Region::Turn.new(false), follows_runs: false)
      url = Region.request_url(config, path, origin: origin)
      if query && !query.empty?
        url += '?' + URI.encode_www_form(query)
      end

      InsecureHttp.assert_secure_base_url(url, strict: true) if strict

      req_class = case method.to_s.upcase
                  when 'GET' then ::Net::HTTP::Get
                  when 'POST' then ::Net::HTTP::Post
                  when 'PATCH' then ::Net::HTTP::Patch
                  when 'PUT' then ::Net::HTTP::Put
                  when 'DELETE' then ::Net::HTTP::Delete
                  else raise ArgumentError, "Unsupported method: #{method}"
                  end

      uri = URI.parse(url)
      req = req_class.new(uri.request_uri)
      req['accept'] = 'application/json'
      config.default_headers.each { |k, v| req[k] = v }
      req['x-k9o-project-slug'] = config.project_slug if config.project_slug
      headers&.each { |k, v| req[k] = v }
      req['x-k9o-org-slug'] = config.org_slug if config.org_slug
      if authenticated
        req['authorization'] = "Bearer #{config.api_key}" if config.api_key
      else
        req.delete('authorization')
        req.delete('cookie')
      end

      if raw_body
        # Binary routes: the bytes go unchanged; the caller supplies the content-type in +headers+.
        req.body = raw_body
      elsif multipart
        # multipart/form-data: the encoder sets the boundary; never force JSON.
        data, content_type = Multipart.encode(multipart)
        req['content-type'] = content_type
        req.body = data
      elsif body
        req['content-type'] = 'application/json'
        req.body = JSON.dump(body)
      end

      connect = http_provider(config)
      answered = url
      http_for = lambda do |to|
        answered = to.to_s
        connect.call(to)
      end
      # A request object remembers the host it was sent to, so a second send gets a fresh one with the same headers.
      sent_headers = req.to_hash.transform_values { |values| values.join(', ') }
      payload = req.body
      dispatch = lambda do |to, request|
        if refuse_redirects
          InsecureHttp.send_refusing(uri: to, req: request, http_for: http_for)
        elsif home_redirect
          InsecureHttp.send_home_region(uri: to, req: request, http_for: http_for)
        else
          # No call follows a redirect to another origin, except the one hop of a presigned read.
          presigned = !strict && InsecureHttp.presigned_read_path?(path)
          InsecureHttp.send_following(uri: to, req: request, opt_in: strict ? false : config.allow_insecure_http,
                                      http_for: http_for, presigned_read: presigned)
        end
      end
      begin
        response = dispatch.call(uri, req)
        again = Region.follow_refusal(config, response.code.to_i, response.body, method: method, url: url, path: path,
                                      headers: sent_headers, turn: turn, request_body: payload, track: origin.nil?, answered: answered)
        if again
          url = again
          target = URI.parse(again)
          second = req_class.new(target.request_uri)
          sent_headers.each { |k, v| second[k] = v unless k == 'host' }
          second.body = payload unless payload.nil?
          response = dispatch.call(target, second)
        end
      rescue KError
        raise
      rescue => e
        raise KError.new(
          code: 'K9O_UPSTREAM_UNAVAILABLE',
          message: "Network error reaching #{logged_url(url)}: #{cause_text(e.message)}",
          context: { url: logged_url(url) },
          recommendation: 'Check connectivity to the gateway; retry with backoff if transient.'
        )
      end

      run = follows_runs ? platform_run(response, url) : nil
      run || envelope_answer(response, url, bare: bare, binary: binary)
    end

    # The gateway's envelope in an answer, or the error it carries.
    def envelope_answer(response, url, bare: false, binary: false)
      status = response.code.to_i

      return Envelope.new(data: nil, meta: Meta.new) if status == 204

      if binary && status >= 200 && status < 300
        return Download.new(body: (response.body || '').b, content_type: header_of(response, 'content-type'))
      end

      begin
        parsed = JSON.parse(response.body || '')
      rescue JSON::ParserError => e
        raise KError.new(
          code: 'K9O_INTERNAL_ERROR',
          message: "Failed to parse JSON response from #{logged_url(url)}: #{cause_text(e.message)}",
          context: { url: logged_url(url), status: status },
          status: status,
          request_id: KError.request_id_from_header(header_of(response, 'x-k9o-request-id'))
        )
      end

      if status >= 200 && status < 300
        if bare && parsed.is_a?(Hash)
          return Envelope.new(data: parsed.reject { |key, _| key == 'meta' },
                              meta: Meta.from_wire(parsed['meta'].is_a?(Hash) ? parsed['meta'] : {}))
        end

        unless parsed.is_a?(Hash) && parsed.key?('data') && parsed.key?('meta')
          raise KError.new(
            code: 'K9O_INTERNAL_ERROR',
            message: "Malformed envelope from #{logged_url(url)}: expected {data, meta}",
            context: { url: logged_url(url), status: status },
            status: status
          )
        end
        return Envelope.from_wire(parsed)
      end

      if parsed.is_a?(Hash) && parsed['code'].is_a?(String) && parsed['message'].is_a?(String)
        raise KError.from_wire(parsed, status, retry_after_header: header_of(response, 'retry-after'),
                                           request_id_header: header_of(response, 'x-k9o-request-id'))
      end

      raise KError.new(
        code: 'K9O_INTERNAL_ERROR',
        message: "Upstream returned #{status} with non-KError body",
        context: { url: logged_url(url), status: status },
        status: status,
        request_id: KError.request_id_from_header(header_of(response, 'x-k9o-request-id'))
      )
    end

    def http_provider(config)
      lambda do |u|
        h = config.http_client || ::Net::HTTP.new(u.host, u.port)
        h.use_ssl = (u.scheme == 'https')
        h.read_timeout = DEFAULT_READ_TIMEOUT
        h
      end
    end

    PASSTHROUGH_ACCEPT = 'application/json, text/*;q=0.5, */*;q=0.1'

    # One call to a route whose answer is not the gateway's {data, meta} envelope: an extension's own route. Same
    # configuration, credential, headers and https rule as +request+; every redirect is refused and there is no retry.
    # Returns parsed JSON, the text of a text/* answer, the bytes of anything else, nil for 204. A non-2xx answer raises
    # the gateway's KError. No error names the query. With `on_run:`, a call the platform moved to a run gives what `on_run`
    # gives, called with the PlatformRun.
    def passthrough(config:, method:, path:, query: nil, json: nil, raw: nil, headers: nil, on_run: nil)
      logged = Region.request_url(config, path)
      url = query && !query.empty? ? "#{logged}?#{URI.encode_www_form(query)}" : logged
      uri = URI.parse(url)
      req = ::Net::HTTPGenericRequest.new(method, !raw.nil? || !json.nil?, true, uri.request_uri)
      config.default_headers.each { |k, v| req[k] = v }
      req['x-k9o-project-slug'] = config.project_slug if config.project_slug
      req['x-k9o-org-slug'] = config.org_slug if config.org_slug
      req['accept'] = PASSTHROUGH_ACCEPT
      headers&.each { |k, v| req[k] = v }
      if raw
        req['content-type'] = 'application/octet-stream'
        req.body = raw
      elsif !json.nil?
        req['content-type'] = 'application/json'
        req.body = JSON.generate(json)
      end
      req['authorization'] = "Bearer #{config.api_key}" if config.api_key

      begin
        response = InsecureHttp.send_refusing(uri: uri, req: req, http_for: http_provider(config))
      rescue KError
        raise
      rescue StandardError => e
        raise KError.new(code: 'K9O_UPSTREAM_UNAVAILABLE', message: "Network error reaching #{logged}: #{e.class}",
                         context: { url: logged },
                         recommendation: 'Check connectivity to the gateway; retry with backoff if transient.')
      end
      run = on_run ? platform_run(response, logged) : nil
      run ? on_run.call(run) : passthrough_answer(response, logged)
    end

    def passthrough_answer(response, url)
      status = response.code.to_i
      request_id = header_of(response, 'x-k9o-request-id')
      unless status >= 200 && status < 300
        parsed = begin
          JSON.parse(utf8(response.body))
        rescue JSON::ParserError
          nil
        end
        if parsed.is_a?(Hash) && parsed['code'].is_a?(String) && parsed['message'].is_a?(String)
          raise KError.from_wire(parsed, status, retry_after_header: header_of(response, 'retry-after'),
                                                 request_id_header: request_id)
        end
        raise KError.new(code: 'K9O_INTERNAL_ERROR', message: "Upstream returned #{status}",
                         context: { url: logged_url(url), status: status }, status: status,
                         request_id: KError.request_id_from_header(request_id))
      end
      return nil if status == 204

      kind = header_of(response, 'content-type').to_s.downcase
      if kind.include?('json')
        begin
          return JSON.parse(utf8(response.body))
        rescue JSON::ParserError
          raise KError.new(code: 'K9O_INTERNAL_ERROR', message: "The answer from #{logged_url(url)} says it is JSON and is not",
                           context: { url: logged_url(url), status: status }, status: status,
                           request_id: KError.request_id_from_header(request_id))
        end
      end
      kind.start_with?('text/') ? utf8(response.body).scrub : (response.body || '').b
    end

    def utf8(body)
      (body || '').dup.force_encoding(Encoding::UTF_8)
    end

    # The error an `event: error` carries: the gateway's error body, or a general one when that cannot be read.
    def stream_error(payload, request_id)
      wire = begin
        JSON.parse(payload)
      rescue JSON::ParserError
        nil
      end
      if wire.is_a?(Hash) && wire['code'].is_a?(String) && wire['message'].is_a?(String)
        # The answer's own status was a success, so the error has none.
        return KError.from_wire(wire, nil, request_id_header: request_id)
      end

      KError.new(code: 'K9O_UPSTREAM_UNAVAILABLE', message: 'The stream ended with an error the client could not read',
                 context: {}, recommendation: 'Discard the text received so far and call again.', request_id: request_id)
    end

    # Open an SSE stream and return an Enumerator yielding decoded `data:`
    # payloads (parsed JSON). Used by Compute LLMs #invoke_stream
    # and the Realtime #subscribe SSE transport. The [DONE]
    # sentinel terminates the stream; non-2xx raises KError before any
    # event is yielded.
    # With `complete`, only [DONE] ends the stream well: an `event: error`, or an end without [DONE], raises.
    #
    # The Ruby async-iteration idiom is Enumerator — caller
    # writes `client.compute.llms.invoke_stream(...).each { |chunk| ... }`.
    def stream_sse(config:, method:, path:, body: nil, query: nil, headers: nil, idle_timeout: nil, raw: false, complete: false)
      url = Region.request_url(config, path)
      if query && !query.empty?
        url += '?' + URI.encode_www_form(query)
      end
      asked = url

      Enumerator.new do |yielder|
        url = asked
        region_turn = Region::Turn.new(false)
        loop do
          uri = URI.parse(url)
          again = nil
          http = config.http_client || ::Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = (uri.scheme == 'https')
          # The read timeout is a per-read idle limit, not a total limit on the stream.
          http.read_timeout = idle_timeout || 300

          req_class = case method.to_s.upcase
                      when 'GET' then ::Net::HTTP::Get
                      when 'POST' then ::Net::HTTP::Post
                      else raise ArgumentError, "Unsupported stream method: #{method}"
                      end
          req = req_class.new(uri.request_uri)
          req['accept'] = 'text/event-stream'
          headers&.each { |k, v| req[k] = v }
          config.default_headers.each { |k, v| req[k] = v }
          req['x-k9o-project-slug'] = config.project_slug if config.project_slug
          req['x-k9o-org-slug'] = config.org_slug if config.org_slug
          req['authorization'] = "Bearer #{config.api_key}" if config.api_key
          if body
            req['content-type'] = 'application/json'
            req.body = JSON.dump(body)
          end

          begin
            http.request(req) do |response|
              InsecureHttp.refuse_answer_from_elsewhere!(response, uri)
              status = response.code.to_i
              if status < 200 || status >= 300
                error_body = +''
                response.read_body { |c| error_body << c }
                again = Region.follow_refusal(config, status, error_body, method: method, url: url, path: path,
                                              headers: req.to_hash, turn: region_turn, request_body: req.body)
                next if again

                parsed = begin
                  JSON.parse(error_body)
                rescue JSON::ParserError
                  nil
                end
                if parsed.is_a?(Hash) && parsed['code'].is_a?(String) && parsed['message'].is_a?(String)
                  raise KError.from_wire(parsed, status, retry_after_header: header_of(response, 'retry-after'),
                                             request_id_header: header_of(response, 'x-k9o-request-id'))
                end

                raise KError.new(
                  code: 'K9O_INTERNAL_ERROR',
                  message: "Upstream returned #{status} opening stream",
                  context: { url: logged_url(url), status: status },
                  status: status,
                  request_id: KError.request_id_from_header(header_of(response, 'x-k9o-request-id'))
                )
              end

              buffer = +''
              data_lines = []
              event_name = nil
              event_id = nil
              retry_ms = nil
              done = false
              request_id = KError.request_id_from_header(header_of(response, 'x-k9o-request-id'))
              flush = lambda do
                if raw
                  # Raw mode yields every frame as { event:, id:, data:, retry: } (comment lines are dropped).
                  had = !data_lines.empty? || event_name || event_id || retry_ms
                  frame = { event: event_name, id: event_id, data: data_lines.empty? ? nil : data_lines.join("\n"), retry: retry_ms }
                  data_lines = []
                  event_name = event_id = retry_ms = nil
                  yielder << frame if had
                  next true
                end
                raise stream_error(data_lines.join("\n"), request_id) if complete && event_name == 'error'

                event_name = nil
                return true if data_lines.empty?

                payload = data_lines.join("\n")
                data_lines = []
                if payload == '[DONE]'
                  done = true
                  return false
                end

                begin
                  yielder << JSON.parse(payload)
                rescue JSON::ParserError => e
                  raise KError.new(code: 'K9O_INTERNAL_ERROR', message: "failed to decode stream chunk: #{e.message}")
                end
                true
              end

              response.read_body do |chunk|
                buffer << chunk
                while (idx = buffer.index("\n"))
                  line = buffer.slice!(0..idx).chomp
                  if line.empty?
                    break unless flush.call
                  elsif line.start_with?(':')
                    next
                  elsif line.start_with?('data:')
                    rest = line[5..]
                    rest = rest[1..] if rest.start_with?(' ')
                    data_lines << rest
                  elsif (raw || complete) && line.start_with?('event:', 'id:', 'retry:')
                    field, rest = line.split(':', 2)
                    rest = rest[1..] if rest.start_with?(' ')
                    case field
                    when 'event' then event_name = rest
                    when 'id' then event_id = rest
                    else retry_ms = Integer(rest, exception: false)
                    end
                  end
                end
              end
              if !complete
                flush.call
              elsif event_name == 'error'
                raise stream_error(data_lines.join("\n"), request_id)
              elsif !done && data_lines != ['[DONE]']
                # An event without its blank line may be cut short: only the end marker is read from it.
                raise KError.new(code: 'K9O_UPSTREAM_UNAVAILABLE', message: 'The stream ended before the reply was complete',
                                 context: {}, recommendation: 'Discard the text received so far and call again.',
                                 request_id: request_id)
              end
            end
          rescue KError
            raise
          rescue StandardError => e
            raise KError.new(
              code: 'K9O_UPSTREAM_UNAVAILABLE',
              message: "Network error reaching #{logged_url(url)}: #{cause_text(e.message)}",
              context: { url: logged_url(url) },
              recommendation: 'Check connectivity to the gateway; retry with backoff if transient.'
            )
          end
          break unless again

          url = again
        end
      end
    end
  end
end
