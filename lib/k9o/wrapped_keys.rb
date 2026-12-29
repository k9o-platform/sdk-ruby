# frozen_string_literal: true

require 'digest'
require 'json'

module K9o
  # The wrapped-keys download: k9o.vault.wrapped_keys.* . Every key of the project that your own key protects, as the
  # platform stores it, in one file you keep.
  #
  #   download(step_up:, step_up_handoff:)  POST /@<slug>/vault/wrapped-keys/download   (no body; org admin or owner; step-up)
  #   status(download_id)                   GET  /@<slug>/vault/wrapped-keys/downloads/<id>   (no step-up)
  #   check(source)                         read a whole file, or a stream of its chunks, and say what it is
  #   compare(check, status)                set a checked file against the audit record of its download
  #
  # The file is NDJSON: a +header+ line, +item+ lines, an +end+ line. Each line, the +end+ line included, ends in one
  # "\n" and nothing follows. It is complete only when the +end+ line and its one newline are the last bytes. A download
  # that stops early has no +end+ line. The file carries no signature: +sha256+ on the +end+ line covers every byte
  # before it, and the platform's audit record holds the same digest. A checker says "complete" from the file alone;
  # +compare+ says "matches the audit record" only after comparing the digest with the status.
  #
  # A download is long: keep reading. The platform ends it if you stop reading for 60 seconds. +download+ sets no time
  # limit of its own; write each chunk to disk as it arrives and give the same chunk to a WrappedKeysFileChecker.
  module WrappedKeysFormat
    FORMAT = 'k9o.wrapped-keys-download'
    VERSION = 1
    # The longest line the checker reads. A longer one is not this format.
    MAX_LINE_BYTES = 1 << 20
    KNOWN_END_REASONS = %w[reader_too_slow disconnected gateway_shutdown subject_erased project_discharged idle_limit time_limit failed
                            interrupted].freeze
  end

  # The verdict on a file. +state+ is "complete", "incomplete" or "invalid".
  #   complete:   the +end+ line and its one newline are the last bytes, and the item count and digest on it match.
  #   incomplete: the download stopped or was cut off; keep what you have and start a new download.
  #   invalid:    the bytes are not this format or contradict themselves.
  # +reason+ is nil for a complete file, else one of empty_file, no_header, missing_end, end_without_newline,
  # wrong_format, unknown_version, unknown_line, bad_json, line_too_long, header_repeated, bytes_after_end,
  # item_count_mismatch, digest_mismatch, bad_end_line. +computed_sha256+ is the SHA-256 (lowercase hex) of every byte
  # before the +end+ line, worked out here (nil when no +end+ line was read); +stated_sha256+ is the one the +end+ line
  # gives. +no_keys+ is true when the file is complete and holds no items.
  WrappedKeysFileCheck = Struct.new(:state, :reason, :message, :download_id, :item_count, :no_keys, :computed_sha256,
                                    :stated_sha256, keyword_init: true) do
    def complete?
      state == 'complete'
    end
  end

  # Reads the download's bytes as they arrive, holding at most one line. +update+ each chunk exactly as received (after
  # the transport's own decompression); +finish+ once at the end of the stream.
  class WrappedKeysFileChecker
    NEWLINE = "\n".b.freeze

    def initialize
      @hash = Digest::SHA256.new
      @line = []
      @line_bytes = 0
      @saw_header = false
      @after_end = false
      @end_newline = false
      @items = 0
      @total = 0
      @download_id = nil
      @computed = nil
      @stated = nil
      @stated_count = nil
      @bad = nil
    end

    def update(chunk)
      data = chunk.to_s.b
      @total += data.bytesize
      pos = 0
      while (nl = data.index(NEWLINE, pos))
        push(data.byteslice(pos, nl - pos))
        end_line(true)
        pos = nl + 1
      end
      push(data.byteslice(pos, data.bytesize - pos)) if pos < data.bytesize
      self
    end

    # The verdict at the end of the stream. Call once.
    def finish
      # A last line that never got its newline is read now.
      end_line(false) if @bad.nil? && !@after_end && @line_bytes.positive?
      return make('invalid', @bad[0], @bad[1]) if @bad
      return make('incomplete', 'empty_file', 'The file is empty: the download did not start or was cut off. Start a new download.') if @total.zero?
      return make('incomplete', 'no_header', 'The file has no header line: the download was cut off. Start a new download.') unless @saw_header
      return make('incomplete', 'missing_end', 'The file has no end line: the download stopped early. Keep what you have and start a new download.') unless @after_end
      return make('incomplete', 'end_without_newline', 'The end line has no newline after it: the download was cut off. Start a new download.') unless @end_newline
      return make('invalid', 'bad_end_line', 'The end line has no item count or digest.') if @stated_count.nil? || @stated.nil?
      return make('invalid', 'item_count_mismatch', "The end line says #{@stated_count} items and the file holds #{@items}.") if @stated_count != @items
      return make('invalid', 'digest_mismatch', 'The digest on the end line does not match the bytes before it.') if @stated != @computed
      return make('complete', nil, 'This project has no keys under your own key.', no_keys: true) if @items.zero?

      make('complete', nil, "Complete: #{@items} wrapped keys, and the end line is the last line. The file is not signed; compare its digest with the status to check it against the audit record.")
    end

    private

    def make(state, reason, message, no_keys: false)
      WrappedKeysFileCheck.new(state: state, reason: reason, message: message, download_id: @download_id,
                               item_count: @items, no_keys: no_keys, computed_sha256: @computed, stated_sha256: @stated)
    end

    def push(part)
      return if @bad || part.nil? || part.empty?

      if @after_end
        fail_with('bytes_after_end', 'There are bytes after the end line.')
        return
      end
      @line_bytes += part.bytesize
      if @line_bytes > WrappedKeysFormat::MAX_LINE_BYTES
        fail_with('line_too_long', 'A line is longer than this format allows.')
        return
      end
      @line << part
    end

    def fail_with(reason, message)
      @bad ||= [reason, message]
    end

    def reset
      @line = []
      @line_bytes = 0
    end

    def end_line(had_newline)
      if @bad
        reset
        return
      end
      if @after_end
        # The newline that ends the end line is the last byte; any further byte, a second newline included, is invalid.
        if @end_newline
          fail_with('bytes_after_end', 'There are bytes after the end line.')
        else
          @end_newline = true
        end
        reset
        return
      end
      bytes = @line.join.b
      reset
      if bytes.empty?
        # An empty line is skipped when reading, but the digest covers it.
        @hash.update(NEWLINE) if had_newline
        return
      end
      parsed = parse(bytes)
      if parsed == :bad_json
        # The last line, cut off before its newline, is a download that stopped; any other line that is not JSON is not this format.
        fail_with('bad_json', 'A line is not JSON.') if had_newline
        return
      end
      unless parsed.is_a?(Hash)
        fail_with('bad_json', 'A line is not a JSON object.')
        return
      end
      kind = parsed['line']
      if !@saw_header
        return fail_with('no_header', 'The file does not start with a header line.') unless kind == 'header'
        return fail_with('wrong_format', 'This is not a wrapped-keys download.') unless parsed['format'] == WrappedKeysFormat::FORMAT

        unless parsed['version'] == WrappedKeysFormat::VERSION && !parsed['version'].is_a?(Float)
          return fail_with('unknown_version', "This file is version #{parsed['version']}; this SDK reads version #{WrappedKeysFormat::VERSION}. Update the SDK.")
        end

        @saw_header = true
        @download_id = parsed['download_id'].is_a?(String) ? parsed['download_id'] : nil
      elsif kind == 'header'
        return fail_with('header_repeated', 'The file has a second header line.')
      elsif kind == 'item'
        @items += 1
      elsif kind == 'end'
        @computed = @hash.hexdigest
        @stated = parsed['sha256'].is_a?(String) ? parsed['sha256'] : nil
        @stated_count = parsed['item_count'].is_a?(Integer) ? parsed['item_count'] : nil
        @after_end = true
        @end_newline = had_newline
        return
      else
        name = kind.is_a?(String) ? kind : 'no name'
        return fail_with('unknown_line', "The file has a line this SDK does not know (#{name}). Update the SDK.")
      end
      # Not the end line: its bytes and its newline are covered by the digest.
      @hash.update(bytes)
      @hash.update(NEWLINE) if had_newline
    end

    def parse(bytes)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      return :bad_json unless text.valid_encoding?

      JSON.parse(text)
    rescue JSON::ParserError, EncodingError
      :bad_json
    end
  end

  # How a download stands, from the audit record. +state+ is "running", "generated" or "ended". +planned+ is a
  # WrappedKeysPlanned or nil; +ledger+ a WrappedKeysLedger or nil; +final+ is kept as sent. +ended_reason+ is
  # reader_too_slow, disconnected, gateway_shutdown, subject_erased, project_discharged, idle_limit, time_limit, failed
  # or interrupted; a value this SDK does not know is read as failed by +compare+. +bytes_delivered+ is nil or an
  # Integer: what the gateway said it sent when it ended the download. It is the gateway's claim, never proof that the
  # tenant has the bytes. +staged_rows_deleted_at+ is nil or the time the platform deleted the staged rows after the
  # last page. +gateway_report+ is nil or last_page_sent, disconnected, reader_too_slow or gateway_shutdown: a claim,
  # shown only through WrappedKeys.gateway_report_text; the file alone decides whether it is complete.
  WrappedKeysDownloadStatus = Struct.new(:download_id, :state, :requested_by, :started_at, :generated_at, :ended_at,
                                         :ended_reason, :bytes_delivered, :staged_rows_deleted_at, :gateway_report,
                                         :planned, :final, :sha256, :ledger,
                                         keyword_init: true)
  # +items+ is the count per key kind as sent (zk_wrapped, subject_field, blind_index, backup, vault_secret).
  WrappedKeysPlanned = Struct.new(:items, :excluded_for_erasure, :excluded_telemetry_day_keys, :excluded_platform_key,
                                  :excluded_protected_values, :excluded_bus_seeds,
                                  keyword_init: true)
  # Each of +started+ and +generated+ is nil or a Hash { 'event_type', 'sequence_number', 'hash' } as the ledger gave it.
  WrappedKeysLedger = Struct.new(:started, :generated, keyword_init: true)

  # +result+ is "matches_audit_record", "differs_from_audit_record", "not_generated_yet", "download_ended_early" or
  # "file_not_complete". +gateway_report+ is the gateway's claim in the words of WrappedKeys.gateway_report_text, or nil
  # when it reported nothing or something this SDK does not know; the file alone decides whether it is complete, and it
  # is never shown as delivered or downloaded. It never changes +result+.
  WrappedKeysCompare = Struct.new(:result, :message, :gateway_report, keyword_init: true)

  # What +download+ returns: the id from the +x-k9o-download-id+ header (nil if the gateway sent none) and the file's
  # bytes as a stream. Read the body to the end without long pauses; write each chunk to disk and give it to a
  # WrappedKeysFileChecker. +each+ yields the chunks (String, binary) once; +close+ stops the download early.
  class WrappedKeysDownload
    attr_reader :download_id, :body

    def initialize(download_id, body)
      @download_id = download_id
      @body = body
    end
  end

  # The body of a download: a one-pass stream of chunks. It reads from a background thread through a short queue, so
  # nothing but a few chunks is ever held, and a reader that stops reading stops the transfer.
  class WrappedKeysBody
    include Enumerable

    def initialize(queue, thread)
      @queue = queue
      @thread = thread
      @done = false
      @used = false
    end

    def each
      return enum_for(:each) unless block_given?
      raise K9o::KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: 'wrapped_keys.download: the body can be read once') if @used

      @used = true
      begin
        until @done
          kind, value = @queue.pop
          case kind
          when :chunk then yield value
          when :error
            @done = true
            raise value
          else @done = true
          end
        end
      ensure
        close
      end
    end

    def close
      @done = true
      @thread.kill if @thread.alive?
      self
    end
  end

  # client.vault.wrapped_keys
  class WrappedKeys
    HANDOFF_HEADER = 'x-k9o-step-up-handoff'
    HANDOFF_FORMAT = /\A[A-Za-z0-9_-]{16,512}\z/
    ID_FORMAT = /\A[A-Za-z0-9_-]{1,128}\z/
    READ_CHUNK = 65_536

    def initialize(config)
      @config = config
    end

    # Start a download and return a WrappedKeysDownload. Needs an org admin or owner of the project's organization, the
    # +key:export+ permission and a fresh step-up (401 K9O_STEP_UP_REQUIRED): pass +step_up:+ (the hook of Keys#rotate,
    # call(challenge, method, url); the request is sent once more with the proof) or +step_up_handoff:+ (a person's
    # browser-approved proof for the action key_export.zk_download, sent once in x-k9o-step-up-handoff). Not both.
    # Errors before the first byte are K9o::KError: 503 K9O_WRAPPED_KEYS_DOWNLOAD_BUSY and
    # K9O_WRAPPED_KEYS_PREPARE_TIMEOUT (wait the Retry-After), 409 K9O_WRAPPED_KEYS_CUSTODY_CHANGING,
    # K9O_WRAPPED_KEYS_STORE_INVALID, K9O_PROJECT_CREDENTIALS_RETIRED and K9O_PROJECT_ERASED, 410 K9O_PROJECT_ZEROIZED,
    # 503 K9O_AUDIT_LEDGER_WRITE_FAILED. Never retried by the SDK; no redirect is followed.
    def download(step_up: nil, step_up_handoff: nil)
      unless step_up.nil? || step_up.respond_to?(:call)
        raise ApprovalChecks.invalid('vault.wrapped_keys.download: step_up must respond to call(challenge, method, url)')
      end
      unless step_up_handoff.nil?
        raise ApprovalChecks.invalid('vault.wrapped_keys.download: step_up and step_up_handoff cannot be used together: a request proves in one way') if step_up
        unless step_up_handoff.is_a?(String) && HANDOFF_FORMAT.match?(step_up_handoff)
          raise ApprovalChecks.invalid('vault.wrapped_keys.download: step_up_handoff must be the proof string from the approved hand-off')
        end
      end

      path = project_path('vault/wrapped-keys/download')
      first = step_up_handoff ? { HANDOFF_HEADER => step_up_handoff } : {}
      begin
        open_stream(path, first)
      rescue KError => e
        raise unless step_up && e.code == 'K9O_STEP_UP_REQUIRED' && e.status == 401

        challenge = e.step_up
        raise unless challenge

        url = "#{Region.resolve_origin(@config).sub(%r{/\z}, '')}#{path}"
        header = Keys::StepUp.header(challenge, step_up.call(challenge, 'POST', url))
        # Exactly once: whatever this answers is final.
        open_stream(path, { Keys::STEP_UP_HEADER => header })
      end
    end

    # How a download stands: GET /@<slug>/vault/wrapped-keys/downloads/<id>. No step-up. 404
    # K9O_WRAPPED_KEYS_DOWNLOAD_NOT_FOUND. The envelope's +data+ is a WrappedKeysDownloadStatus; a field the gateway
    # leaves out reads as nil and a field this SDK does not know is ignored.
    def status(download_id)
      unless download_id.is_a?(String) && ID_FORMAT.match?(download_id)
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE',
                         message: 'vault.wrapped_keys.status: download_id must be the id the download gave',
                         context: { field: 'download_id' })
      end
      envelope = HttpTransport.request(config: @config, method: 'GET',
                                       path: project_path("vault/wrapped-keys/downloads/#{download_id}"))
      Envelope.new(data: self.class.status_from_wire(envelope.data), meta: envelope.meta)
    end

    # Check a whole file (a String of bytes), an IO, or anything that yields its chunks with +each+ (a download's
    # +body+, an Array, an Enumerator). To check while writing, use a WrappedKeysFileChecker.
    def check(source)
      self.class.check(source)
    end

    def compare(check, status)
      self.class.compare(check, status)
    end

    def self.check(source)
      checker = WrappedKeysFileChecker.new
      source = source.body if source.is_a?(WrappedKeysDownload)
      if source.is_a?(String)
        checker.update(source)
      elsif source.respond_to?(:read)
        while (chunk = source.read(READ_CHUNK))
          checker.update(chunk)
        end
      elsif source.respond_to?(:each)
        source.each { |chunk| checker.update(chunk) }
      else
        raise ApprovalChecks.invalid('vault.wrapped_keys.check: pass the file bytes, an IO, or an object that yields chunks')
      end
      checker.finish
    end

    GATEWAY_REPORT_TEXT = {
      'last_page_sent' => 'the gateway reported: last page sent',
      'disconnected' => 'the gateway reported: the connection was closed',
      'reader_too_slow' => 'the gateway reported: the connection was closed because no byte was taken for 60 seconds',
      'gateway_shutdown' => 'the gateway reported: the gateway was stopping'
    }.freeze

    # The one way the gateway's report is shown. It is a claim by the gateway and never says the file was delivered or
    # downloaded; nil for no report or one this SDK does not know.
    def self.gateway_report_text(status)
      report = status.gateway_report
      report.is_a?(String) ? GATEWAY_REPORT_TEXT[report] : nil
    end

    # Compare a checked file with the status of its download. Only a complete file can match.
    def self.compare(check, status)
      report = gateway_report_text(status)
      result = lambda do |r, m|
        WrappedKeysCompare.new(result: r, message: m, gateway_report: report)
      end
      unless check.state == 'complete'
        return result.call('file_not_complete', 'The file is not complete, so it is not compared with the audit record.')
      end
      if status.state == 'running'
        return result.call('not_generated_yet', 'The audit record does not show this download as generated yet; ask again in a few seconds.')
      end
      if status.state == 'ended'
        reason = WrappedKeysFormat::KNOWN_END_REASONS.include?(status.ended_reason) ? status.ended_reason : 'failed'
        return result.call('download_ended_early', "The audit record says this download ended early (#{reason}), but the file looks complete. Do not rely on this file; start a new download.")
      end
      if status.state == 'generated' && !status.sha256.nil? && status.sha256 == check.computed_sha256
        return result.call('matches_audit_record', "The file's digest matches the audit record of this download.")
      end

      result.call('differs_from_audit_record', "The file's digest differs from the audit record of this download. Do not rely on this file; start a new download.")
    end

    def self.status_from_wire(data)
      return data unless data.is_a?(Hash)

      planned = data['planned']
      ledger = data['ledger']
      WrappedKeysDownloadStatus.new(
        download_id: data['download_id'], state: data['state'], requested_by: data['requested_by'],
        started_at: data['started_at'], generated_at: data['generated_at'], ended_at: data['ended_at'],
        ended_reason: data['ended_reason'], bytes_delivered: data['bytes_delivered'],
        staged_rows_deleted_at: data['staged_rows_deleted_at'], gateway_report: data['gateway_report'],
        planned: planned.is_a?(Hash) ? planned_from_wire(planned) : nil,
        final: data['final'], sha256: data['sha256'],
        ledger: ledger.is_a?(Hash) ? WrappedKeysLedger.new(started: ledger_event(ledger['started']), generated: ledger_event(ledger['generated'])) : nil
      )
    end

    def self.planned_from_wire(planned)
      WrappedKeysPlanned.new(
        items: planned['items'].is_a?(Hash) ? planned['items'] : {},
        excluded_for_erasure: planned['excluded_for_erasure'],
        excluded_telemetry_day_keys: planned['excluded_telemetry_day_keys'],
        excluded_platform_key: planned['excluded_platform_key'],
        excluded_protected_values: planned['excluded_protected_values'],
        excluded_bus_seeds: planned['excluded_bus_seeds']
      )
    end

    def self.ledger_event(event)
      return nil unless event.is_a?(Hash)

      event.slice('event_type', 'sequence_number', 'hash')
    end

    private

    def project_path(suffix)
      UrlGrammar.project_path(Studio.require_project_slug(@config, 'vault'), suffix)
    end

    # Send the POST once. A background thread holds the response open and passes chunks through a short queue; this
    # returns when the status and headers are in (a WrappedKeysDownload) or raises the gateway's error.
    def open_stream(path, extra_headers)
      url = Region.request_url(@config, path)
      uri = URI.parse(url)
      req = ::Net::HTTP::Post.new(uri.request_uri)
      req['accept'] = 'application/x-ndjson'
      @config.default_headers.each { |k, v| req[k] = v }
      req['x-k9o-project-slug'] = @config.project_slug if @config.project_slug
      extra_headers.each { |k, v| req[k] = v }
      req['x-k9o-org-slug'] = @config.org_slug if @config.org_slug
      req['authorization'] = "Bearer #{@config.api_key}" if @config.api_key

      queue = SizedQueue.new(8)
      http = @config.http_client || ::Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == 'https')
      # No read limit of the SDK's own: the platform ends a download whose reader stops for 60 seconds.
      http.read_timeout = nil
      thread = Thread.new { pump(http, req, uri, url, queue) }
      thread.report_on_exception = false
      kind, value = queue.pop
      if kind == :error
        thread.join
        raise value
      end
      WrappedKeysDownload.new(value, WrappedKeysBody.new(queue, thread))
    end

    def pump(http, req, uri, url, queue)
      handled = false
      handle = lambda do |response|
        handled = true
        InsecureHttp.refuse_answer_from_elsewhere!(response, uri)
        status = response.code.to_i
        raise_for_status(response, status, url) unless status >= 200 && status < 300
        queue << [:head, HttpTransport.header_of(response, 'x-k9o-download-id')]
        each_body(response) { |chunk| queue << [:chunk, chunk.b] unless chunk.empty? }
      end
      response = http.request(req) { |r| handle.call(r) }
      handle.call(response) unless handled
      queue << [:done]
    rescue KError => e
      queue << [:error, e]
    rescue StandardError => e
      queue << [:error, KError.new(code: 'K9O_UPSTREAM_UNAVAILABLE',
                                   message: "Network error reaching #{HttpTransport.logged_url(url)}: #{HttpTransport.cause_text(e.message)}",
                                   context: { url: HttpTransport.logged_url(url) },
                                   recommendation: 'Check connectivity to the gateway. The download is not retried by the SDK; start a new one.')]
    end

    def each_body(response, &block)
      if response.respond_to?(:read_body)
        response.read_body(&block)
      else
        body = response.body.to_s
        body.empty? ? nil : block.call(body)
      end
    end

    def raise_for_status(response, status, url)
      raw = +''
      each_body(response) { |c| raw << c }
      parsed = begin
        JSON.parse(raw)
      rescue JSON::ParserError
        nil
      end
      request_id = HttpTransport.header_of(response, 'x-k9o-request-id')
      if parsed.is_a?(Hash) && parsed['code'].is_a?(String) && parsed['message'].is_a?(String)
        raise KError.from_wire(parsed, status, retry_after_header: HttpTransport.header_of(response, 'retry-after'),
                                               request_id_header: request_id)
      end

      raise KError.new(code: 'K9O_INTERNAL_ERROR', message: "Upstream returned #{status} opening the download",
                       context: { url: HttpTransport.logged_url(url), status: status }, status: status,
                       request_id: KError.request_id_from_header(request_id))
    end
  end
end
