# frozen_string_literal: true

module K9o
  # What the generated extension bindings (lib/k9o/extensions_generated) are written against. A binding reaches the
  # network only through the transport it is bound to (+call+ and +invoke+); K9o::ExtensionTransport is the SDK's one.
  module ExtensionBinding
    # One route: an HTTP verb; the path relative to the extension's mount, with a {name} placeholder per entry of
    # +params+; and the body kind (nil, 'json' or 'bytes').
    OperationSpec = Struct.new(:http_method, :path, :params, :body)
  end
end
