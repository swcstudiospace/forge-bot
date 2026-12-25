# Origin: wanda
# Credo's default checks, all of them in strict mode. Each credo_test passes its own file list.
%{
  configs: [
    %{
      name: "default",
      strict: true,
      # A file that takes longer than this to parse is left unchecked, and 5 s is tight on CI.
      parse_timeout: 60_000
    }
  ]
}
