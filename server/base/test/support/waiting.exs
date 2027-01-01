Code.require_file("../cloud/office_fixtures.exs", __DIR__)

defmodule PerimetrBase.Waiting do
  @moduledoc "Work of the editor that is in no file yet, with as much of the editor as it needs."
  import ExUnit.Callbacks
  alias PerimetrCloud.Office
  alias PerimetrCloud.Office.{Package, Pending}
  alias PerimetrCloud.OfficeFixtures

  def start(dir) do
    state = Path.join(dir, "docs")
    File.mkdir_p!(state)
    File.chmod!(state, 0o700)
    Pending.prepare!(state)
    before = :persistent_term.get(Office, nil)
    :persistent_term.put(Office, %{state: state})

    on_exit(fn ->
      if before, do: :persistent_term.put(Office, before), else: :persistent_term.erase(Office)
    end)

    state
  end

  @doc "A record for version 1 of a file, old enough to be shown. Answers with its path."
  def put(state, file, authors, clients, text) do
    data = OfficeFixtures.docx(text)
    {:ok, parts} = Package.parts("docx", data)

    export = %{
      authors: authors,
      submitter: hd(authors),
      file: file.id,
      version: 1,
      ext: "docx",
      upload: nil,
      name: file.name,
      clients: clients
    }

    {:ok, path} = Pending.write(state, export, data, parts)
    File.touch!(path, System.os_time(:second) - 120)
    path
  end

  @doc "Stands for the open document of this file, which looks after these records itself."
  def hold(file, paths) do
    name = Office.Registry
    unless Process.whereis(name), do: start_supervised!({Registry, keys: :unique, name: name})
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(name, {:file, file}, nil)
         send(test, :held)
         answer(paths)
       end},
      id: :open_document
    )

    receive do: (:held -> :ok)
  end

  def let_go, do: stop_supervised!(:open_document)

  defp answer(paths) do
    receive do
      {:"$gen_call", from, :held} -> GenServer.reply(from, paths)
      {:"$gen_call", from, _} -> GenServer.reply(from, :ok)
    end

    answer(paths)
  end
end
