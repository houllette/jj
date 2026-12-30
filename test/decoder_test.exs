defmodule JJ.DecoderTest do
  use ExUnit.Case, async: true

  alias JJ.Internal.Decode
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir
  @record %{
    "id" => "088aedeb22c0f4e7acf17a329a577aacc90c652f",
    "change" => "kvptwzqwwuullpuqvnulrkwulsxkzwvv",
    "parents" => ["ca8a047c20fa48c72e06f81fa477f51cf226cf0f"],
    "conflict" => true,
    "paths" => ["-file \n雪"],
    "author" => "Fixture",
    "summary" => "B1",
    "bookmarks" => ["source"],
    "hidden" => false,
    "empty" => false,
    "divergent" => false,
    "immutable" => false
  }

  test "unknown JSON fields are harmless, while every required field and frame boundary matters",
       %{tmp_dir: dir} do
    repo = F.repo(dir)
    {:ok, op} = JJ.Operation.current(repo)
    decode = &Decode.records(&1, 1, :query, fn row -> Decode.revision!(row, op) end)
    assert {:ok, [revision]} = decode.(frame(Map.put(@record, "future", %{"extra" => true})))
    assert revision.commit_id.value == @record["id"]
    assert revision.conflict_paths == ["-file \n雪"]

    for key <- Map.keys(@record) do
      assert {:error, %{category: :decode_failed}} = decode.(frame(Map.delete(@record, key)))
    end

    for broken <- [
          "not JSON\n",
          "{}\n",
          "\n",
          "[]\n",
          JSON.encode!(@record),
          frame(%{@record | "conflict" => false}),
          frame(%{@record | "parents" => ["abad"]}),
          frame(%{@record | "parents" => []}),
          frame(%{@record | "parents" => [@record["id"]]}),
          frame(%{@record | "paths" => ["../outside"]}),
          frame(%{@record | "paths" => ["path", "path"]}),
          frame(%{@record | "author" => nil}),
          frame(%{@record | "id" => "aaa"})
        ] do
      assert {:error, %{category: :decode_failed}} = decode.(broken)
    end

    assert {:error, %{category: :unsupported_path_encoding}} =
             decode.(frame(%{@record | "paths" => ["\uFFFD"]}))

    assert {:error, %{category: :output_limit}} = decode.(frame(@record) <> frame(@record))
    assert {:error, %{category: :decode_failed}} = Decode.operation("", repo)

    assert {:error, %{category: :decode_failed}} =
             Decode.operation(frame(%{"id" => op.value}), repo)
  end

  test "unsupported ref states cannot be reinterpreted as a single clean target" do
    row = %{
      "name" => "a",
      "remote" => nil,
      "present" => true,
      "conflict" => true,
      "tracked" => false,
      "targets" => [@record["id"], ""],
      "removed" => @record["parents"]
    }

    decode =
      &Decode.records(frame(&1), 1, :bookmarks, fn record -> Decode.bookmark!(record, nil) end)

    assert {:ok, [%{state: :divergent, targets: [_, nil]}]} = decode.(row)
    assert {:error, %{category: :decode_failed}} = decode.(%{row | "conflict" => false})
    assert {:error, %{category: :decode_failed}} = decode.(%{row | "removed" => ["", ""]})
    assert {:error, %{category: :decode_failed}} = decode.(Map.delete(row, "targets"))
  end

  defp frame(record), do: JSON.encode!(record) <> "\n"
end
