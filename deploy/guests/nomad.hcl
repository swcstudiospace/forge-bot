# Origin: forge
# A single node that is both the server and the client, on this machine only.
datacenter = "forge"
data_dir   = "/var/lib/forge-nomad"
bind_addr  = "127.0.0.1"

disable_update_check = true

advertise {
  http = "127.0.0.1"
  rpc  = "127.0.0.1"
  serf = "127.0.0.1"
}

server {
  enabled          = true
  bootstrap_expect = 1
}

client {
  enabled           = true
  network_interface = "lo"
}

acl {
  enabled = true
}

ui {
  enabled = false
}

plugin "docker" {
  config {
    # Guests run in machines of their own, or not at all.
    allow_runtimes   = ["kata-asterinas", "kata-linux"]
    allow_privileged = false

    volumes {
      enabled = false
    }

    # The guest image is built here and comes from no registry.
    gc {
      image = false
    }
  }
}
