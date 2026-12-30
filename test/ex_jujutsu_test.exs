defmodule ExJujutsuTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    original_path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", original_path) end)
    System.put_env("PATH", directory)
    :ok
  end

  test "finds jj on PATH", %{tmp_dir: directory} do
    executable = Path.join(directory, "jj")
    File.write!(executable, "#!/bin/sh\n")
    File.chmod!(executable, 0o755)

    assert ExJujutsu.executable() == executable
  end

  test "returns nil when jj is unavailable" do
    assert ExJujutsu.executable() == nil
  end
end
