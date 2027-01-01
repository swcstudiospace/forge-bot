# Origin: wanda
# Reads the bridge's /proc/PID/mountinfo, and exits 0 only if `tree` is a read-only mount there,
# every mount below it is read-only too, and no other writable mount shows the same files.
# `covered` lists the folders that the unit lays an empty file system over, under which a listed
# mount cannot be reached. Mountinfo writes a space and the like as an octal escape; install.sh
# accepts no tree with such a character, so `tree` is compared as it stands.
# Fields: 3 the device, 4 the folder of the device that is mounted, 5 the mount point, 6 options.
function within(path, folder) { return path == folder || folder == "/" || index(path, folder "/") == 1 }
function hidden(path,   i, count, list) {
  count = split(covered, list, " ")
  for (i = 1; i <= count; i++) if (within(path, list[i])) return 1
  return 0
}
{ device[NR] = $3; folder[NR] = $4; point[NR] = $5; writable[NR] = ($6 !~ /^ro(,|$)/) }
$5 == tree { at = NR }
END {
  if (!at) exit 1
  for (i = 1; i <= NR; i++) {
    if (!writable[i]) continue
    if (within(point[i], tree)) exit 1
    same = device[i] == device[at] && (within(folder[i], folder[at]) || within(folder[at], folder[i]))
    if (same && !hidden(point[i])) exit 1
  }
  exit 0
}
