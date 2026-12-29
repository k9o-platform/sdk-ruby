# frozen_string_literal: true

module K9o
  # The customer-facing client returned by K9o.create_client.
  class K9oClient
    include QueryMethods

    attr_reader :config, :projects, :gate, :studio, :compute, :realtime, :streams, :org,
                :approvals, :approval_policies, :schedules, :vectors, :metadata, :rampart, :custody, :end_users, :messaging, :schema, :orgs, :migrations, :functions, :policies, :audit, :me, :kibo, :ai, :storage, :analytics, :rollups, :keys, :crypto, :vault, :exit, :auth_migrations, :extensions

    def initialize(config)
      @config = config
      @projects = Projects.new(config)
      @gate = Gate.new(config)
      @studio = Studio.new(config)
      @compute = Compute.new(config)
      @realtime = Realtime.new(config)
      @streams = Streams.new(config)
      @approvals = Approvals.new(config)
      @approval_policies = ApprovalPolicies.new(config)
      @schedules = Schedules.new(config)
      @vectors = Vectors.new(config)
      @metadata = Metadata.new(config)
      @rampart = Rampart.new(config)
      @custody = Custody.new(config)
      @end_users = EndUsers.new(config)
      @messaging = Messaging.new(config)
      @schema = Schema.new(config)
      @org = Org.new(config)
      @orgs = Orgs.new(config)
      @migrations = Migrations.new(config)
      @functions = Functions.new(config)
      @policies = Policies.new(config)
      @audit = Audit.new(config)
      @me = Me.new(config)
      @kibo = KiboNamespace.new(config)
      @ai = Ai.new(config)
      @storage = Storage.new(config)
      @analytics = Analytics.new(config)
      @rollups = Rollups.new(config)
      @keys = Keys.new(config)
      @crypto = Crypto.new(config)
      @vault = VaultView.new(config)
      @exit = Exit.new(config)
      @auth_migrations = AuthMigrations.new(config)
      @extensions = Extensions.new(config)
    end

    def from(collection)
      FromBuilder.new(@config, collection)
    end

    def base_url
      @config.base_url
    end
  end

  # Factory — construct a K9oClient bound to the supplied options.
  #
  #   k9o = K9o.create_client(
  #     api_key: ENV["K9O_API_KEY"],
  #     org_slug: "acme",
  #     project_slug: "member-portal",
  #   )
  #
  # base_url is OPTIONAL. When omitted it defaults to the public-cloud platform host (a convenience only, never used
  # to parse a host). When the host is a platform host (+api.<apex>+ or +api-staging.<apex>+, any apex) and org_slug
  # is set, the org host +<org_slug>.<host>+ is composed. Any other host passes through unchanged.
  #
  # expected_key_refs is optional: an Array of the key identifiers (from your own cloud configuration) your BYOK or HYOK
  # key may be. It is checked here (see Crypto.check_expected_key_refs) and handed to the client core on every crypto call.
  #
  # allow_insecure_http opts in to plain http off loopback. Left nil it follows the +K9O_ALLOW_INSECURE_HTTP+ environment
  # variable (+1+ or +true+); an explicit +true+ or +false+ wins; any other value is off. Without the opt-in a plain-http
  # base URL off loopback is refused here with K9O_INVALID_BASE_URL. With it, credentials and tokens travel unencrypted and
  # one warning per host is printed to standard error. Air-gapped installs that serve only plain http use the opt-in.
  def self.create_client(base_url: nil, api_key: nil, org_slug: nil, project_slug: nil, default_headers: {}, http_client: nil,
                         expected_key_refs: nil, allow_insecure_http: nil)
    refs = Crypto.check_expected_key_refs(expected_key_refs)
    normalised = UrlGrammar.resolve_base_url(base_url, org_slug)
    InsecureHttp.assert_secure_base_url(normalised, allow_insecure_http)
    config = HttpClientConfig.new(
      base_url: normalised,
      api_key: api_key, org_slug: org_slug, project_slug: project_slug,
      default_headers: default_headers, http_client: http_client, expected_key_refs: refs,
      allow_insecure_http: InsecureHttp.resolve_opt_in(allow_insecure_http)
    )
    K9oClient.new(config)
  end
end
