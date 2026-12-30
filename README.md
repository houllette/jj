# ExJujutsu

ExJujutsu is the starting point for an Elixir library that will expose
repository and revision operations backed by the [Jujutsu CLI][jujutsu].
The initial skeleton exposes `ExJujutsu.executable/0` to locate `jj` on
`PATH`. Command wrappers will be added as the API takes shape.

[jujutsu]: https://jj-vcs.github.io/jj/latest/

## Development

Use Elixir 1.20 and Erlang/OTP 29 to match CI.

```sh
mix deps.get
mix test
mix plumbline.ci
```

Plumbline enforces the Type checked standard and a 100% line coverage floor.
The standard includes formatting, warning-free compilation, strict Credo,
Doctor documentation and typespec coverage, and Dialyzer. The first Dialyzer
run builds its persistent lookup tables and takes longer than later runs.
