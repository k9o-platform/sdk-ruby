# frozen_string_literal: true

module K9o
  # client.auth_migrations: move end users from another auth vendor (Auth0, Clerk, Firebase, Supabase, Stytch) onto
  # the project, keeping their passwords (+hash_import+) or having them set new ones (+reset+).
  #
  #   create(password_handling:, credential_role:, ...)  POST /@<slug>/auth-migrations           (the migration extension's plugin token)
  #   get(run_id)                                         GET  /@<slug>/auth-migrations/<run_id>
  #   create_users(run_id, users)                         POST /@<slug>/auth-migrations/<run_id>/users   (the extension's plugin token)
  #   set_hash_parameters(run_id, params)                 PUT  /@<slug>/auth-migrations/<run_id>/hash-parameters
  #   upload_secrets(run_id, file, filename:, step_up:)   POST /@<slug>/auth-migrations/<run_id>/secrets (multipart +file+, fresh step-up)
  #   rollback(run_id, step_up: nil)                      POST /@<slug>/auth-migrations/<run_id>/rollback (fresh step-up; approval first)
  #   finalize(run_id)                                    POST /@<slug>/auth-migrations/<run_id>/finalize
  #   end_run(run_id)                                     POST /@<slug>/auth-migrations/<run_id>/end
  #
  # +data+ is the wire hash (snake_case keys, as the gateway sends it). Inputs take snake_case or camelCase keys, as
  # symbols or strings.
  #
  # Hash parameters and the vendor export are secrets: they travel only in a request body, never in a URL or query
  # string, and no error this class raises carries them. A request the SDK refuses before sending (a bad run id, an
  # out-of-range parameter, a signer key given in clear, a file name that is not .csv or .json, an empty file, one over
  # 50 MB, an unknown field) sends nothing; its K9O_INVALID_FIELD_VALUE error names the field and the reason (context
  # +field+ and +reason+), never the value. The part of an upload is always named export.csv or export.json: the local
  # file name never goes out.
  class AuthMigrations
    PASSWORD_HANDLING = %w[hash_import reset].freeze
    CREDENTIAL_ROLE = /\A[a-z0-9-]{1,64}\z/
    SIGNER_KEY_REF = %r{\Akibo://[A-Za-z0-9._/-]{1,200}\z}
    SALT_SEPARATOR = %r{\A[A-Za-z0-9+/=_-]*\z}
    MAX_USERS_PER_CALL = 1000
    MAX_UPLOAD_BYTES = 50 * 1024 * 1024
    USER_FIELDS = %w[sourceId source_id email].freeze
    HASH_FIELDS = {
      'signerKeyRef' => 'signer_key_ref', 'signer_key_ref' => 'signer_key_ref',
      'saltSeparator' => 'salt_separator', 'salt_separator' => 'salt_separator',
      'rounds' => 'rounds',
      'memCost' => 'mem_cost', 'mem_cost' => 'mem_cost'
    }.freeze

    def initialize(config)
      @config = config
    end

    # Register a migration run. +password_handling+ is "hash_import" or "reset"; +credential_role+ is the manifest
    # credential role bound to the source vendor's API credential (+a-z0-9-+, 1 to 64). +hash_expires_in_days+ and
    # +rollback_retention_days+ are 1 to 365 (gateway default 90). Errors: 400 K9O_INVALID_REQUEST_SHAPE, 401
    # K9O_UNAUTHENTICATED, 403 K9O_PROJECT_SCOPE_MISMATCH, 409 K9O_CREDENTIAL_ROLE_UNBOUND, 501 K9O_NOT_IMPLEMENTED, 502
    # K9O_UPSTREAM_UNAVAILABLE.
    def create(password_handling:, credential_role:, hash_expires_in_days: nil, rollback_retention_days: nil, **unknown)
      raise unknown_field('create', 'input', 'credential_role, password_handling, hash_expires_in_days and rollback_retention_days') unless unknown.empty?

      slug = slug!
      handling = password_handling.is_a?(Symbol) ? password_handling.to_s : password_handling
      unless PASSWORD_HANDLING.include?(handling)
        raise refuse('create', 'passwordHandling', 'invalid', 'password_handling must be hash_import or reset')
      end
      unless credential_role.is_a?(String) && CREDENTIAL_ROLE.match?(credential_role)
        raise refuse('create', 'credentialRole', 'invalid', 'credential_role must be 1 to 64 characters of a-z, 0-9 and -')
      end
      body = { 'password_handling' => handling, 'credential_role' => credential_role }
      unless hash_expires_in_days.nil?
        raise refuse('create', 'hashExpiresInDays', 'out_of_range', 'hash_expires_in_days must be a whole number from 1 to 365') unless int_in?(hash_expires_in_days, 1, 365)

        body['hash_expires_in_days'] = hash_expires_in_days
      end
      unless rollback_retention_days.nil?
        raise refuse('create', 'rollbackRetentionDays', 'out_of_range', 'rollback_retention_days must be a whole number from 1 to 365') unless int_in?(rollback_retention_days, 1, 365)

        body['rollback_retention_days'] = rollback_retention_days
      end
      HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.project_path(slug, 'auth-migrations'), body: body)
    end

    # One run. Errors: 401 K9O_UNAUTHENTICATED, 403 K9O_RBAC_DENY, 404 K9O_NOT_FOUND.
    def get(run_id)
      slug = slug!
      id = run_id!('get', run_id)
      HttpTransport.request(config: @config, method: 'GET', path: run_path(slug, id))
    end

    # Have the platform create the run's end users, 1 to 1000 per call. +users+ is an Array of { source_id:, email: }
    # (+source_id+ 1 to 256 characters, +email+ 3 to 254). +data+ is { "users" => [{ "source_id", "end_user_id",
    # "status" }] }; +status+ is "created", "already_created" or "email_exists". Errors: 400 K9O_INVALID_REQUEST_SHAPE,
    # 401 K9O_UNAUTHENTICATED, 403 K9O_EXTENSION_PERMISSION_DENIED, 404 K9O_NOT_FOUND, 409 K9O_STATE_CONFLICT.
    def create_users(run_id, users)
      slug = slug!
      id = run_id!('create_users', run_id)
      unless users.is_a?(Array) && !users.empty? && users.size <= MAX_USERS_PER_CALL
        raise refuse('create_users', 'users', 'count', "users must hold 1 to #{MAX_USERS_PER_CALL} entries")
      end

      rows = users.each_with_index.map do |u, i|
        raise refuse('create_users', "users[#{i}]", 'invalid', "users[#{i}] must be { source_id:, email: }") unless u.is_a?(Hash)

        unless u.keys.all? { |k| (k.is_a?(String) || k.is_a?(Symbol)) && USER_FIELDS.include?(k.to_s) } && u.keys.map(&:to_s).uniq.size == u.size
          raise unknown_field('create_users', "users[#{i}]", 'source_id and email')
        end

        source_id = pick(u, 'source_id', 'sourceId')
        email = pick(u, 'email')
        unless source_id.is_a?(String) && source_id.length.between?(1, 256)
          raise refuse('create_users', "users[#{i}].sourceId", 'invalid', "users[#{i}].source_id must be 1 to 256 characters")
        end
        unless email.is_a?(String) && email.length.between?(3, 254) && email.include?('@')
          raise refuse('create_users', "users[#{i}].email", 'invalid', "users[#{i}].email must be an address of 3 to 254 characters")
        end

        { 'source_id' => source_id, 'email' => email }
      end
      HttpTransport.request(config: @config, method: 'POST', path: run_path(slug, id, '/users'), body: { 'users' => rows })
    end

    # Enter Firebase's hash parameters (a project admin signed in as a person). +params+ is
    # { signer_key_ref:, salt_separator:, rounds:, mem_cost: }: the signer key's kibo:// reference (never the key),
    # base64 of at most 128 characters, 1 to 8, 1 to 14. The values are secret: they are sent in the body only and
    # never appear in an error. Errors: 400 K9O_INVALID_REQUEST_SHAPE, 401 K9O_UNAUTHENTICATED, 403 K9O_RBAC_DENY, 404
    # K9O_NOT_FOUND, 409 K9O_STATE_CONFLICT, 501 K9O_NOT_IMPLEMENTED.
    def set_hash_parameters(run_id, params)
      op = 'set_hash_parameters'
      slug = slug!
      id = run_id!(op, run_id)
      raise refuse(op, 'params', 'required', 'params must be a Hash') unless params.is_a?(Hash)

      canon = {}
      params.each_key do |k|
        name = k.is_a?(String) || k.is_a?(Symbol) ? HASH_FIELDS[k.to_s] : nil
        if name.nil? || canon.key?(name)
          # The field is not named: it could be a value.
          raise refuse(op, 'params', 'unknown_field', 'params holds a field that is not a hash parameter, or names one twice; only signer_key_ref, salt_separator, rounds and mem_cost are sent (the field is not named here, in case it is a value)')
        end
        canon[name] = params[k]
      end
      ref = canon['signer_key_ref']
      unless ref.is_a?(String) && SIGNER_KEY_REF.match?(ref)
        raise refuse(op, 'signerKeyRef', 'reference_required', "signer_key_ref must be the signer key's kibo:// reference, never the key itself")
      end
      salt = canon['salt_separator']
      unless salt.is_a?(String) && salt.length <= 128 && SALT_SEPARATOR.match?(salt)
        raise refuse(op, 'saltSeparator', 'invalid', 'salt_separator must be base64 of at most 128 characters')
      end
      raise refuse(op, 'rounds', 'out_of_range', 'rounds must be a whole number from 1 to 8') unless int_in?(canon['rounds'], 1, 8)
      raise refuse(op, 'memCost', 'out_of_range', 'mem_cost must be a whole number from 1 to 14') unless int_in?(canon['mem_cost'], 1, 14)

      body = { 'signer_key_ref' => ref, 'salt_separator' => salt, 'rounds' => canon['rounds'], 'mem_cost' => canon['mem_cost'] }
      HttpTransport.request(config: @config, method: 'PUT', path: run_path(slug, id, '/hash-parameters'), body: body)
    end

    # Upload the vendor's export (Clerk CSV, +firebase auth:export+ JSON, or Supabase +auth.users+ rows as JSON or
    # CSV), at most 50 MB, as multipart +file+. +file+ is a String (its bytes) or an IO. +filename:+ must end in .csv or
    # .json, which sets the type; only +export.csv+ or +export.json+ is sent. A project admin signed in as a person,
    # with a fresh step-up: pass +step_up:+ as for K9o::Keys#rotate (the hook gets the challenge, "POST" and the URL; the
    # challenge is asked for with the same request sent without the file, so the export goes out once, with the proof).
    # The file is never stored by the gateway and +data+ is counts only.
    # Errors: 400 K9O_INVALID_FIELD_VALUE (names a row and a reason, never a value), 401 K9O_UNAUTHENTICATED or
    # K9O_STEP_UP_REQUIRED, 403 K9O_RBAC_DENY, 404 K9O_NOT_FOUND, 409 K9O_STATE_CONFLICT, 413 K9O_REQUEST_BODY_TOO_LARGE,
    # 429 K9O_RATE_LIMITED.
    def upload_secrets(run_id, file, filename:, step_up: nil)
      op = 'upload_secrets'
      slug = slug!
      id = run_id!(op, run_id)
      ext = /\.(csv|json)\z/i.match(filename.is_a?(String) ? filename : '')&.[](1)&.downcase
      raise refuse(op, 'filename', 'extension', 'filename must end in .csv or .json; the gateway reads the export\'s type from it') if ext.nil?

      bytes = file.respond_to?(:read) && !file.is_a?(String) ? file.read : file
      raise refuse(op, 'file', 'invalid', 'file must be a String or an IO') unless bytes.is_a?(String)

      bytes = bytes.b
      raise refuse(op, 'file', 'empty', 'file is empty') if bytes.empty?
      raise refuse(op, 'file', 'too_large', 'file is over 50 MB') if bytes.bytesize > MAX_UPLOAD_BYTES

      content_type = ext == 'csv' ? 'text/csv' : 'application/json'
      parts = [{ name: 'file', value: bytes, filename: "export.#{ext}", content_type: content_type }]
      with_step_up(op, step_up, 'POST', slug, id, '/secrets', probe: true, multipart: parts)
    end

    # Roll the migration back to its source (a project admin signed in as a person, with a fresh step-up: +step_up:+ as
    # for #upload_secrets). The first call asks for approval and answers 202 +data+ { "status" => "pending_approval",
    # "approval_id", "action_type", "summary" }; once approved, the same call pushes the snapshot and answers { "status" =>
    # "pushed", "counts", "notice" }. Errors: 401 K9O_UNAUTHENTICATED or K9O_STEP_UP_REQUIRED, 403 K9O_RBAC_DENY, 404
    # K9O_NOT_FOUND, 409 K9O_STATE_CONFLICT, 501 K9O_NOT_IMPLEMENTED, 502 K9O_UPSTREAM_UNAVAILABLE.
    def rollback(run_id, step_up: nil)
      slug = slug!
      id = run_id!('rollback', run_id)
      with_step_up('rollback', step_up, 'POST', slug, id, '/rollback')
    end

    # Finalize: delete the rollback snapshot. Errors: 401 K9O_UNAUTHENTICATED, 403 K9O_RBAC_DENY, 404 K9O_NOT_FOUND, 409
    # K9O_STATE_CONFLICT (already closed), 502 K9O_UPSTREAM_UNAVAILABLE.
    def finalize(run_id)
      slug = slug!
      id = run_id!('finalize', run_id)
      HttpTransport.request(config: @config, method: 'POST', path: run_path(slug, id, '/finalize'))
    end

    # End the migration: unused hashes, the snapshot and the signer key go. (Named +end_run+ because +end+ is a Ruby
    # keyword.) Errors: 401 K9O_UNAUTHENTICATED, 403 K9O_RBAC_DENY, 404 K9O_NOT_FOUND, 502 K9O_UPSTREAM_UNAVAILABLE.
    def end_run(run_id)
      slug = slug!
      id = run_id!('end', run_id)
      HttpTransport.request(config: @config, method: 'POST', path: run_path(slug, id, '/end'))
    end

    private

    # The SDK's own refusal: the field and the reason only, never the value.
    def refuse(op, field, reason, message)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "auth_migrations.#{op}: #{message}",
                 context: { 'field' => field, 'reason' => reason })
    end

    # An unknown field is refused before anything is sent. The field is not named: it could be a value.
    def unknown_field(op, where, known)
      refuse(op, where, 'unknown_field', "#{where} holds a field that is not accepted, or names one twice; only #{known} are sent (the field is not named here, in case it is a value)")
    end

    def slug!
      Studio.require_project_slug(@config, 'auth_migrations')
    end

    def run_id!(op, run_id)
      unless run_id.is_a?(String) && !run_id.empty? && run_id.length <= 128
        raise refuse(op, 'runId', 'required', 'run_id must be a non-empty string (amr_...)')
      end
      # A URL parser or HTTP client collapses "." and ".." (also as %2e) out of the path, which would reach a different
      # route with the vendor export. The value is never echoed.
      raise refuse(op, 'runId', 'dot_segment', 'runId must not be a dot segment') if Extensions.dot_segment?(run_id)

      ApprovalChecks.id_segment(run_id, 'run')
    end

    def int_in?(value, min, max)
      value.is_a?(Integer) && value >= min && value <= max
    end

    def pick(hash, *names)
      names.each do |n|
        return hash[n] if hash.key?(n)
        return hash[n.to_sym] if hash.key?(n.to_sym)
      end
      nil
    end

    def run_path(slug, encoded_id, tail = '')
      UrlGrammar.project_path(slug, "auth-migrations/#{encoded_id}#{tail}")
    end

    # Send; on 401 K9O_STEP_UP_REQUIRED with a hook, answer the challenge and send the same request once more.
    # With +probe: true+ (a request that carries a body) and a hook, the challenge is asked for first with the same
    # request sent WITHOUT its body, because the gateway checks step-up before it reads the body; the real request then
    # goes out exactly once (with the proof when the probe answered a challenge, without otherwise), and never when the
    # probe answered that no step-up would do.
    def with_step_up(op, step_up, method, slug, id, tail, probe: false, **req)
      unless step_up.nil? || step_up.respond_to?(:call)
        raise ApprovalChecks.invalid("auth_migrations.#{op}: step_up must respond to call(challenge, method, url)")
      end

      path = run_path(slug, id, tail)
      if probe && step_up
        challenge = begin
          HttpTransport.request(config: @config, method: method, path: path)
          nil
        rescue KError => e
          raise if Keys::StepUp.unsatisfiable?(e.code, e.context)

          e.code == 'K9O_STEP_UP_REQUIRED' && e.status == 401 ? e.step_up : nil
        end
        return HttpTransport.request(config: @config, method: method, path: path, **req) unless challenge

        return HttpTransport.request(config: @config, method: method, path: path,
                                     headers: { Keys::STEP_UP_HEADER => step_up_header(op, step_up, challenge, method, path) }, **req)
      end

      begin
        HttpTransport.request(config: @config, method: method, path: path, **req)
      rescue KError => e
        raise unless step_up && e.code == 'K9O_STEP_UP_REQUIRED' && e.status == 401

        challenge = e.step_up
        raise unless challenge

        HttpTransport.request(config: @config, method: method, path: path,
                              headers: { Keys::STEP_UP_HEADER => step_up_header(op, step_up, challenge, method, path) }, **req)
      end
    end

    def step_up_header(op, step_up, challenge, method, path)
      url = "#{Region.resolve_origin(@config).sub(%r{/\z}, '')}#{path}"
      answer = step_up.call(challenge, method, url)
      Keys::StepUp.header(challenge, answer)
    rescue KError => bad
      # The refusal names the operation; it never carries the proof.
      raise KError.new(code: bad.code, message: "auth_migrations.#{op}: #{bad.message}", context: { 'field' => 'step_up', 'reason' => 'proof' })
    end
  end
end
