# Origin: wanda
# Credo's default checks, all of them in strict mode. //host:credo_test passes its own file list.
%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{included: ["host/lib/"]},
      # A file that takes longer than this to parse is left unchecked, and 5 s is tight on CI.
      parse_timeout: 60_000
    }
  ]
}
