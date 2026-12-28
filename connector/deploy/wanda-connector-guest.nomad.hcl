# Origin: wanda
#
# The guest in which the connector runs its `work` tools (connector/README.md). It is like Wanda's
# guests (deploy/guests/wanda-guest.nomad.hcl), but it has the connector's work tree at /work and runs
# as that tree's user. The bridge dispatches it and holds a token that cannot register a job, so it
# cannot change what is written here.

variable "image" {
  type = string
}

variable "user" {
  type        = string
  description = "uid:gid of the account whose work tree it is."
}

job "wanda-connector" {
  namespace = "wanda-connector"
  type      = "batch"

  parameterized {
    meta_required = ["kernel", "session"]
  }

  group "guest" {
    # A guest that is lost is not made again here: the bridge dispatches the next one.
    reschedule {
      attempts  = 0
      unlimited = false
    }

    # One that ends is started again where it is.
    restart {
      attempts = 2
      delay    = "5s"
      interval = "10m"
      mode     = "fail"
    }

    volume "tree" {
      type      = "host"
      source    = "wanda-connector-tree"
      read_only = false
    }

    task "guest" {
      driver = "docker"
      user   = var.user

      env {
        HOME = "/tmp"
      }

      volume_mount {
        volume      = "tree"
        destination = "/work"
      }

      config {
        image   = var.image
        runtime = "kata-${NOMAD_META_kernel}"
        command = "/usr/local/bin/wanda-executor"
        args    = ["--hold"]

        # No network. There is no way to ask for one.
        network_mode = "none"

        # What the bridge starts in a guest is the image's own: nothing in a session can replace it.
        readonly_rootfs = true
        mount {
          type   = "tmpfs"
          target = "/tmp"
        }
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges"]
        pids_limit   = 1024
      }

      resources {
        cpu    = 2000
        memory = 2048
      }
    }
  }
}
