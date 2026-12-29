# frozen_string_literal: true

module K9o
  # Project lifecycle namespace — k9o.projects.* (Ruby snake_case).
  #
  # All four operations are org-plane: the client needs an org context (an
  # +org_slug+ or a bearer token that carries one). Option names are snake_case
  # spellings of the gateway's body property names.
  class Projects
    CREATE_FIELDS = {
      slug: 'slug', region: 'region',
      default_project_region: 'default_project_region', custody_mode: 'custody_mode',
      processing_contexts: 'processing_contexts', exec_seam_confined: 'exec_seam_confined',
      showroom_vertical: 'showroom_vertical', persona: 'persona', showroom_locale: 'showroom_locale',
      idempotency_key: 'idempotency_key'
    }.freeze

    UPDATE_FIELDS = {
      slug: 'slug', display_name: 'display_name', description: 'description', region: 'region',
      processing_contexts: 'processing_contexts'
    }.freeze

    def initialize(config)
      @config = config
      @mode = ProjectMode.new(config)
    end

    # k9o.projects.mode.get: whether the project is test or live. Read-only; see ProjectMode.
    attr_reader :mode

    # GET /projects
    def list
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path('projects'))
    end

    # POST /projects. +display_name+ is required (1 to 128 characters); the gateway derives a slug from it when
    # +slug+ is omitted. +custody_mode+ is one of PLATFORM_MANAGED, SKR, BYOK, HYOK. +idempotency_key+ makes a
    # retried create return the first result instead of a second project.
    def create(display_name:, **opts)
      body = { 'display_name' => display_name }
      opts.each do |key, value|
        wire = CREATE_FIELDS[key]
        raise ArgumentError, "unknown projects.create option: #{key}" if wire.nil?

        body[wire] = value unless value.nil?
      end
      UrlGrammar.validate_slug(opts[:slug], 'project') unless opts[:slug].nil?
      HttpTransport.request(config: @config, method: 'POST', path: UrlGrammar.org_path('projects'), body: body)
    end

    # GET /projects/<slug>
    def get(slug)
      UrlGrammar.validate_slug(slug, 'project')
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.org_path("projects/#{slug}"))
    end

    # PATCH /projects/<slug>. Pass only the fields to change; an explicit +nil+ is sent as null
    # (for +description+ that clears it).
    def update(slug, **fields)
      UrlGrammar.validate_slug(slug, 'project')
      patch = {}
      fields.each do |key, value|
        wire = UPDATE_FIELDS[key]
        raise ArgumentError, "unknown projects.update field: #{key}" if wire.nil?

        patch[wire] = value
      end
      HttpTransport.request(config: @config, method: 'PATCH', path: UrlGrammar.org_path("projects/#{slug}"), body: patch)
    end
  end

  # k9o.projects.mode.*. Read-only: a person changes the mode in the Console, one way (test to live), and the gateway
  # refuses PUT /settings/mode for every token but that Console session, so there is no setter here.
  class ProjectMode
    def initialize(config)
      @config = config
    end

    # GET /@<project>/settings/mode. +data+ is { 'mode' => 'test' | 'live' }. Needs a project_slug bound on the client
    # (raises K9O_MISSING_PROJECT_CONTEXT without one, sending nothing). A caller that may not read gets 403
    # K9O_RBAC_DENY.
    def get
      slug = Studio.require_project_slug(@config, 'projects.mode')
      UrlGrammar.validate_slug(slug, 'project')
      HttpTransport.request(config: @config, method: 'GET', path: UrlGrammar.project_path(slug, 'settings/mode'))
    end
  end
end
