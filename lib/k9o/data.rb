# frozen_string_literal: true

require 'json'

module K9o
  # Data-plane DSL.
  #
  # Usage:
  #
  #   response = k9o.from('posts').select.eq('status', 'published').limit(10).execute
  #   response.data.each { |row| puts row }
  class FromBuilder
    def initialize(config, collection)
      @config = config
      @collection = collection
    end

    def select
      SelectBuilder.new(@config, @collection)
    end

    # Insert one record. With +require_approval: true+ the write is sent as +?require_approval=true+ and waits for
    # approval; the answer is then a queued change (HTTP 202) or, when an +auto_approve+ policy covers the write,
    # the inserted row. Tell them apart with K9o.queued_write?.
    def insert(record = nil, require_approval: false, **fields)
      record = fields if record.nil? # a braceless hash literal arrives as keywords on Ruby 3
      HttpTransport.request(
        config: @config, method: 'POST', path: FromBuilder.collection_path(@config, @collection), body: record,
        query: FromBuilder.approval_query(require_approval)
      )
    end

    # +{ 'require_approval' => 'true' }+ for a write that asks to be queued, +nil+ (no query) otherwise.
    def self.approval_query(require_approval)
      require_approval ? { 'require_approval' => 'true' } : nil
    end

    def update(patch)
      UpdateBuilder.new(@config, @collection, patch)
    end

    def delete
      DeleteBuilder.new(@config, @collection)
    end

    # A record id as one escaped path segment. Empty, "." and ".." are refused.
    def self.record_segment(id)
      text = id.to_s
      if ['', '.', '..'].include?(text)
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: 'record id must not be empty, "." or ".."',
                         context: { id: text })
      end
      ApprovalChecks.id_segment(text, 'record')
    end

    def self.collection_path(config, collection)
      raise KError.new(
        code: 'K9O_MISSING_PROJECT_CONTEXT',
        message: 'data-plane operations require project_slug to be bound on the client',
        context: { collection: collection },
        recommendation: 'Pass project_slug: in K9o.create_client(...).'
      ) if config.project_slug.nil? || config.project_slug.empty?

      unless collection.is_a?(String) && collection.match?(/\A[a-z][a-z0-9_-]{0,62}\z/)
        raise KError.new(
          code: 'K9O_INVALID_FIELD_VALUE',
          message: "collection name #{collection.inspect} does not match required format",
          context: { collection: collection }
        )
      end
      UrlGrammar.project_path(config.project_slug, "data/#{collection}")
    end
  end

  # Shared filter/pagination state.
  class BaseBuilder
    # Request parameter names: a column of one of these names cannot be filtered on.
    RESERVED_COLUMNS = %w[
      limit cursor count select order single range or aggregate embed text_search text_search_language
      text_search_type vector_search vector_metric vector_limit reveal reveal_purpose deleted
    ].freeze

    def initialize(config, collection)
      @config = config
      @collection = collection
      @filters = []
      @limit_val = nil
      @require_approval = false
      @cursor_val = nil
      @count_mode = nil
    end

    %i[eq neq gt gte lt lte like ilike is].each do |op|
      define_method(op) do |column, value|
        @filters << [column, op.to_s, value.to_s]
        self
      end
    end

    def in_(column, values)
      @filters << [column, 'in', "(#{values.map(&:to_s).join(',')})"]
      self
    end

    def not_in(column, values)
      @filters << [column, 'not_in', "(#{values.map(&:to_s).join(',')})"]
      self
    end

    def filter(column, op, value)
      @filters << [column, op.to_s == 'notIn' ? 'not_in' : op.to_s, value.to_s]
      self
    end

    def limit(n)
      @limit_val = n
      self
    end

    def cursor(opaque)
      @cursor_val = opaque
      self
    end

    def count(mode)
      @count_mode = mode
      self
    end

    protected

    def filter_error(message, column)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: message, context: { column: column })
    end

    # The value of the single .eq("id", ...) filter of a write, as one escaped path segment. Any other filter, a
    # second one on id, or limit / cursor / count is refused.
    def id_segment_for(verb, missing)
      id_filter = nil
      offending = nil
      @filters.each do |filter|
        col, op, = filter
        if col.to_s == 'id' && op == 'eq'
          if id_filter.nil?
            id_filter = filter
            next
          end
          offending = 'the second filter "eq" on column "id"'
        else
          offending = "the filter \"#{op}\" on column \"#{col}\""
        end
        break
      end
      offending ||= { 'limit' => @limit_val, 'cursor' => @cursor_val, 'count' => @count_mode }
                    .reject { |_, v| v.nil? }.keys.map { |k| "#{k}()" }.first
      if offending
        raise KError.new(code: 'K9O_INVALID_FIELD_VALUE',
                         message: "#{verb}() accepts only one .eq(\"id\", ...) filter; remove #{offending}",
                         context: { collection: @collection })
      end
      raise KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: missing, context: { collection: @collection }) unless id_filter

      FromBuilder.record_segment(id_filter[2])
    end

    def to_query
      q = {}
      @filters.each do |col, op, val|
        name = col.to_s
        raise filter_error("a column named \"#{name}\" cannot be filtered on", name) if RESERVED_COLUMNS.include?(name)
        raise filter_error('Only one filter per column is supported yet.', name) if q.key?(name)

        q[name] = "#{op}.#{val}"
      end
      q['limit'] = @limit_val.to_s if @limit_val
      q['cursor'] = @cursor_val if @cursor_val
      q['count'] = @count_mode if @count_mode
      q
    end
  end

  class SelectBuilder < BaseBuilder
    SEARCH_COLUMN = /\A[a-zA-Z_][a-zA-Z0-9_]{0,62}\z/.freeze
    SEARCH_LANGUAGE = /\A[a-zA-Z_]+\z/.freeze
    TEXT_TYPES = %w[plain phrase websearch].freeze
    VECTOR_METRICS = %w[cosine euclidean dot].freeze

    def initialize(config, collection)
      super
      @search = {}
      @vector = nil
    end

    # Full-text search over one text column. +type+ is "plain", "phrase" or "websearch".
    def text_search(column, query, language: 'english', type: 'plain')
      check_search_column(column)
      raise search_error('text search query must be a non-empty string') unless query.is_a?(String) && !query.empty?
      unless language.is_a?(String) && language.match?(SEARCH_LANGUAGE)
        raise search_error('text search language must be letters and underscores only')
      end

      type = type.to_s
      raise search_error("text search type must be one of #{TEXT_TYPES.join(', ')}") unless TEXT_TYPES.include?(type)

      @search.delete('text_search_language')
      @search.delete('text_search_type')
      @search['text_search'] = "#{column}:#{query}"
      @search['text_search_language'] = language unless language == 'english'
      @search['text_search_type'] = type unless type == 'plain'
      self
    end

    # Nearest-neighbour search over one vector column; results come back closest first. The embedding travels in
    # the request body (POST data/<collection>/search), so a real embedding of any length works.
    # +metric+ is "cosine", "euclidean" or "dot"; +limit+ is 1 to 1000 (server default 10). The rows returned are
    # the smaller of this +limit+ and the query's +limit+ (default 50): to get N rows set both.
    # It cannot be combined with +text_search+.
    def vector_search(column, embedding, metric: 'cosine', limit: nil)
      check_search_column(column)
      unless embedding.is_a?(Array) && !embedding.empty? &&
             embedding.all? { |v| v.is_a?(Integer) || (v.is_a?(Float) && v.finite?) }
        raise search_error('embedding must be a non-empty array of finite numbers')
      end

      metric = metric.to_s
      raise search_error("vector metric must be one of #{VECTOR_METRICS.join(', ')}") unless VECTOR_METRICS.include?(metric)
      unless limit.nil? || (limit.is_a?(Integer) && limit >= 1 && limit <= 1000)
        raise search_error('vector limit must be an integer from 1 to 1000')
      end

      @vector = { 'column' => column, 'vector' => embedding }
      @vector['metric'] = metric unless metric == 'cosine'
      @vector['limit'] = limit unless limit.nil?
      self
    end

    def execute
      return execute_vector_search if @vector

      HttpTransport.request(
        config: @config, method: 'GET',
        path: FromBuilder.collection_path(@config, @collection),
        query: to_query.merge(@search)
      )
    end

    private

    BODY_KEYS = %w[select order limit cursor count or].freeze

    # POST data/<collection>/search: the vector search entry becomes an object, filters go under +filter+, and the
    # list keys (select, order, limit, cursor, count, or) stay at the top level.
    def execute_vector_search
      raise search_error('text_search cannot be combined with vector_search') if @search.key?('text_search')

      body = { 'vector_search' => @vector }
      filter = {}
      to_query.each do |key, value|
        if BODY_KEYS.include?(key)
          body[key] = key == 'limit' ? @limit_val : value
        else
          filter[key] = value
        end
      end
      body['filter'] = filter unless filter.empty?
      HttpTransport.request(
        config: @config, method: 'POST',
        path: "#{FromBuilder.collection_path(@config, @collection)}/search", body: body
      )
    end

    def search_error(message)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: message, context: { collection: @collection })
    end

    def check_search_column(column)
      return if column.is_a?(String) && column.match?(SEARCH_COLUMN)

      raise search_error('search column must be a column name: letters, digits and underscores, starting with a letter or underscore')
    end
  end

  class UpdateBuilder < BaseBuilder
    def initialize(config, collection, patch)
      super(config, collection)
      @patch = patch
    end

    # Ask for this update to wait for approval (+?require_approval=true+). The answer is then a queued change or, when an
    # +auto_approve+ policy covers the write, the updated row: check it with K9o.queued_write?.
    def require_approval
      @require_approval = true
      self
    end

    def execute
      segment = id_segment_for('update', 'update() requires .eq("id", ...) filter; changing many rows in one call is not supported')
      path = "#{FromBuilder.collection_path(@config, @collection)}/#{segment}"
      HttpTransport.request(config: @config, method: 'PATCH', path: path, body: @patch,
                            query: FromBuilder.approval_query(@require_approval))
    end
  end

  class DeleteBuilder < BaseBuilder
    # Ask for this delete to wait for approval (+?require_approval=true+). The answer is then a queued change or, when an
    # +auto_approve+ policy covers the write, the deleted record: check it with K9o.queued_write?.
    def require_approval
      @require_approval = true
      self
    end

    def execute
      segment = id_segment_for('delete', 'delete() requires .eq("id", ...) filter; deleting many rows in one call is not supported')
      path = "#{FromBuilder.collection_path(@config, @collection)}/#{segment}"
      HttpTransport.request(config: @config, method: 'DELETE', path: path,
                            query: FromBuilder.approval_query(@require_approval))
    end
  end
end
