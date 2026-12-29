# frozen_string_literal: true

require 'securerandom'

module K9o
  # A run, as the platform reports it. A call to an extension that outlasts the request goes on as one.
  class ExtensionRun
    # +run_id+; +state+ ("queued", "running", "finished", "failed" or "cancelled"); +http_status+, the status the extension
    # answered with (nil until it is "finished"); +result_stored+, whether the platform kept the answer (false for a project
    # whose keys are its own: BYOK, HYOK); +reason+, why the run is "failed" (one of the platform's own reasons);
    # +function_code+ and +function_message+, which the extension's function gave when it failed; +writes+, how much the run
    # has written so far, as the platform counted it; +extension_progress+, what the extension says about its progress;
    # +created_at+ and +ended_at+ (ISO 8601, nil when not known). +function_code+, +function_message+ and
    # +extension_progress+ are written by the extension, not the platform: show them as such, as plain text.
    attr_reader :run_id, :state, :http_status, :result_stored, :reason, :function_code, :function_message, :writes,
                :extension_progress, :created_at, :ended_at

    def initialize(run_id, wire)
      text = ->(key) { wire[key].is_a?(String) ? wire[key].dup.freeze : nil }
      result = wire['result'].is_a?(Hash) ? wire['result'] : {}
      @run_id = run_id.dup.freeze
      @state = wire['state'].dup.freeze
      @http_status = result['http_status'].is_a?(Integer) ? result['http_status'] : nil
      @result_stored = result['body'].is_a?(String)
      @reason = text.call('reason')
      @function_code = text.call('function_code')
      @function_message = text.call('function_message')
      @writes = wire['writes'].is_a?(Hash) ? wire['writes'].dup.freeze : nil
      @extension_progress = text.call('progress')
      @created_at = text.call('created_at')
      @ended_at = text.call('ended_at')
      freeze
    end
  end

  # Calls to an extension that outlast the request.
  #
  # The platform holds a request to an extension open for a limited time. Past it, the extension is not stopped: the call
  # goes on as a run, and the platform answers 202 with the run's id in its own K9O-Run header, which it removes from every
  # extension's answer. A 202 without that header is the extension's own answer and is returned as it is.
  #
  # A method waits for the run and then behaves as if the answer had come at once: it returns the extension's body, or
  # raises the error the extension answered with. The status is read from this client's own base URL, at a path built from
  # the run id; no address in an answer is ever followed, because the request carries the client's credential.
  module ExtensionRuns
    # How one handle's calls behave: <tt>client.extensions.get(slug, ...)</tt>. +max_wait_sec+ and +on_update+ are also
    # taken by <tt>runs.wait</tt>.
    Options = Struct.new(:max_wait_sec, :run_after_sec, :on_update, :idempotency_key)

    STATES = %w[queued running finished failed cancelled].freeze
    # The most time between two reads of a run's status, and the time when the platform names none.
    MAX_DELAY_SEC = 10.0
    FIRST_DELAY_SEC = 2.0
    # The least, whatever the platform names: a wait of 0 must not turn into a tight loop.
    MIN_DELAY_SEC = 0.2
    DEFAULT_MAX_WAIT_SEC = 16 * 60
    # The request header a call's key goes in.
    IDEMPOTENCY_HEADER = 'x-k9o-idempotency-key'
    # A key as a header value: printable, no space, no longer than the platform keeps.
    KEY = /\A[!-~]{1,255}\z/.freeze

    # An answer a finished run kept, read by the same code as a direct answer.
    class Answer
      attr_reader :code, :body

      def initialize(status, content_type, body)
        @code = status.to_s
        @body = body
        @content_type = content_type
      end

      def [](name)
        name.to_s.downcase == 'content-type' ? @content_type : nil
      end
    end

    Read = Struct.new(:run, :answer)

    module_function

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def pause(seconds)
      sleep(seconds)
    end

    def invalid(field, message, context = {})
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: message, context: { 'field' => field }.merge(context))
    end

    # The key for one call: the caller's, or a fresh random one.
    def idempotency_key(given)
      return SecureRandom.hex(16) if given.nil?
      unless given.is_a?(String) && KEY.match?(given.b)
        raise invalid('idempotencyKey', 'idempotency_key must be 1 to 255 printable characters with no space')
      end

      given
    end

    # The headers of one call: its key when it may write, and how long the platform should wait.
    def call_headers(key, run_after_sec)
      headers = {}
      headers[IDEMPOTENCY_HEADER] = key unless key.nil?
      return headers if run_after_sec.nil?
      unless run_after_sec.is_a?(Integer) && run_after_sec.between?(1, 30)
        raise invalid('runAfterSec', 'run_after_sec must be a whole number of seconds from 1 to 30')
      end

      headers.merge('prefer' => "wait=#{run_after_sec}")
    end

    # When the answer to a call was lost, its error carries the call's key: sent again with it, the call does not run twice.
    def keyed(key)
      yield
    rescue KError => e
      raise unless key && e.code == 'K9O_UPSTREAM_UNAVAILABLE' && e.status.nil?

      raise e.with_context('idempotencyKey' => key), cause: e.cause
    end

    def path(project, slug, run_id)
      UrlGrammar.project_path(project, "extensions/#{slug}/runs/#{run_id}")
    end

    def unreadable(message, run_id)
      KError.new(code: 'K9O_INTERNAL_ERROR', message: message, context: { 'runId' => run_id })
    end

    def read_run(run_id, data)
      unless data.is_a?(Hash) && STATES.include?(data['state']) && (!data.key?('run_id') || data['run_id'] == run_id)
        raise unreadable('The status of the run is not one this version can read', run_id)
      end

      run = ExtensionRun.new(run_id, data)
      return Read.new(run, nil) unless run.state == 'finished'
      unless run.http_status && run.http_status.between?(200, 599)
        raise unreadable('The run finished with no status this version can read', run_id)
      end
      return Read.new(run, nil) unless run.result_stored

      result = data['result']
      begin
        body = result['body'].unpack1('m0')
      rescue ArgumentError
        raise unreadable('The answer the run finished with is not base64', run_id), cause: nil
      end
      body = ''.b if [204, 205, 304].include?(run.http_status)
      type = result['content_type'].is_a?(String) ? result['content_type'] : nil
      Read.new(run, Answer.new(run.http_status, type, body))
    end

    def read_status(config, run_id, path, method: 'GET', body: nil)
      answer = HttpTransport.request_once(config: config, method: method, path: path, body: body, refuse_redirects: true)
      read_run(run_id, answer.data)
    end

    def may_pass?(error)
      [429, 502, 503, 504].include?(error.status) || (error.status.nil? && error.code == 'K9O_UPSTREAM_UNAVAILABLE')
    end

    # Waits for a run to end. Returns what it ended with: the run, and the answer unless the platform kept none.
    def wait(config, slug, run_id, path, retry_after_sec:, read_now:, max_wait_sec:, on_update:)
      limit = max_wait_sec.nil? ? DEFAULT_MAX_WAIT_SEC : max_wait_sec
      unless limit.is_a?(Numeric) && !limit.is_a?(Complex) && limit >= 0
        raise invalid('maxWaitSec', 'max_wait_sec must be a number of seconds, 0 or more', 'runId' => run_id)
      end

      deadline = now + limit
      step = FIRST_DELAY_SEC
      asked = retry_after_sec
      at_once = read_now
      final = false
      last_error = nil
      loop do
        left = deadline - now
        raise pending(slug, run_id, last_error) if !at_once && (final || left <= 0)

        delay = 0
        unless at_once
          wanted = [MIN_DELAY_SEC, asked || step].max
          delay = [left, wanted].min
          # The last read is at the end of the wait, not one delay before it.
          final = wanted >= left
        end
        pause(delay)
        at_once = false
        step = [step * 1.5, MAX_DELAY_SEC].min
        asked = nil
        begin
          read = read_status(config, run_id, path)
        rescue KError => e
          unless may_pass?(e)
            raise e if e.context.key?('runId')

            raise e.with_context('runId' => run_id), cause: e.cause
          end

          asked = e.retry_after_sec
          last_error = e.code
          next
        end
        last_error = nil
        on_update&.call(read.run)
        return read if ended?(read)
      end
    end

    def pending(slug, run_id, last_error)
      context = { 'runId' => run_id, 'slug' => slug }
      context['lastError'] = last_error if last_error
      KError.new(code: 'K9O_EXTENSION_RUN_PENDING', message: 'The call is still running', context: context,
                 recommendation: "Wait for it with extensions.runs.wait(\"#{slug}\", \"#{run_id}\"). " \
                                 'Calling the method again would start another run.')
    end

    # True when the run has ended with an answer, or with none kept. Raises when it ended badly.
    def ended?(read)
      run = read.run
      case run.state
      when 'queued', 'running' then return false
      when 'failed'
        raise KError.new(code: 'K9O_EXTENSION_RUN_FAILED', message: 'The extension did not finish the call',
                         context: { 'runId' => run.run_id, 'reason' => run.reason, 'functionCode' => run.function_code,
                                    'functionMessage' => run.function_message })
      when 'cancelled'
        raise KError.new(code: 'K9O_EXTENSION_RUN_CANCELLED', message: 'The call was cancelled', context: { 'runId' => run.run_id })
      end
      if read.answer.nil? && run.http_status >= 300
        raise KError.new(code: 'K9O_INTERNAL_ERROR',
                         message: "The extension answered #{run.http_status}; the platform keeps no copy of the answer for this project",
                         context: { 'runId' => run.run_id, 'status' => run.http_status }, status: run.http_status)
      end
      true
    end

    # Waits for the run a call became (+run+ is the PlatformRun of its 202).
    def follow(config, project, slug, run, options)
      options.on_update&.call(ExtensionRun.new(run.run_id, { 'state' => 'running' }))
      wait(config, slug, run.run_id, path(project, slug, run.run_id), retry_after_sec: run.retry_after_sec,
           read_now: false, max_wait_sec: options.max_wait_sec, on_update: options.on_update)
    end

    # The route method's value: a finished run is read by the same code as a direct answer.
    def route_value(read, url)
      read.answer ? HttpTransport.passthrough_answer(read.answer, url) : read.run
    end

    def function_value(read, url)
      return Envelope.new(data: read.run, meta: Meta.new) unless read.answer

      HttpTransport.envelope_answer(read.answer, url)
    end
  end

  # client.extensions.runs: a run by its extension's slug and its id.
  class ExtensionRunsNamespace
    def initialize(config)
      @config = config
    end

    # Never the configuration: it holds the credential.
    def inspect
      '#<K9o::ExtensionRunsNamespace>'
    end

    # The run's status now. Only the credential that made the call, or a project admin, may read it.
    def get(slug, run_id)
      path = where(slug, run_id)
      ExtensionRuns.read_status(@config, run_id, path).run
    end

    # Waits for the run, then returns what the method would have returned: the extension's body, or raises its error. For a
    # function's run that is the invoke envelope, as the parsed JSON. Returns the ExtensionRun when it finished and its
    # answer was not kept.
    def wait(slug, run_id, max_wait_sec: nil, on_update: nil)
      path = where(slug, run_id)
      read = ExtensionRuns.wait(@config, slug, run_id, path, retry_after_sec: nil, read_now: true,
                                max_wait_sec: max_wait_sec, on_update: on_update)
      ExtensionRuns.route_value(read, "#{@config.base_url.sub(%r{/\z}, '')}#{path}")
    end

    # Asks the platform to stop the run. What it has written stays written. Returns the run as it is after that.
    def cancel(slug, run_id)
      path = where(slug, run_id)
      ExtensionRuns.read_status(@config, run_id, "#{path}/cancel", method: 'POST', body: {}).run
    end

    private

    # The run's path, once the project, the slug and the run id are each safe to put in it.
    def where(slug, run_id)
      project = Extensions.project_slug!(@config)
      unless ExtensionTransport::SLUG.match?(project)
        raise ExtensionRuns.invalid('project_slug', "the client's project_slug must be lower-case letters, digits and hyphens")
      end
      unless slug.is_a?(String) && ExtensionTransport::SLUG.match?(slug.b)
        raise ExtensionRuns.invalid('slug', 'the extension slug must be lower-case letters, digits and hyphens')
      end
      unless run_id.is_a?(String) && HttpTransport::RUN_ID.match?(run_id.b)
        raise ExtensionRuns.invalid('runId', 'the run id must be the id a run was given')
      end

      ExtensionRuns.path(project, slug, run_id)
    end
  end
end
