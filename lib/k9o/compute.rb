# frozen_string_literal: true

module K9o
  # Compute namespace (Compute LLMs registry).
  # k9o.compute.llms.*
  class Compute
    # Inference parameters the gateway reads (top-level body fields next to +prompt+). The camelCase spellings are
    # also accepted and sent in snake_case.
    PARAM_FIELDS = {
      'max_tokens' => 'max_tokens', 'maxTokens' => 'max_tokens',
      'temperature' => 'temperature',
      'usage_type' => 'usage_type', 'usageType' => 'usage_type'
    }.freeze

    attr_reader :llms

    def initialize(config)
      @llms = Llms.new(config)
    end

    # k9o.compute.llms.*
    class Llms
      def initialize(config)
        @config = config
      end

      # GET /@<slug>/compute/llms. Each model is a Hash with 'id', 'provider' (self_hosted, anthropic or openai),
      # 'provider_class' (platform or tenant_key), 'modality' (text_completion, text_completion_with_tools or
      # embeddings), 'invocable', 'price_in', 'price_out' (US dollars per million tokens, or nil) and 'price_unit'
      # (always usd_per_million_tokens). 'reason' (tenant_key_only) is present only when 'invocable' is false.
      def list
        slug = Studio.require_project_slug(@config, 'compute.llms')
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, 'compute/llms'))
      end

      # GET /@<slug>/compute/llms/<id>. The model has the same fields as an item of #list.
      def read(model_id)
        slug = Studio.require_project_slug(@config, 'compute.llms')
        HttpTransport.request(config: @config, method: 'GET',
                              path: UrlGrammar.project_path(slug, "compute/llms/#{enc(model_id)}"))
      end

      # Synchronous inference: POST /@<slug>/compute/llms/<id>/invoke { prompt, max_tokens?, temperature?,
      # usage_type? }. +params+ takes max_tokens / temperature / usage_type (maxTokens and usageType also work).
      # The envelope's data is { 'model_id', 'content', 'finish_reason', 'usage' => { 'prompt_tokens',
      # 'completion_tokens', 'total_tokens' }, 'usage_type' }.
      def invoke(model_id, prompt:, params: nil)
        slug = Studio.require_project_slug(@config, 'compute.llms')
        HttpTransport.request(config: @config, method: 'POST',
                              path: UrlGrammar.project_path(slug, "compute/llms/#{enc(model_id)}/invoke"),
                              body: invoke_body(prompt, params))
      end

      # Streaming inference (SSE per-token). Returns an Enumerator of chunk hashes. Consume with
      # `.each { |chunk| ... }`. Raises KError when the stream ends with an error or before the reply is complete:
      # discard the text received so far.
      def invoke_stream(model_id, prompt:, params: nil)
        slug = Studio.require_project_slug(@config, 'compute.llms')
        HttpTransport.stream_sse(config: @config, method: 'POST',
                                 path: UrlGrammar.project_path(slug, "compute/llms/#{enc(model_id)}/invoke-stream"),
                                 body: invoke_body(prompt, params), complete: true)
      end

      private

      def invoke_body(prompt, params)
        body = { 'prompt' => prompt }
        (params || {}).each do |key, value|
          wire = PARAM_FIELDS[key.to_s]
          raise ArgumentError, "unknown inference parameter: #{key}" if wire.nil?

          body[wire] = value unless value.nil?
        end
        body
      end

      def enc(s)
        ::URI.encode_www_form_component(s).gsub('+', '%20')
      end
    end
  end
end
