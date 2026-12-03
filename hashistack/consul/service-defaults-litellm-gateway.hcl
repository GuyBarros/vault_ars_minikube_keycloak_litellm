Kind = "service-defaults"
Name = "litellm-gateway"
Protocol = "http"
LocalRequestTimeoutMs = 240000
EnvoyExtensions = [
  {
    Name = "builtin/lua"
    Arguments = {
      ProxyType = "connect-proxy"
      Listener  = "inbound"
      Script    = <<-EOT
        function envoy_on_request(request_handle)
          local headers = request_handle:headers()
          headers:remove("x-mesh-caller-spiffe")
          local ssl = request_handle:streamInfo():downstreamSslConnection()
          if ssl ~= nil then
            local uris = ssl:uriSanPeerCertificate()
            if uris ~= nil and #uris > 0 then
              headers:add("x-mesh-caller-spiffe", uris[1])
            end
          end
        end
      EOT
    }
  }
]
