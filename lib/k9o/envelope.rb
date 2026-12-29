# frozen_string_literal: true

module K9o
  # Standard envelope returned by every k9o surface on success.
  class Envelope
    attr_reader :data, :meta

    def initialize(data:, meta:)
      @data = data
      @meta = meta
    end

    def self.from_wire(wire)
      Envelope.new(
        data: wire['data'],
        meta: Meta.from_wire(wire['meta'] || {})
      )
    end
  end

  # Meta accessor sugar.
  class Meta
    attr_reader :cursor, :subscription, :idempotency, :warnings, :cost, :timing, :context, :approval
    # Raw SQL (+client.query+): the row cap applied, whether the result was cut, and which cap cut it ("rows" or "bytes").
    attr_reader :limit, :truncated, :truncated_by

    def initialize(cursor: nil, subscription: nil, idempotency: nil, warnings: [], cost: {}, timing: nil, context: nil,
                   approval: nil, limit: nil, truncated: nil, truncated_by: nil)
      @limit = limit
      @truncated = truncated
      @truncated_by = truncated_by
      @cursor = cursor
      @subscription = subscription
      @idempotency = idempotency
      @warnings = warnings
      @cost = cost
      @timing = timing
      @context = context
      @approval = approval
    end

    def self.from_wire(wire)
      cursor = wire['cursor'] ? MetaCursor.new(next_: wire['cursor']['next'], total_count: wire['cursor']['total_count']) : nil
      sub = wire['subscription'] ? MetaSubscription.new(is_initial: !!wire['subscription']['is_initial']) : nil
      idem = wire['idempotency'] ? MetaIdempotency.new(replayed: !!wire['idempotency']['replayed']) : nil
      warnings = (wire['warnings'] || []).map { |w| MetaWarning.new(code: w['code'] || '', message: w['message'] || '') }
      timing = wire['timing'] ? MetaTiming.new(total_ms: wire['timing']['total_ms'].to_i) : nil
      context = wire['context'] && wire['context']['request_id'] ? MetaContext.new(request_id: wire['context']['request_id'], project_id: wire['context']['project_id']) : nil
      Meta.new(
        cursor: cursor, subscription: sub, idempotency: idem,
        warnings: warnings, cost: wire['cost'] || {},
        timing: timing, context: context,
        approval: wire['approval'].is_a?(Hash) ? wire['approval'] : nil,
        limit: wire['limit'].is_a?(Integer) ? wire['limit'] : nil,
        truncated: [true, false].include?(wire['truncated']) ? wire['truncated'] : nil,
        truncated_by: wire['truncated_by'].is_a?(String) ? wire['truncated_by'] : nil
      )
    end
  end

  class MetaCursor
    attr_reader :next, :total_count

    def initialize(next_:, total_count:)
      @next = next_
      @total_count = total_count
    end
  end

  MetaSubscription = Struct.new(:is_initial, keyword_init: true)
  MetaIdempotency = Struct.new(:replayed, keyword_init: true)
  MetaWarning = Struct.new(:code, :message, keyword_init: true)
  MetaTiming = Struct.new(:total_ms, keyword_init: true)
  MetaContext = Struct.new(:request_id, :project_id, keyword_init: true)
end

module K9o
  # A binary download answer: the bytes exactly as sent and the content type the gateway named (or nil).
  class Download
    attr_reader :body, :content_type

    def initialize(body:, content_type: nil)
      @body = body
      @content_type = content_type
    end
  end
end
