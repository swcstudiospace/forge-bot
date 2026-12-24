# Origin: wanda
# What the host's token can do (docs/GUESTS.md): find, dispatch and attach to guests. It cannot
# register or stop a job.
namespace "wanda" {
  capabilities = ["list-jobs", "read-job", "dispatch-job", "alloc-exec"]
}
