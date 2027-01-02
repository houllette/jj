defmodule JJ.Internal.Decode do
  @moduledoc false

  alias JJ.{Bookmark, ChangeId, CommitId, OperationId, Revision}
  alias JJ.Internal.Result

  @doc "Preserves the unpeeled object and the destination of symbolic Git refs."
  @spec git_target(String.t(), CommitId.t(), String.t()) :: JJ.Git.Export.target()
  def git_target("commit", id, ""), do: id
  def git_target(type, id, ""), do: {:object, type, id.value}
  def git_target(_, id, sym), do: {:symbolic, sym, id.value}

  @doc "Validates bounded native rows or newline-terminated CLI records."
  @spec records(binary() | [map()], pos_integer(), atom(), (map() -> term())) ::
          {:ok, list()} | {:error, JJ.Error.t()}
  def records(data, limit, action, decode) do
    decode_lines(data, limit, action, decode, [])
  rescue
    _ in [
      MatchError,
      BadMapError,
      KeyError,
      ArgumentError,
      FunctionClauseError,
      Protocol.UndefinedError
    ] ->
      Result.error(action, :decode_failed, :decode)
  catch
    :unsupported_path_encoding -> Result.error(action, :unsupported_path_encoding, :decode)
  end

  defp decode_lines(done, _, _, _, acc) when done in ["", []], do: {:ok, Enum.reverse(acc)}
  defp decode_lines(_, 0, action, _, _), do: Result.error(action, :output_limit, :decode)

  defp decode_lines([row | rest], limit, action, decode, acc) do
    object = Map.new(row, fn {key, value} -> {Atom.to_string(key), value} end)
    decode_lines(rest, limit - 1, action, decode, [decode.(object) | acc])
  end

  defp decode_lines(data, limit, action, decode, acc) do
    [line, rest] = :binary.split(data, "\n")
    {:ok, %{} = object} = JSON.decode(line)
    decode_lines(rest, limit - 1, action, decode, [decode.(object) | acc])
  end

  @doc "Builds a revision only when all required evidence is present and consistent."
  @spec revision!(map(), OperationId.t()) :: Revision.t()
  def revision!(object, operation) do
    %{
      "id" => id,
      "change" => change,
      "parents" => parents,
      "conflict" => conflict,
      "paths" => paths,
      "author" => author,
      "summary" => summary,
      "bookmarks" => names,
      "hidden" => hidden,
      "empty" => empty,
      "divergent" => divergent,
      "immutable" => immutable
    } = object

    {:ok, change_id} = ChangeId.parse(change)
    true = is_binary(author) and is_binary(summary) and is_list(parents)
    true = id == String.duplicate("0", 40) == (parents == [])
    true = id not in parents and Enum.uniq(parents) == parents
    true = is_list(names) and Enum.all?(names, &Result.text?/1)
    true = Enum.all?([hidden, empty, divergent, immutable, conflict], &is_boolean/1)
    true = is_list(paths) and conflict == (paths != []) and Enum.uniq(paths) == paths
    Enum.each(paths, &path!/1)

    %Revision{
      operation: operation,
      commit_id: commit!(id),
      change_id: change_id,
      parent_ids: Enum.map(parents, &commit!/1),
      conflicted?: conflict,
      conflict_paths: paths,
      summary: summary,
      author: author,
      bookmarks: names,
      empty?: empty,
      hidden?: hidden,
      divergent?: divergent,
      immutable?: immutable
    }
  end

  defp path!(path) do
    if not Result.text?(path) or String.contains?(path, "\uFFFD"),
      do: throw(:unsupported_path_encoding)

    false = Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."]))
  end

  @doc "Decodes one bookmark without collapsing deleted or divergent sides."
  @spec bookmark!(map(), OperationId.t()) :: Bookmark.t()
  def bookmark!(object, operation) do
    struct!(Bookmark, ref_fields!(object, operation))
  end

  @doc "Decodes a tag with its peeled targets, independently from bookmarks."
  @spec tag!(map(), OperationId.t()) :: JJ.Git.Tag.t()
  def tag!(object, operation) do
    struct!(JJ.Git.Tag, ref_fields!(object, operation))
  end

  defp ref_fields!(object, operation) do
    %{
      "name" => name,
      "remote" => remote,
      "present" => present,
      "conflict" => conflict,
      "tracked" => tracked,
      "targets" => targets,
      "removed" => removed
    } = object

    true = Result.text?(name) and (is_nil(remote) or Result.text?(remote))
    true = is_boolean(tracked) and is_list(targets) and is_list(removed)
    state = ref_state(present, conflict, targets, removed)

    %{
      operation: operation,
      name: name,
      remote: remote,
      state: state,
      tracked?: tracked,
      targets: Enum.map(targets, &side!/1),
      removed_targets: Enum.map(removed, &side!/1)
    }
  end

  defp ref_state(false, false, [""], []), do: :absent
  defp ref_state(true, false, [id], []) when id != "", do: :normal

  defp ref_state(true, true, [_, _ | _] = added, [_ | _] = removed)
       when length(added) == length(removed) + 1,
       do: :divergent

  defp side!(""), do: nil
  defp side!(value), do: commit!(value)

  @doc "Validates a single operation with full scoped IDs and its writer marker."
  @spec operation(binary() | [map()], JJ.Repository.t()) :: {:ok, map()} | {:error, JJ.Error.t()}
  def operation(output, repo) do
    decode = fn %{"id" => raw, "user" => user, "parents" => parents}
                when is_binary(user) and is_list(parents) ->
      true = raw == String.duplicate("0", 128) == (parents == [])
      true = raw not in parents and Enum.uniq(parents) == parents
      %{id: op!(raw, repo), user: user, parents: Enum.map(parents, &op!(&1, repo))}
    end

    case records(output, 1, :operation, decode) do
      {:ok, [result]} -> {:ok, result}
      _ -> Result.error(:operation, :decode_failed, :decode)
    end
  end

  @doc "Converts an exact object ID or fails the enclosing record decoder."
  @spec commit!(String.t()) :: CommitId.t()
  def commit!(value) do
    {:ok, id} = CommitId.parse(value)
    id
  end

  defp op!(value, repo) do
    {:ok, id} = OperationId.parse(repo, value)
    id
  end
end
