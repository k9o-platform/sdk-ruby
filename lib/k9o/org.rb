# frozen_string_literal: true

module K9o
  # Org-plane bound namespace — k9o.org.*. Singular bound-org namespace (distinct from the k9o.orgs collection):
  # members / groups / audit_log / gate (roles + idp_providers) + default_llm.
  # Org-plane routes live on the org host without the @<projectSlug>/ prefix.
  class Org
    attr_reader :members, :groups, :audit_log, :gate, :default_llm

    def initialize(config)
      @config = config
      @members = Members.new(config)
      @groups = Groups.new(config)
      @audit_log = AuditLog.new(config)
      @gate = Gate.new(config)
      @default_llm = DefaultLlm.new(config)
    end

    # GET /org — the current org (slug + name + status).
    def get
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('org'))
    end

    def self.enc(str)
      ::URI.encode_www_form_component(str).gsub('+', '%20')
    end

    # k9o.org.members.*
    class Members
      def initialize(config)
        @config = config
      end

      # GET /members. +status+ is the stored membership status ('active' or 'suspended'); +acceptance_status+ is
      # 'accepted' or 'pending'.
      def list(user_id: nil, role: nil, acceptance_status: nil, status: nil, state: nil)
        q = {}
        q['user_id'] = user_id unless user_id.nil?
        q['role'] = role unless role.nil?
        q['acceptance_status'] = acceptance_status unless acceptance_status.nil?
        q['status'] = status unless status.nil?
        q['state'] = state unless state.nil?
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('members'), query: q)
      end

      # POST /members { email, role }
      def invite(email:, role:)
        HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.org_path('members'),
                              body: { 'email' => email, 'role' => role })
      end

      def remove(user_id)
        HttpTransport.request(config: @config, method: 'DELETE', path: UrlGrammar.org_path("members/#{Org.enc(user_id)}"))
      end
    end

    # k9o.org.groups.* (read-only: the gateway has no group create or delete)
    class Groups
      def initialize(config)
        @config = config
      end

      # GET /groups — optionally only the groups +user_id+ belongs to.
      def list(user_id: nil)
        q = user_id.nil? ? nil : { 'user_id' => user_id }
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('groups'), query: q)
      end

      def get(group_id)
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path("groups/#{Org.enc(group_id)}"))
      end
    end

    # k9o.org.audit_log.* (org-plane; distinct from project Audit). Filters are the project audit log's: +type+ (a
    # literal prefix), +actor_id+, +actor_kind+, +outcome+, +target_kind+, +target_id+, +after+, +before+, +limit+ (1 to 200), +cursor+.
    class AuditLog
      def initialize(config)
        @config = config
      end

      def query(type: nil, actor_id: nil, actor_kind: nil, outcome: nil, target_kind: nil, target_id: nil,
                after: nil, before: nil, limit: nil, cursor: nil)
        q = {}
        q['type'] = type unless type.nil?
        q['actor_id'] = actor_id unless actor_id.nil?
        q['actor_kind'] = actor_kind unless actor_kind.nil?
        q['outcome'] = outcome unless outcome.nil?
        q['target_kind'] = target_kind unless target_kind.nil?
        q['target_id'] = target_id unless target_id.nil?
        q['after'] = after unless after.nil?
        q['before'] = before unless before.nil?
        q['limit'] = limit unless limit.nil?
        q['cursor'] = cursor unless cursor.nil?
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('audit-log'), query: q)
      end
    end

    # k9o.org.gate.*
    class Gate
      attr_reader :roles, :idp_providers

      def initialize(config)
        @roles = Roles.new(config)
        @idp_providers = IdpProviders.new(config)
      end

      # k9o.org.gate.roles.* — org role grants.
      class Roles
        def initialize(config)
          @config = config
        end

        # GET /role-grants (active grants).
        def list
          HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('role-grants'))
        end

        # POST /role-grants { user_id, role, decision_reason? }
        def grant(user_id:, role:, decision_reason: nil)
          body = { 'user_id' => user_id, 'role' => role }
          body['decision_reason'] = decision_reason unless decision_reason.nil?
          HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.org_path('role-grants'), body: body)
        end

        def get(grant_id)
          HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path("role-grants/#{Org.enc(grant_id)}"))
        end

        # DELETE /role-grants/<id> with an optional { decision_reason } body.
        def revoke(grant_id, decision_reason: nil)
          body = decision_reason.nil? ? nil : { 'decision_reason' => decision_reason }
          HttpTransport.request(config: @config, method: 'DELETE',
                                path: UrlGrammar.org_path("role-grants/#{Org.enc(grant_id)}"), body: body)
        end
      end

      # k9o.org.gate.idp_providers.* — the org's identity providers (/identity-providers).
      class IdpProviders
        CREATE_OPTIONAL = {
          redirect_uri: 'redirect_uri', metadata_url: 'metadata_url', attribute_map: 'attribute_map', enabled: 'enabled'
        }.freeze

        def initialize(config)
          @config = config
        end

        def list
          HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('identity-providers'))
        end

        # POST /identity-providers { idp_provider, display_name, client_id, client_secret_ref, ... }
        #   idp_provider: google github microsoft oidc saml scim ldap active_directory apple facebook twitter
        #   client_secret_ref: the OAuth client secret itself (the name is kept for compatibility); the gateway encrypts it and never returns it
        def create(idp_provider:, display_name:, client_id:, client_secret_ref:, **opts)
          body = { 'idp_provider' => idp_provider, 'display_name' => display_name, 'client_id' => client_id,
                   'client_secret_ref' => client_secret_ref }
          opts.each do |key, value|
            wire = CREATE_OPTIONAL[key]
            raise ArgumentError, "unknown idp_providers.create option: #{key}" if wire.nil?

            body[wire] = value
          end
          HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.org_path('identity-providers'), body: body)
        end

        def get(idp_id)
          HttpTransport.request(config: @config, method: 'GET',
                                path: UrlGrammar.org_path("identity-providers/#{Org.enc(idp_id)}"))
        end

        # PATCH /identity-providers/<id>. +patch+ keys are the gateway's: display_name, client_id, client_secret_ref,
        # redirect_uri, metadata_url, attribute_map, enabled.
        def configure(idp_id, patch)
          HttpTransport.request(config: @config, method: 'PATCH',
                                path: UrlGrammar.org_path("identity-providers/#{Org.enc(idp_id)}"), body: patch)
        end

        def delete(idp_id)
          HttpTransport.request(config: @config, method: 'DELETE',
                                path: UrlGrammar.org_path("identity-providers/#{Org.enc(idp_id)}"))
        end
      end
    end

    # k9o.org.default_llm.* (ORG_ADMIN; tier-gated).
    class DefaultLlm
      def initialize(config)
        @config = config
      end

      # GET /default-llm
      def get
        HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('default-llm'))
      end

      # PATCH /default-llm { model_id }
      def set(model_id)
        HttpTransport.request(config: @config, method: 'PATCH',
                              path: UrlGrammar.org_path('default-llm'), body: { 'model_id' => model_id })
      end
    end
  end
end
