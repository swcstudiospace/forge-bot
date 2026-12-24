# Origin: wanda
# A single node that is both the server and the client, on this machine only.
datacenter = "wanda"
data_dir   = "/var/lib/wanda-nomad"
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

  # A guest that has ended leaves its work tree until its job is collected, and the host cannot
  # empty it: nothing runs there any more. Collected soon, it does not fill the disk for the others.
  job_gc_threshold = "10m"
}

client {
  enabled           = true
  network_interface = "lo"
}

acl {
  enabled = true
}

# Both sides show a certificate. Only what holds one signed by this machine's own authority can talk to
# the API at all, so no other local process can take the first token, and none can pose as Nomad and
# be handed the host's.
tls {
  http = true
  rpc  = true

  ca_file   = "/etc/wanda/tls/nomad-agent-ca.pem"
  cert_file = "/etc/wanda/tls/global-server-nomad.pem"
  key_file  = "/etc/wanda/tls/global-server-nomad-key.pem"

  verify_server_hostname = true
  verify_https_client    = true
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
