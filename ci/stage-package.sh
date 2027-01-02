#!/usr/bin/env bash
# Assemble an offline release candidate from *all* validated target builds.
# The working tree keeps building from source until the checksums are staged
# for a release. This script has no publishing or network step.
set -euo pipefail
out=$(cd "${1:?directory containing all NIF assets}" && pwd)
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' native/jj_nif/Cargo.toml)
grep -q "version: \"$version\"," mix.exs
manifest=checksum-Elixir.JJ.Internal.Native.Nif.exs
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mix hex.build --output "$work/source.tar" >/dev/null
mkdir "$work/package"
tar -xOf "$work/source.tar" contents.tar.gz | tar -xzf - -C "$work/package"
cd "$work/package"

elixir -e '
  [dir, version] = System.argv()
  native = JSON.decode!(File.read!("compatibility.json"))["native"]
  expected = for target <- native["targets"] do
    "libjj_nif-v#{version}-nif-#{native["nif"]}-#{target}.so.tar.gz"
  end
  found = File.ls!(dir) |> Enum.filter(&String.ends_with?(&1, ".so.tar.gz"))
  if Enum.sort(expected) != Enum.sort(found) do
    raise "NIF asset mismatch. Missing #{inspect(expected -- found)}, unexpected #{inspect(found -- expected)}"
  end
  checksums = for name <- expected, into: %{} do
    data = File.read!(Path.join(dir, name))
    member = name |> String.replace_suffix(".tar.gz", "") |> String.to_charlist()
    bytes = case :erl_tar.extract({:binary, data}, [:compressed, :memory]) do
      {:ok, [{^member, contents}]} -> contents
      _ -> raise "Expected #{name} to contain only #{member}"
    end
    platform = case bytes do
      <<0xCF, 0xFA, 0xED, 0xFE, 0x0100000C::little-32, _::binary>> -> "aarch64-apple-darwin"
      <<0xCF, 0xFA, 0xED, 0xFE, 0x01000007::little-32, _::binary>> -> "x86_64-apple-darwin"
      <<0x7F, "ELF", 2, 1, _::binary-size(12), 183::little-16, _::binary>> -> "aarch64-unknown-linux-gnu"
      <<0x7F, "ELF", 2, 1, _::binary-size(12), 62::little-16, _::binary>> -> "x86_64-unknown-linux-gnu"
      _ -> raise "Unknown binary format in #{name}"
    end
    unless String.ends_with?(name, "-#{platform}.so.tar.gz") do
      raise "#{name} contains a binary for #{platform}"
    end
    {name, "sha256:" <> Base.encode16(:crypto.hash(:sha256, data), case: :lower)}
  end
  IO.puts(inspect(checksums, pretty: true, limit: :infinity))
' "$out" "$version" > "$manifest"
mix hex.build --output "$out/jj-$version.tar"
tar -xOf "$out/jj-$version.tar" contents.tar.gz | tar -xzOf - "$manifest" | cmp - "$manifest"
cp "$manifest" "$out/$manifest"
