defmodule PerimetrBase.DrivePreview do
  @moduledoc false
  alias PerimetrBase.{Drive, DriveRender}
  alias PerimetrDrive, as: D

  @max_size 12 * 1_048_576

  def load(session, id, expected, render \\ &DriveRender.render/2)

  def load(%{session: session, user: %{"id" => employee}}, id, expected, render) do
    PerimetrBase.DriveSlots.run(:preview, employee, fn ->
      preview(session, id, expected, render)
    end)
  end

  def load(session, id, expected, render) do
    with "web:" <> scoped <- session,
         [_, sid] <- String.split(scoped, ":", parts: 2),
         {:ok, %{session: ^session} = ctx} <- Drive.context(sid) do
      load(ctx, id, expected, render)
    else
      _ -> {:error, :forbidden}
    end
  end

  defp preview(session, id, expected, render) do
    d = Drive.handle()

    # Drive opens a separate transaction per call. Only the version is pinned,
    # never the reader's permission or a database connection.
    with true <- D.Input.node_id?(id) and expected in 1..2_147_483_647,
         {:ok, file} <- latest(d, session, id, expected),
         code when not is_nil(code) <- DriveRender.format(file.name),
         :ok <- size(file.size),
         {:ok, bytes} <- read(d, session, file, 0, []),
         {:ok, pages} <- render.(code, bytes),
         {:ok, current} <- latest(d, session, id, expected) do
      {:ok, current, pages}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  defp latest(d, session, id, expected) do
    case D.open_file(d, session, id, :latest) do
      {:ok, %{version: ^expected}} = result -> result
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  defp size(n) when n > @max_size, do: {:error, :too_large}
  defp size(n) when n in 1..@max_size, do: :ok
  defp size(_), do: {:error, :invalid_input}

  defp read(_, _, %{size: size}, size, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp read(d, session, file, offset, acc) do
    count = min(D.block_size(), file.size - offset)

    case D.read_chunk(d, session, file.id, file.version, offset, count) do
      {:ok, bytes} when byte_size(bytes) == count ->
        read(d, session, file, offset + count, [bytes | acc])

      {:ok, _} ->
        {:error, :unavailable}

      error ->
        error
    end
  end
end
