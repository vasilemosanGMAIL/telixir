# Used by "mix format"
[
  # StreamData is test-only, so its formatter config can't be imported in :dev.
  locals_without_parens: [all: :*, check: 1, check: 2, property: 1, property: 2],
  inputs: ["{mix,.formatter}.exs", "{config,lib,scripts,test}/**/*.{ex,exs}"]
]
