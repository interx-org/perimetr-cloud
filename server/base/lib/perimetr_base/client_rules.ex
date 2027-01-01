defmodule PerimetrBase.ClientRules do
  @moduledoc false
  # What Base adds when a person of a client works in the Drive, see PerimetrDrive.Outside:
  # how much may come in, who has brought it, and the journal. Everything here runs inside of
  # the transaction of the Drive, so a file and what is noted about it belong together.
  @behaviour PerimetrDrive.Outside
  alias PerimetrBase.{ClientJournal, Clients, DB, DriveEditor, Repo}
  alias PerimetrCloud.Office.Rooms

  @file_size 2 * 1_073_741_824
  # Uploads of one person that wait for their end. They expire an hour after the last part.
  @unfinished 50
  # How far a client may go beyond their space with documents that are open already.
  @reserve 64 * 1_048_576

  def file_size, do: @file_size

  @doc "Whether the client of this person has used up all that may be stored."
  def full?(account), do: beyond?(account, 0)

  @doc "Whether even an open document has to end, with all that was typed until then saved."
  def over?(account), do: beyond?(account, @reserve)

  defp beyond?(account, reserve) do
    {:ok, beyond} =
      DB.read(fn _, _ ->
        %{"quota" => quota, "stored" => stored} = client(account)
        stored >= quota + reserve
      end)

    beyond
  end

  def unfinished, do: @unfinished

  @impl true
  def accept(p, step, bytes) do
    %{"quota" => quota, "stored" => stored, "id" => client} = client(p.account_id)

    # What was sent and is no file yet lies on the disk as well.
    %{"bytes" => coming, "own" => own} =
      DB.one(
        Repo,
        """
        SELECT coalesce(sum(received),0)::bigint AS bytes,
          count(*) FILTER (WHERE account_id=$2) AS own
        FROM perimetr_drive.uploads WHERE workspace_id=$1 AND NOT published
          AND expires > clock_timestamp()
          AND account_id IN (SELECT id::text FROM #{schema()}.people WHERE client_id=$3)
        """,
        [p.workspace_id, p.account_id, client]
      )

    cond do
      step == :begin and bytes > @file_size -> {:error, :file_too_large}
      step == :begin and own >= @unfinished -> {:error, :too_many_uploads}
      stored + coming + bytes > quota -> {:error, :client_full}
      true -> :ok
    end
  end

  @impl true
  def stored(p, node, kind, size, upload) do
    event = %{new: "upload", version: "upload.version", copy: "upload.copy"}
    :ok = note(p, node, event[kind], size)
    :ok = DriveEditor.brought(p, node, upload)
    # The history of the file names whoever has brought it. The editor notes this by itself.
    DriveEditor.attribute(p, node.id, node.version)
  end

  @doc "Counts what a person has brought in, and writes it into the journal."
  def note(p, node, event, size) do
    actor = String.to_integer(p.account_id)
    sql = "UPDATE #{schema()}.clients SET stored=stored+$1 WHERE id=$2"
    client = client(p.account_id)["id"]
    1 = DB.run(Repo, sql, [size, client])

    ClientJournal.add(Repo, event, %{
      actor: actor,
      client: client,
      workspace: p.workspace_id,
      node: node.id,
      name: node.name
    })
  end

  @doc """
  The same for the second author of a save of the editor, whoever has submitted it. Both have
  worked on one version. So it counts once for a client whose people have made it together,
  and in full for each of two clients.
  """
  def helped(p, node, event, size, account) do
    if Clients.outside?(account) do
      same = p.external and client(p.account_id)["id"] == client(account)["id"]
      note(%{p | account_id: account}, node, event, if(same, do: 0, else: size))
    end

    :ok
  end

  @impl true
  def shared(p, node, account, action) do
    if Clients.outside?(account) do
      {event, note} =
        case action do
          {:grant, level} -> {"grant", Atom.to_string(level)}
          :revoke -> {"revoke", nil}
        end

      ClientJournal.add(Repo, event, %{
        actor: String.to_integer(p.account_id),
        person: String.to_integer(account),
        client: client(account)["id"],
        workspace: p.workspace_id,
        node: node.id,
        name: node.name,
        note: note
      })
    end

    Rooms.recheck()
  end

  @impl true
  def moved(p, node, accounts), do: opened(p, "move", node, accounts)

  # The warning before it comes with the pages for employees, this line is there already.
  @impl true
  def returned(p, node, accounts), do: opened(p, "undelete", node, accounts)

  defp opened(p, event, node, accounts) do
    for account <- accounts do
      ClientJournal.add(Repo, event, %{
        actor: String.to_integer(p.account_id),
        person: String.to_integer(account),
        client: client(account)["id"],
        workspace: p.workspace_id,
        node: node.id,
        name: node.name
      })
    end

    Rooms.recheck()
  end

  @impl true
  def seal(text) do
    %{"secret" => secret} = DB.one(Repo, "SELECT secret FROM #{schema()}.installation")
    :crypto.mac(:hmac, :sha256, secret, text) |> Base.url_encode64(padding: false)
  end

  defp client(account) do
    DB.one(
      Repo,
      """
      SELECT c.* FROM #{schema()}.clients c JOIN #{schema()}.people p ON p.client_id=c.id
      WHERE p.id=$1
      """,
      [String.to_integer(account)]
    )
  end

  defp schema, do: DB.clients_schema!(Repo)
end

defmodule PerimetrBase.ClientEdits do
  @moduledoc false
  # The same for what the editor saves. The space of a client is asked when they open a
  # document, and after every save whether they are far beyond it. Then the document goes on
  # only for reading, see Room. What somebody has typed until then is never refused.
  @behaviour PerimetrDrive.Outside
  alias PerimetrBase.ClientRules

  @impl true
  def accept(_, _, _), do: :ok

  @impl true
  def stored(p, node, :copy, size, _), do: ClientRules.note(p, node, "edit.copy", size)
  def stored(p, node, _, size, _), do: ClientRules.note(p, node, "edit", size)

  @impl true
  defdelegate shared(p, node, account, action), to: ClientRules

  @impl true
  defdelegate moved(p, node, accounts), to: ClientRules

  @impl true
  defdelegate returned(p, node, accounts), to: ClientRules

  @impl true
  defdelegate seal(text), to: ClientRules
end
