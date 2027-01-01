defmodule PerimetrBase.DriveWaiting do
  @moduledoc """
  Edits that the editor has saved here, but that are in no file yet: the Drive did not take
  them, or nobody may publish them now. They go into the file or a copy when their authors
  open it again, or when the owner of the folder does not want to wait. Until then this tells
  who has to do something.
  """
  alias PerimetrBase.{Clients, Drive, DriveDocs, DriveEditor, DriveRecovery}
  alias PerimetrCloud.Office
  alias PerimetrCloud.Office.{Package, Pending, Rooms}
  alias PerimetrDrive, as: D

  # Every save lies here for a moment.
  @moment 60

  @doc "The records with the accounts, clients and number of the file, the oldest first."
  def all do
    now = System.os_time(:second)

    for %{meta: meta, written: written} = head <- Pending.heads(Office.state()),
        now - written > @moment do
      %{
        path: head.path,
        size: head.size,
        written: written,
        file: meta["file"],
        version: meta["version"],
        name: meta["original_name"],
        authors: meta["authors"],
        clients: meta["clients"] || []
      }
    end
  rescue
    # Without the editor there is nothing.
    ArgumentError -> []
  end

  @doc "The files with waiting work of this person, as far as they may still see them."
  def mine(ctx) do
    account = to_string(ctx.user["id"])

    for(%{file: file, authors: authors} <- all(), account in authors, do: file)
    |> Enum.uniq()
    |> Enum.flat_map(fn id ->
      case D.rights(Drive.handle(), ctx.session, id) do
        {:ok, {file, _}} -> [file]
        _ -> []
      end
    end)
  end

  @doc """
  The waiting work of clients in the own folders of an employee, or in one `file`: the
  `node`, the `names` of the authors, and whether they are still `able` to finish it by
  themselves. An open document looks after its records alone. Of a file in the `bin` they can
  only be seen, until it is back.
  """
  def theirs(ctx, file \\ nil) do
    all()
    |> Enum.filter(&(&1.clients != [] and file in [nil, &1.file]))
    |> Enum.group_by(& &1.file)
    |> Enum.flat_map(fn {id, records} ->
      # Who would see it again is told for a file in the bin as well, but only to the owner.
      with {:ok, viewers} <- D.viewers(Drive.handle(), ctx.session, id) do
        case own(ctx, id) do
          {:ok, node} -> show(node, viewers, records, false)
          _ -> show(%{id: id, name: hd(records).name}, viewers, records, true)
        end
      else
        _ -> []
      end
    end)
    |> Enum.sort_by(& &1.written)
  end

  defp own(ctx, id) do
    case D.rights(Drive.handle(), ctx.session, id) do
      {:ok, {%{kind: :file} = node, :owner}} -> {:ok, node}
      _ -> {:error, :not_found}
    end
  end

  defp show(node, viewers, records, bin) do
    held = Rooms.held(node.id)
    able = for %{level: :write, active: true, account_id: account} <- viewers, do: account

    for r <- records, r.path not in held do
      outside = Enum.filter(r.authors, &Clients.outside?/1)

      Map.merge(r, %{
        record: name(r),
        node: node,
        bin: bin,
        names: names(r),
        able: outside -- able == []
      })
    end
  end

  defp name(record), do: Path.basename(record.path, ".pending")
  defp names(record), do: record.authors |> Enum.map(&String.to_integer/1) |> DriveEditor.names()

  @doc "Puts one of `theirs/2` beside its file as a copy, and answers with the file."
  def keep(ctx, record) do
    with %{clients: [_ | _]} = r <- Enum.find(all(), &(name(&1) == record)),
         {:ok, node} <- own(ctx, r.file),
         false <- r.path in Rooms.held(node.id) && {:error, {:editing, names(r)}},
         {:ok, meta, data} <- Pending.read(Office.state(), r.path),
         {:edit, {:ok, parts}} <- {DriveDocs.mode(r.name), Package.parts(meta["ext"], data)},
         left = %{
           submitter: meta["submitter"],
           authors: r.authors,
           version: r.version,
           name: r.name,
           upload: meta["upload"],
           request: Package.request_id(parts),
           asked: true
         },
         {:ok, _} <- DriveRecovery.left(ctx.session, node, left, data) do
      Pending.delete(r.path)
      {:ok, node}
    else
      {:error, _} = error -> error
      nil -> {:error, :not_found}
      _ -> {:error, :unsupported}
    end
  end
end
