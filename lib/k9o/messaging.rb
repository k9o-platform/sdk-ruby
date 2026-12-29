# frozen_string_literal: true

module K9o
  # Messaging: k9o.messaging.*, the project's messaging surface for operators.
  #
  #   end_user_devices(end_user_id)    GET /@<slug>/messaging/end-users/<end_user_id>/devices
  #
  # An end user's own push devices (register, refresh, remove, list) are an end-user surface and live under +k9o.gate+.
  #
  # The route answers only at the project's home region. Elsewhere the gateway answers 308 with the home region's
  # host; the client follows that redirect once, to the same organization's regional gateway host over https, and sends
  # the token there. Any other redirect is refused with K9O_REDIRECT_REFUSED.
  class Messaging
    END_USER_ID_MAX = 67

    def initialize(config)
      @config = config
    end

    # How many push devices an end user has, in total and by platform. Needs a project member whose role reads
    # messaging. +data+ is { 'end_user_id' => ..., 'count' => Integer, 'platforms' => [{ 'platform' => 'ios' | 'android',
    # 'count' => Integer }] }; it never carries a device id or a token.
    #
    # An empty id, one over 67 characters, '.', '..' or a %2e spelling of either raises K9O_INVALID_FIELD_VALUE
    # (context field end_user_id, reason required, too_long or dot_segment) before a request is sent; the value is never
    # echoed. The gateway answers 400 K9O_INVALID_FIELD_VALUE for an id that is not an end user id, and 403
    # K9O_RBAC_DENY, K9O_ACCESS_DENIED or K9O_IAM_POLICY_DENIED for a caller that may not read.
    def end_user_devices(end_user_id)
      slug = Studio.require_project_slug(@config, 'messaging')
      UrlGrammar.validate_slug(slug, 'project')
      seg = segment(end_user_id, 'endUserId', END_USER_ID_MAX)
      HttpTransport.request(config: @config, method: 'GET',
                            path: UrlGrammar.project_path(slug, "messaging/end-users/#{seg}/devices"),
                            home_redirect: true)
    end

    private

    def refuse(field, reason)
      KError.new(code: 'K9O_INVALID_FIELD_VALUE', message: "#{field} is not valid: #{reason.tr('_', ' ')}",
                 context: { field: field, reason: reason })
    end

    # One path segment, percent-encoded. Empty, too long, '.' and '..' are refused, and so is a value that becomes
    # '.' or '..' once %2e is read as a dot, so no encoding walks the path up or sideways.
    def segment(value, field, max)
      raise refuse(field, 'required') unless value.is_a?(String) && !value.empty?
      raise refuse(field, 'too_long') if value.length > max
      raise refuse(field, 'dot_segment') if ['.', '..'].include?(value.gsub(/%2e/i, '.'))

      ::URI.encode_www_form_component(value).gsub('+', '%20')
    end
  end
end
