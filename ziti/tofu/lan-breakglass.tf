# Break-glass LAN access (owner decision 2026-12-27, #810): the whole home
# LAN, every TCP and UDP port, like Tailscale's subnet route. This is
# deliberately not zero trust, so it is break-glass:
#
# - Only two identities may dial it, laptop-lan-breakglass and
#   phone-lan-breakglass (#lan-breakglass). They are separate from the
#   owner's everyday identities (laptop-mrcode, phone-mrcode), which keep
#   their per-service access; the service is not an #admin-service.
# - Both stay switched off in the tunneler app and are turned on only
#   when a LAN device must be reached from outside (docs/BREAKGLASS.md
#   "LAN access over Ziti"). Off at home: while on, every LAN address is
#   intercepted and goes through Ziti.
# - Every login of either identity is an ntfy alarm (roles::ziti_notify
#   breakglass_identities).
#
# It depends on the controller and a home router, so it is no use when
# Ziti itself is down: Tailscale stays the Ziti-independent emergency path.
resource "ziti_identity" "lan_breakglass" {
  for_each        = toset(["laptop-lan-breakglass", "phone-lan-breakglass"])
  name            = each.key
  type            = "Default"
  auth_policy_id  = "default"
  role_attributes = ["lan-breakglass"]
}

resource "ziti_intercept_v1_config" "lan_breakglass" {
  name      = "lan-breakglass-intercept"
  addresses = ["192.168.50.0/24"]
  protocols = sort(["tcp", "udp"])
  port_ranges = [{
    low  = 1
    high = 65535
  }]
}

# The hosting router dials the address, port and protocol the client
# intercepted, limited to the LAN.
resource "ziti_host_v1_config" "lan_breakglass" {
  name              = "lan-breakglass-host"
  forward_address   = true
  forward_port      = true
  forward_protocol  = true
  allowed_addresses = ["192.168.50.0/24"]
  allowed_protocols = sort(["tcp", "udp"])
  allowed_port_ranges = [{
    low  = 1
    high = 65535
  }]
}

resource "ziti_service" "lan_breakglass" {
  name            = "lan-breakglass"
  configs         = sort([ziti_intercept_v1_config.lan_breakglass.id, ziti_host_v1_config.lan_breakglass.id])
  role_attributes = ["lan-breakglass"]
}

# Two terminators: nuc's router (wired, Repeater 6000 side) and nas's
# (Repeater 3000 AX side), so one side of the mesh may be down.
resource "ziti_service_policy" "lan_breakglass_bind" {
  name          = "lan-breakglass-bind"
  type          = "Bind"
  semantic      = "AnyOf"
  identityroles = sort([local.router["nuc"], local.router["nas"]])
  serviceroles  = ["@${ziti_service.lan_breakglass.id}"]
}

resource "ziti_service_policy" "lan_breakglass_dial" {
  name          = "lan-breakglass-dial"
  type          = "Dial"
  semantic      = "AnyOf"
  identityroles = ["#lan-breakglass"]
  serviceroles  = ["@${ziti_service.lan_breakglass.id}"]
}
