# frozen_string_literal: true

require_relative 'kerror'
require_relative 'native_load'

module K9o
  # Zero-Knowledge BYOK/HYOK vault crypto — +K9o::Kibo.encrypt+ / +.decrypt+.
  #
  # Thin wrapper over the bound core (+kibo-kms-rest-ffi+) via uniffi.
  # ZERO crypto here: every wrap/unwrap, envelope framing, posture-floor
  # enforcement, and KMS round-trip lives in the audited Rust core.
  #
  # Ruby has no async runtime, so this calls the SYNC +zk_encrypt_blocking+ /
  # +zk_decrypt_blocking+ exports — which drive the SAME canonical async op to
  # completion on a process-wide tokio runtime inside the core (crypto-identical
  # to the async exports the async-native languages use).
  #
  # The generated uniffi binding + native lib (+lib/k9o/_ffi/+) are build
  # artifacts (added per platform at build time; gitignored). On a platform/Ruby without
  # the lib, +require+ still succeeds and +encrypt+/+decrypt+ raise a clear
  # +K9o::KError+ — so loading +k9o+ never breaks for the rest of the SDK.
  module Kibo
    # What a core lists in +core_capabilities+ when it binds +project_id+. The one place this name is written.
    ZK_PROJECT_ID_CAPABILITY = 'zk_project_id'
    # The code of the refusal of a core that does not.
    PROJECT_BINDING_UNSUPPORTED = 'K9O_CRYPTO_PROJECT_BINDING_UNSUPPORTED'
    private_constant :ZK_PROJECT_ID_CAPABILITY, :PROJECT_BINDING_UNSUPPORTED

    # Attempt to load the native binding; never raises at require time.
    NATIVE_AVAILABLE =
      begin
        require_relative '_ffi/kibo_kms_rest_ffi'
        true
      rescue LoadError => e
        NATIVE_LOAD_ERROR = e.message
        false
      end
    NATIVE_LOAD_ERROR = nil if NATIVE_AVAILABLE
    private_constant :NATIVE_LOAD_ERROR

    # Re-export the binding's input/output + enum types for ergonomic use
    # (+K9o::Kibo::EncryptInput+, +K9o::Kibo::FfiPosture::BYOK+, …).
    if NATIVE_AVAILABLE
      EncryptInput          = KiboKmsRestFfi::EncryptInput
      DecryptInput          = KiboKmsRestFfi::DecryptInput
      EncryptOutput         = KiboKmsRestFfi::EncryptOutput
      DecryptOutput         = KiboKmsRestFfi::DecryptOutput
      FfiCredential         = KiboKmsRestFfi::FfiCredential
      FfiKeyRef             = KiboKmsRestFfi::FfiKeyRef
      FfiProviderConfig     = KiboKmsRestFfi::FfiProviderConfig
      FfiKvPair             = KiboKmsRestFfi::FfiKvPair
      FfiPosturePolicy      = KiboKmsRestFfi::FfiPosturePolicy
      FfiAllowedOracleModes = KiboKmsRestFfi::FfiAllowedOracleModes
      FfiPosture            = KiboKmsRestFfi::FfiPosture
      FfiStrategy           = KiboKmsRestFfi::FfiStrategy
      FfiOracleMode         = KiboKmsRestFfi::FfiOracleMode
      FfiAttestationTier    = KiboKmsRestFfi::FfiAttestationTier
      FfiMinPosture         = KiboKmsRestFfi::FfiMinPosture
      KmsProvider           = KiboKmsRestFfi::KmsProvider

      # uniffi-ruby's error variants are +< StandardError+ namespaced under the
      # +ZkFfiUniffiError+ module but do NOT +include+ it, so +rescue+-ing the
      # module misses them — rescue the concrete variant classes instead.
      FFI_ERRORS = [
        KiboKmsRestFfi::ZkFfiUniffiError::Platform,
        KiboKmsRestFfi::ZkFfiUniffiError::UpstreamKms,
        KiboKmsRestFfi::ZkFfiUniffiError::PostureViolation
      ].freeze
    end

    # Encrypt +input.plaintext+ via the customer KMS, client-side. Returns the
    # opaque ZKFE envelope (+EncryptOutput+). Raises +K9o::KError+ on failure.
    #
    # +input.project_id+ must be the id of the project your client uses. It is bound into the envelope. The core refuses
    # an +encryption_context+ key that starts with +kibo:+. For application data, K9o::KiboClientCore is the normal route.
    def self.encrypt(input)
      ensure_native!
      core = bound_core(input)
      begin
        core.zk_encrypt_blocking(input)
      rescue *FFI_ERRORS => e
        raise to_kerror(e)
      end
    end

    # Decrypt a ZKFE +input.envelope+. +strategy+, +attestation_tier+, and
    # +encryption_context+ MUST match the encrypt-time values (AAD-bound).
    # +project_id+ is bound the same way: take it from your own configuration; an envelope sealed for another project does
    # not open.
    def self.decrypt(input)
      ensure_native!
      core = bound_core(input)
      begin
        core.zk_decrypt_blocking(input)
      rescue *FFI_ERRORS => e
        raise to_kerror(e)
      end
    end

    # Guard: raise a clear KError if the native lib is absent (evaluated BEFORE
    # any reference to the +KiboKmsRestFfi+ namespace, which may be undefined).
    def self.ensure_native!
      return if NATIVE_AVAILABLE

      raise K9o::KError.new(
        code: 'KIBO_NATIVE_UNAVAILABLE',
        message: NativeLoad.message('kibo ZK native library', NATIVE_LOAD_ERROR),
        recommendation: NativeLoad.recommendation(NATIVE_LOAD_ERROR)
      )
    end
    private_class_method :ensure_native!

    # The core, once +input+ names a project and the core is known to bind it. An older core seals without the project, so
    # it is refused before +zk_encrypt_blocking+ or +zk_decrypt_blocking+ is called. The format of the id is the core's rule.
    def self.bound_core(input)
      unless input.respond_to?(:project_id)
        raise core_too_old('the input has no project_id: the installed Kibo binding is older than the project binding')
      end
      unless input.project_id.is_a?(String) && !input.project_id.empty?
        raise K9o::KError.new(code: 'K9O_INVALID_FIELD_VALUE',
                              message: 'project_id is required: a non-empty string, the id of the project this client uses',
                              context: { 'field' => 'project_id' })
      end

      core = KiboKmsRestFfi
      # Held as the core itself, so a core put in its place is checked too.
      unless @project_bound_core.equal?(core)
        unless core.respond_to?(:core_capabilities) && Array(core.core_capabilities).include?(ZK_PROJECT_ID_CAPABILITY)
          raise core_too_old('the Kibo core does not declare that it binds project_id')
        end

        @project_bound_core = core
      end
      core
    end
    private_class_method :bound_core

    def self.core_too_old(message)
      K9o::KError.new(code: PROJECT_BINDING_UNSUPPORTED, message: "#{message}; nothing was sent",
                      recommendation: 'Use a build of the Kibo binding that ships zk-bundle-v2.18.0 or later.')
    end
    private_class_method :core_too_old

    # Map the bound core's uniffi error -> +K9o::KError+, codes passed through.
    def self.to_kerror(e)
      case e
      when KiboKmsRestFfi::ZkFfiUniffiError::PostureViolation
        K9o::KError.new(
          code: e.code, message: e.detail,
          context: { dimension: e.dimension, requested: e.requested, declared: e.declared }
        )
      when KiboKmsRestFfi::ZkFfiUniffiError::Platform
        K9o::KError.new(code: e.code, message: e.detail)
      when KiboKmsRestFfi::ZkFfiUniffiError::UpstreamKms
        # Customer's own KMS failed — no K9O_* code (outside the platform error namespace).
        K9o::KError.new(code: 'UPSTREAM_KMS_ERROR', message: e.detail)
      else
        K9o::KError.new(code: 'KIBO_FFI_ERROR', message: e.message)
      end
    end
    private_class_method :to_kerror
  end
end
