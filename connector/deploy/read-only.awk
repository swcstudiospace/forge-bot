# Origin: wanda
# Reads a /proc/PID/mountinfo and exits 0 only if `tree` is a mount there and it, with every mount
# below it, is read-only. Field 5 is the mount point, field 6 its options.
$5 == tree || index($5, tree "/") == 1 {
  if ($5 == tree) mounted = 1
  if ($6 !~ /^ro(,|$)/) writable = 1
}
END { exit (mounted && !writable) ? 0 : 1 }
