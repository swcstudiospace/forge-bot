# Origin: wanda
#
# One guest for one session (docs/GUESTS.md). The host dispatches it and holds a token that can do
# that and no more: it cannot register a job, so it cannot change what is written here.

variable "image" {
  type    = string
  default = "wanda-guest:1"
}

variable "runtime_prefix" {
  type        = string
  default     = "kata-"
  description = "Before the guest kernel's name, this makes the Docker runtime."
}

variable "memory" {
  type        = number
  default     = 2048
  description = "Megabytes."
}

variable "cpu" {
  type        = number
  default     = 2000
  description = "MHz that the scheduler sets aside."
}

job "wanda-guest" {
  namespace = "wanda"
  type      = "batch"

  parameterized {
    meta_required = ["kernel", "session"]
  }

  group "guest" {
    # A guest that is lost is not made again: its work tree would be a new, empty one.
    reschedule {
      attempts  = 0
      unlimited = false
    }

    # One that ends is started again where it is, with the same work tree.
    restart {
      attempts = 2
      delay    = "5s"
      interval = "10m"
      mode     = "fail"
    }

    task "guest" {
      driver = "docker"

      config {
        image   = var.image
        runtime = "${var.runtime_prefix}${NOMAD_META_kernel}"
        command = "/usr/local/bin/wanda-executor"
        args    = ["--hold"]

        # No network. There is no way to ask for one.
        network_mode = "none"

        # What the host starts in a guest is the image's own: nothing in a session can replace it.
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
        cpu    = var.cpu
        memory = var.memory
      }
    }
  }
}
