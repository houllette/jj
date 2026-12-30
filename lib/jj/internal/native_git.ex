defmodule JJ.Internal.NativeGit do
  @moduledoc false

  alias JJ.{CommitId, Repository}
  alias JJ.Internal.{Commands, Result}

  @format "%(refname)%00%(objectname)%00%(objecttype)%00%(symref)"

  @doc "Reads ordinary Git refs and object types, excluding jj retention refs."
  @spec snapshot(Repository.t()) :: JJ.result(JJ.Git.Export.refs())
  def snapshot(repo) do
    args = [
      "for-each-ref",
      "--exclude=refs/jj",
      "--count=#{repo.max_records + 1}",
      "--format=" <> @format
    ]

    with {:ok, bytes} <- Commands.git(repo, args, :git_refs) do
      decode(bytes, repo.max_records, %{})
    end
  end

  defp decode("", _, acc), do: {:ok, acc}
  defp decode(_, 0, _), do: Result.error(:git_refs, :output_limit, :decode)

  defp decode(bytes, remaining, acc) do
    with [line, rest] <- :binary.split(bytes, "\n"),
         [<<"refs/", _::binary>> = name, oid, type, sym] <- :binary.split(line, <<0>>, [:global]),
         false <- Map.has_key?(acc, name),
         {:ok, id} <- CommitId.parse(oid),
         true <- type in ~w(commit blob tree tag) do
      if String.valid?(name) and String.valid?(sym) do
        decode(rest, remaining - 1, Map.put(acc, name, target(type, id, sym)))
      else
        Result.error(:git_refs, :unsupported_path_encoding, :decode)
      end
    else
      _ -> Result.error(:git_refs, :decode_failed, :decode)
    end
  end

  defp target("commit", id, ""), do: id
  defp target(type, id, ""), do: {:object, type, id.value}
  defp target(_, id, sym), do: {:symbolic, sym, id.value}
end
