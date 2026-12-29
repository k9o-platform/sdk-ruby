# frozen_string_literal: true

module K9o
  # Migration lifecycle namespace — k9o.migrations.*.
  #
  # TYPE MODEL:
  #
  #   Ruby keeps a RUNTIME HASH PASS-THROUGH for migration payloads (the
  #   gateway is the fail-closed source of truth; SDK types are ergonomics +
  #   serialization, never validation). The structured shape is documented
  #   below AND statically checkable via the shipped RBS signatures in
  #   sig/k9o/migrations.rbs (steep/typeprof): a documented and statically
  #   checkable pass-through.
  #
  #   The control-plane request/submit shape (the +migrations+ array) is the
  #   FIXED migration Operation union — control-plane, so it is TYPED. Build
  #   well-formed operation hashes with the keyword-arg helpers on
  #   K9o::Migrations::Build (idiomatic Ruby "typed" constructors) which emit
  #   exactly the wire JSON; or hand-author the hash against the documented
  #   shape. The closed-union property is enforced at the wire and by server
  #   validation.
  #
  # WIRE SHAPE (snake_case keys, matches the TypeScript SDK):
  #
  #   migration = {
  #     'version' => Integer,           # NOTE: integer, not a "001" string
  #     'slug'    => String,
  #     'up'      => [Operation, ...],
  #     'down'    => [Operation, ...],
  #     'policy'  => MigrationPolicy,   # optional
  #   }
  #
  #   Operation — KEY-TAGGED union, EXACTLY ONE key (alter_table is the batched
  #   column mutation; there is no alter_column or rename_table):
  #     { 'create_table' => { 'name' => String,
  #                           'columns' => [ColumnSpec, ...],
  #                           'indexes' => [IndexSpec, ...] } }   # indexes optional
  #     { 'drop_table'   => String }
  #     { 'add_column'   => { 'table' => String, 'column' => ColumnSpec } }
  #     { 'drop_column'  => { 'table' => String, 'column' => String } }
  #     { 'create_index' => { 'table' => String, 'index' => IndexSpec } }
  #     { 'drop_index'   => { 'name'  => String } }
  #     { 'rename_column' => { 'table' => String, 'from' => String, 'to' => String } }
  #     { 'add_reference' => { 'table' => String, 'column' => String,
  #                            'references' => ColumnReferences,
  #                            'not_valid' => true|false } }   # not_valid optional
  #     { 'validate_reference' => { 'table' => String, 'column' => String } }
  #     { 'drop_reference'     => { 'table' => String, 'column' => String } }  # the column stays
  #     { 'drop_policy'        => { 'table' => String,
  #                                 'actions' => ['select'|'insert'|'update'|'delete', ...] } } # all four when omitted
  #
  #   ColumnSpec = {
  #     'name'          => String,
  #     'type'          => String,      # parser-owned vocabulary; NOT an enum
  #     'primary_key'   => true|false,  # optional
  #     'not_null'      => true|false,  # optional
  #     'unique'        => true|false,  # optional
  #     'default'       => String,      # optional
  #     'references'    => ColumnReferences, # optional
  #     'encrypted'     => true | { 'store' => 'inline'|'vault',
  #                                 'searchable' => true|false },  # optional
  #                       # NOTE: 'searchable' is NESTED inside the object form,
  #                       # NOT a sibling of the column.
  #     'blind_indexed' => true|false,  # optional (C-mode equality lookup)
  #     'audit'         => { 'mode' => 'cleartext'|'hash'|'redact'|'ignore', 'subject' => String },  # optional
  #   }
  #
  #   IndexSpec        = { 'name' => String (optional), 'columns' => [String, ...],
  #                        'unique' => true|false (optional) }
  #   ColumnReferences = { 'collection' => String, 'on' => String,
  #                        'on_delete' => 'CASCADE'|'RESTRICT'|'SET NULL'|'NO ACTION' (opt),
  #                        'on_update' => same (opt),
  #                        'depends_on' => { 'field' => String, 'target_column' => String } (opt) }
  #
  #   MigrationPolicy  = { 'collections' => { String => CollectionPolicy },
  #                        'buckets' => { String => StorageBucketPolicy } }
  #   CollectionPolicy = { 'references' => [RelationshipSpec, ...],
  #                        'actions' => { 'select'|'insert'|'update'|'delete' => ActionRule },
  #                        'residency' => { 'class' => 'per-subject'|'residency-flexible'|'shared', 'owner_column' => String,
  #                                         'distribution' => 'global'|'region-scoped', 'cross_border_basis' => String },
  #                        'display' => { 'label' => String, 'sublabel' => String (opt) },
  #                        'gate_scope' => 'none'|'owner',
  #                        'audit' => { 'values' => true|false },
  #                        'end_user_access' => 'own'|'read'|nil,   # nil and no key differ
  #                        'end_users' => { 'actions' => { 'insert'|'update'|'delete'|'restore' =>
  #                                           { 'rule' => any } | { 'allow' => true } } } }   # every key optional
  #   RelationshipSpec = { 'collection' => String, 'on' => String, 'as' => String,
  #                        'type' => 'inner'|'left' (opt) }
  #   ActionRule       = { 'rule' => any (opt) }
  #   StorageBucketPolicy = { 'public' => true|false (opt),
  #                           'actions' => { 'read'|'upload'|'delete'|'list' => ActionRule } }
  #
  # RESPONSE records (returned in the envelope data, pass-through hashes):
  #   AppliedMigration = { 'version' => Integer, 'slug' => String,
  #                        'checksum' => String, 'applied_at' => String }
  #   PendingMigration = { 'id' => String, 'version' => Integer,
  #                        'slug' => String, 'checksum' => String,
  #                        'status' => String, 'affected_collections' => [String],
  #                        'approval_id' => String|nil, 'queued_at' => String, 'queued_by' => String,
  #                        'decided_at' => String|nil, 'decided_by' => String|nil, 'decision_reason' => String|nil }
  class Migrations
    def initialize(config)
      @config = config
    end

    # Apply migrations immediately (PROJECT_ADMIN minimum).
    # +migrations+ is an array of migration hashes (see the shape above; build
    # operation hashes with K9o::Migrations::Build).
    def apply(migrations)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'POST',
                            path: UrlGrammar.project_path(slug, 'migrations/apply'), body: { 'migrations' => migrations })
    end

    def list
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, 'migrations'))
    end

    def get(version)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'GET',
                            path: UrlGrammar.project_path(slug, "migrations/#{enc(version)}"))
    end

    # Queue migrations for maker-checker approval.
    def queue(migrations)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'POST',
                            path: UrlGrammar.project_path(slug, 'migrations/queue'), body: { 'migrations' => migrations })
    end

    def list_pending
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, 'migrations/pending'))
    end

    def apply_pending(pending_id)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'POST',
                            path: UrlGrammar.project_path(slug, "migrations/pending/#{enc(pending_id)}/apply"))
    end

    def reject_pending(pending_id, reason: nil)
      slug = require_project_slug
      body = reason ? { 'reason' => reason } : nil
      HttpTransport.request(config: @config, method: 'POST',
                            path: UrlGrammar.project_path(slug, "migrations/pending/#{enc(pending_id)}/reject"), body: body)
    end

    def delete_pending(pending_id)
      slug = require_project_slug
      HttpTransport.request(config: @config, method: 'DELETE',
                            path: UrlGrammar.project_path(slug, "migrations/pending/#{enc(pending_id)}"))
    end

    # Typed keyword-arg constructors for the FIXED control-plane migration
    # Operation union + its sub-shapes. Each returns the exact wire hash; nil
    # keyword args are omitted so the emitted JSON matches the canonical
    # `omitempty`/optional shape of the TypeScript and Go SDKs. These are the
    # "typed request object"
    # surface — the RBS in sig/k9o/migrations.rbs gives them static checking.
    module Build
      module_function

      # The default of +end_user_access+, so that +nil+ can be sent.
      UNSET = Object.new.freeze

      # --- ColumnSpec --------------------------------------------------------
      # +encrypted+: pass `true` for the inline shorthand, or the object hash
      # `{ 'store' => 'inline'|'vault', 'searchable' => bool }`. Prefer the
      # column_encryption helper to build the object form correctly (searchable
      # NESTED, never a sibling).
      def column(name:, type:, primary_key: nil, not_null: nil, unique: nil,
                 default: nil, references: nil, encrypted: nil, blind_indexed: nil, audit: nil)
        h = { 'name' => name, 'type' => type }
        h['primary_key']   = primary_key   unless primary_key.nil?
        h['not_null']      = not_null       unless not_null.nil?
        h['unique']        = unique         unless unique.nil?
        h['default']       = default        unless default.nil?
        h['references']    = references     unless references.nil?
        h['encrypted']     = encrypted      unless encrypted.nil?
        h['blind_indexed'] = blind_indexed  unless blind_indexed.nil?
        h['audit']         = audit          unless audit.nil?
        h
      end

      # How the change journal records a column. +mode+: the value ('cleartext',
      # the default), only that it changed ('hash', 'redact') or not at all
      # ('ignore'). +subject+: a column of the same collection that holds the
      # end-user id this value is about, only with 'cleartext' or 'hash'.
      def column_audit(mode: nil, subject: nil)
        { 'mode' => mode, 'subject' => subject }.compact
      end

      # Object form of the `encrypted` union. The bare `true` shorthand needs no
      # helper — just pass `encrypted: true`. Here +searchable+ is NESTED inside
      # the returned object.
      def column_encryption(store:, searchable: nil)
        h = { 'store' => store }
        h['searchable'] = searchable unless searchable.nil?
        h
      end

      def references(collection:, on:, on_delete: nil, on_update: nil, depends_on: nil)
        h = { 'collection' => collection, 'on' => on }
        h['on_delete'] = on_delete unless on_delete.nil?
        h['on_update'] = on_update unless on_update.nil?
        h['depends_on'] = depends_on unless depends_on.nil?
        h
      end

      # The dependent part of a reference: +field+ is a column of the same
      # table, +target_column+ a column of the target collection. A row may only
      # refer to a target row whose +target_column+ equals its +field+.
      def depends_on(field:, target_column:)
        { 'field' => field, 'target_column' => target_column }
      end

      def index(columns:, name: nil, unique: nil)
        h = { 'columns' => columns }
        h['name']   = name   unless name.nil?
        h['unique'] = unique unless unique.nil?
        h
      end

      # --- Operation union (exactly one key per op) --------------------------
      def create_table(name:, columns:, indexes: nil)
        op = { 'name' => name, 'columns' => columns }
        op['indexes'] = indexes unless indexes.nil?
        { 'create_table' => op }
      end

      def drop_table(name)
        { 'drop_table' => name }
      end

      def add_column(table:, column:)
        { 'add_column' => { 'table' => table, 'column' => column } }
      end

      def drop_column(table:, column:)
        { 'drop_column' => { 'table' => table, 'column' => column } }
      end

      # alter_table — BATCHED column mutation: one op carries optional
      # add_columns + drop_columns (not separate ops). add_columns entries are
      # full column_spec; drop_columns is column names. Live in the gateway
      # runner.
      def alter_table(name:, add_columns: nil, drop_columns: nil)
        op = { 'name' => name }
        op['add_columns'] = add_columns unless add_columns.nil?
        op['drop_columns'] = drop_columns unless drop_columns.nil?
        { 'alter_table' => op }
      end

      def create_index(table:, index:)
        { 'create_index' => { 'table' => table, 'index' => index } }
      end

      def drop_index(name:)
        { 'drop_index' => { 'name' => name } }
      end

      def rename_column(table:, from:, to:)
        { 'rename_column' => { 'table' => table, 'from' => from, 'to' => to } }
      end

      # A foreign key on an existing column. By default, rows that would break
      # it refuse the operation (K9O_REFERENCE_VIOLATIONS, with the count and up
      # to 10 primary keys) and nothing changes. With +not_valid: true+, new
      # writes are checked and old rows are not until validate_reference.
      def add_reference(table:, column:, references:, not_valid: nil)
        op = { 'table' => table, 'column' => column, 'references' => references }
        op['not_valid'] = not_valid unless not_valid.nil?
        { 'add_reference' => op }
      end

      def validate_reference(table:, column:)
        { 'validate_reference' => { 'table' => table, 'column' => column } }
      end

      # Drops the column's foreign key. The column stays.
      def drop_reference(table:, column:)
        { 'drop_reference' => { 'table' => table, 'column' => column } }
      end

      # +actions+: any of 'select', 'insert', 'update', 'delete'; all four when
      # omitted.
      def drop_policy(table:, actions: nil)
        op = { 'table' => table }
        op['actions'] = actions unless actions.nil?
        { 'drop_policy' => op }
      end

      # --- Collection policy -------------------------------------------------
      # One entry of policy.collections. Every argument left out sends no key.
      #
      # +gate_scope+: 'none' removes the end-user row scope, so every end user
      # sees every row; 'owner' restores the default. Moving from 'owner' to
      # 'none' needs another project admin's approval (queue the migration).
      #
      # +end_user_access+: 'own' lets an end user read and change only rows they
      # own, as the policies allow; 'read' lets them read what the policies
      # allow and write nothing; +nil+ (sent as JSON null) removes the setting,
      # so end users are denied again. Left out, the stored value is unchanged.
      # A collection that never set it denies end users.
      def collection_policy(references: nil, actions: nil, residency: nil, display: nil, gate_scope: nil,
                            audit: nil, end_user_access: UNSET, end_users: nil)
        h = { 'references' => references, 'actions' => actions, 'residency' => residency,
              'display' => display, 'gate_scope' => gate_scope, 'audit' => audit }.compact
        h['end_user_access'] = end_user_access unless UNSET.equal?(end_user_access)
        h['end_users'] = end_users unless end_users.nil?
        h
      end

      # Where a collection's rows may live. +residency_class+ (sent as 'class'):
      # 'per-subject' (the default), 'residency-flexible' or 'shared'.
      # +owner_column+ names the column holding the subject's user id, only for
      # 'per-subject'. +distribution+ ('global', 'region-scoped') belongs to
      # 'shared'. +cross_border_basis+ (the tenant's lawful basis) is required
      # for 'residency-flexible' and refused on other classes.
      def residency(residency_class: nil, owner_column: nil, distribution: nil, cross_border_basis: nil)
        { 'class' => residency_class, 'owner_column' => owner_column, 'distribution' => distribution,
          'cross_border_basis' => cross_border_basis }.compact
      end

      # The columns a picker shows for a collection's rows.
      def display(label:, sublabel: nil)
        { 'label' => label, 'sublabel' => sublabel }.compact
      end

      # The change journal's capture: +values: false+ records changed column
      # names only. The default is true.
      def collection_audit(values: nil)
        { 'values' => values }.compact
      end

      # What end users may write, only on a collection whose end_user_access is
      # 'own'. Each grant covers rows the end user owns, never anyone else's:
      # end_user_rule adds a rule each write must also pass, end_user_allow adds
      # no further condition. Sent, it replaces the collection's earlier grants;
      # left out, they stay.
      def end_users(insert: nil, update: nil, delete: nil, restore: nil)
        { 'actions' => { 'insert' => insert, 'update' => update, 'delete' => delete, 'restore' => restore }.compact }
      end

      def end_user_rule(rule)
        { 'rule' => rule }
      end

      def end_user_allow
        { 'allow' => true }
      end

      # --- Migration ---------------------------------------------------------
      def migration(version:, slug:, up:, down:, policy: nil)
        h = { 'version' => version, 'slug' => slug, 'up' => up, 'down' => down }
        h['policy'] = policy unless policy.nil?
        h
      end
    end

    private

    def require_project_slug
      Studio.require_project_slug(@config, 'migrations')
    end

    def enc(s)
      ::URI.encode_www_form_component(s).gsub('+', '%20')
    end
  end
end
