Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.ClientFoldersTest do
  @moduledoc """
  What the owner of Base does with the folders of the employees: takes back the rights of
  clients anywhere, and gives the folders of whoever has left to a colleague.
  """
  use ExUnit.Case, async: false
  alias PerimetrBase.{ClientFolders, DB, Drive, Firm, Office, Repo}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  setup %{tmp_dir: dir} do
    schema = Firm.start(dir)
    firm = Firm.staff()
    client = Firm.client("Ромашка", firm.office)
    olga = Firm.person(client, "olga", "Ольга Ким", "Бухгалтер")
    maria = Firm.session(firm.maria)

    t =
      Firm.tree(maria, %{
        "Клиенты" => %{
          "Ромашка" => %{"Счета" => %{"счёт.txt" => "сто"}, "Договор.txt" => "текст"},
          "Премии.txt" => "тайна"
        }
      })

    d = Drive.handle()
    :ok = D.grant(d, maria, t["Счета"], olga.account, :write)
    :ok = D.grant(d, maria, t["Договор.txt"], olga.account, :read)

    Map.merge(firm, %{schema: schema, client: client, olga: olga, session: maria, t: t, d: d})
  end

  defp opened(person) do
    {:ok, found} = DB.read(fn db, _ -> ClientFolders.opened(db, person.id) end)
    found
  end

  defp stranded do
    {:ok, found} = DB.read(fn db, _ -> ClientFolders.stranded(db) end)
    found
  end

  defp transfer(root, to),
    do: Firm.admin(["folders", root, "transfer"], %{"to" => to_string(to), "agree" => "1"})

  test "the owner sees all that is open to a person, and nothing beside it", c do
    # Also what another employee has opened, and what lies in the bin.
    ivan = Firm.session(c.ivan)
    other = Firm.tree(ivan, %{"Иваново" => %{"план.txt" => "x", "Личное.txt" => "y"}})
    :ok = D.grant(c.d, ivan, other["план.txt"], c.olga.account, :write)
    {:ok, _} = D.trash(c.d, c.session, c.t["Договор.txt"], 1)

    assert [plan, contract, bills] = opened(c.olga)
    assert %{path: ["Иваново", "план.txt"], level: :write, kind: :file, removed: false} = plan
    assert plan.owner == %{id: c.ivan.id, name: "Иван Сидоров", active: true, locked: false}
    assert %{path: ["Клиенты", "Ромашка", "Договор.txt"], level: :read, removed: true} = contract
    assert %{path: ["Клиенты", "Ромашка", "Счета"], kind: :folder, id: id} = bills
    assert id == c.t["Счета"]
    for word <- ["Премии", "Личное", "сто"], do: refute(inspect(opened(c.olga)) =~ word)

    # It gives the owner no way to the content: they have no account in the Drive.
    assert {:error, _} = Drive.context(sign_in("root"))
    pavel = Firm.person(c.client, "pavel", "Павел Лис")
    assert opened(pavel) == []
  end

  defp sign_in(login) do
    {:ok, {:login, sid}} =
      DB.transaction(fn db, _ ->
        PerimetrBase.Accounts.login(db, %{"login" => login, "password" => Firm.password()})
      end)

    sid
  end

  test "the owner takes a right back in the folder of any employee, also in the bin", c do
    guest = Firm.outside(c.olga)
    {:ok, file} = D.open_file(c.d, guest, c.t["Договор.txt"])

    revoke = fn person, node, user ->
      Firm.admin(["people", person, "revoke"], %{"node" => node}, user)
    end

    owner = %{"id" => 1, "role" => "owner"}
    maria = %{"id" => c.maria.id, "role" => "employee"}
    assert {:error, :forbidden} = revoke.(c.olga.id, file.id, maria)
    assert {:error, :missing} = revoke.(c.maria.id, file.id, owner)
    # What is not open is not there any more, and nothing else has changed.
    for node <- [c.t["Премии.txt"], "x", nil],
        do: assert({:ok, {:saved, _, _, "right_gone"}} = revoke.(c.olga.id, node, owner))

    assert length(opened(c.olga)) == 2

    assert {:ok, _} = revoke.(c.olga.id, file.id, owner)
    assert {:error, :not_found} = D.read_chunk(c.d, guest, file.id, 1, 0, 1)
    assert [%{id: bills}] = opened(c.olga)

    {:ok, _} = D.trash(c.d, c.session, bills, nil)
    assert {:ok, _} = revoke.(c.olga.id, bills, owner)
    assert opened(c.olga) == []
    {:ok, _} = D.undelete(c.d, c.session, bills)
    assert {:ok, []} = D.list(c.d, guest)
  end

  test "the folder of somebody who left goes to a colleague with all rights as they were", c do
    vera = Firm.employee("vera", "Вера Мак", c.office)
    outsider = Firm.employee("oleg", "Олег Рак", c.elsewhere)
    top = c.t["Клиенты"]
    :ok = D.grant(c.d, c.session, top, c.ivan.account, :read)
    :ok = D.grant(c.d, c.session, top, vera.account, :write)
    [ivan, vera_s] = for p <- [c.ivan, vera], do: Firm.session(p)
    guest = Firm.outside(c.olga)

    # While Мария works here, her folder is hers.
    assert stranded() == []
    assert {:error, {:owner_active, "Мария Петрова"}} = transfer(top, c.ivan.id)

    Firm.employed(c.maria, "0")
    for s <- [guest, ivan, vera_s], do: assert({:ok, []} = D.list(c.d, s))
    assert [%{id: ^top, name: "Клиенты", owner: %{name: "Мария Петрова"}} = found] = stranded()
    assert %{office: "Офис", clients: 1, removed: false} = found
    assert Enum.map(found.heirs, & &1.name) == ["Вера Мак", "Иван Сидоров"]

    for to <- [c.maria.id, outsider.id, c.olga.id, 1, 999],
        do: assert({:error, :invalid} = transfer(top, to))

    assert {:error, :missing} = transfer(c.t["Ромашка"], c.ivan.id)
    assert {:ok, _} = transfer(top, c.ivan.id)

    # Иван has it now, Вера and Ольга have what they had.
    assert {:ok, {_, :owner}} = D.rights(c.d, ivan, top)
    assert {:ok, {_, :write}} = D.rights(c.d, vera_s, top)
    assert {:ok, {_, :write}} = D.rights(c.d, guest, c.t["счёт.txt"])
    assert {:ok, {_, :read}} = D.rights(c.d, guest, c.t["Договор.txt"])
    assert {:error, :not_found} = D.rights(c.d, guest, c.t["Премии.txt"])
    assert {:ok, [_, _]} = D.openings(c.d, ivan, c.olga.account)
    assert {:error, {:owner_active, "Иван Сидоров"}} = transfer(top, vera.id)
    assert {:ok, {:saved, _, _, "folder_given"}} = transfer(top, c.ivan.id)

    # Мария does not get it back, however she returns.
    Firm.employed(c.maria, "1")
    maria = Firm.session(c.maria)
    assert {:ok, []} = D.list(c.d, maria)
    assert {:error, :not_found} = D.stat(c.d, maria, top)
    assert [%{owner: %{name: "Иван Сидоров"}} | _] = opened(c.olga)
  end

  test "nobody gets more by the transfer than they had when the folder was closed", c do
    vera = Firm.employee("vera", "Вера Мак", c.office)
    top = c.t["Клиенты"]
    :ok = D.grant(c.d, c.session, top, vera.account, :write)
    Firm.employed(c.maria, "0")
    # Вера leaves too and comes back, so her shares are gone like always.
    Firm.employed(vera, "0")
    Firm.employed(vera, "1")
    assert {:ok, _} = transfer(top, c.ivan.id)
    assert {:ok, []} = D.list(c.d, Firm.session(vera))

    # A share that ended before the owner left does not come back either.
    second = Firm.tree(Firm.session(c.ivan), %{"Вторая" => %{}})["Вторая"]
    ivan = Firm.session(c.ivan)
    :ok = D.grant(c.d, ivan, second, vera.account, :write)
    Firm.employed(c.ivan, "0")
    Firm.employed(c.ivan, "1")
    assert {:ok, []} = D.list(c.d, Firm.session(vera))
    Firm.employed(c.ivan, "0")
    assert {:ok, _} = transfer(second, vera.id)
    Firm.employed(vera, "0")
    nina = Firm.employee("nina", "Нина Ёж", c.office)
    assert {:ok, _} = transfer(second, nina.id)

    # The same with somebody else as the next owner: Вера worked here all the time.
    Firm.employed(vera, "1")
    third = Firm.tree(Firm.session(nina), %{"Третья" => %{}})["Третья"]
    :ok = D.grant(c.d, Firm.session(nina), third, vera.account, :write)
    for on <- ~w(0 1 0), do: Firm.employed(nina, on)
    Firm.employed(c.ivan, "1")
    assert {:ok, _} = transfer(third, c.ivan.id)
    assert {:error, :not_found} = D.rights(c.d, Firm.session(vera), third)
    assert rows(c, "SELECT * FROM perimetr_drive.grants WHERE root_id='#{second}'") == []

    assert rows(c, "SELECT * FROM #{c.schema}_clients.kept_grants WHERE root_id='#{second}'") ==
             []
  end

  defp rows(_, sql), do: DB.rows(Repo, sql)

  test "a block that is repeated keeps what the first one noted", c do
    top = c.t["Клиенты"]
    :ok = D.grant(c.d, c.session, top, c.ivan.account, :read)
    for _ <- 1..2, do: Firm.employed(c.maria, "0")
    vera = Firm.employee("vera", "Вера Мак", c.office)
    assert {:ok, _} = transfer(top, vera.id)
    assert {:ok, {_, :read}} = D.rights(c.d, Firm.session(c.ivan), top)
  end

  test "a folder also stays behind when its owner moves to another office", c do
    top = c.t["Клиенты"]
    :ok = D.grant(c.d, c.session, top, c.ivan.account, :write)

    move = %{
      "name" => c.maria.name,
      "login" => "maria",
      "role" => "employee",
      "office_ids" => [to_string(c.elsewhere)]
    }

    {:ok, _} =
      DB.transaction(fn db, _ -> Office.save(db, ["employees", c.maria.account], move) end)

    assert {:ok, []} = D.list(c.d, Firm.outside(c.olga))
    vera = Firm.employee("vera", "Вера Мак", c.office)
    assert {:ok, _} = transfer(top, vera.id)
    assert {:ok, {_, :write}} = D.rights(c.d, Firm.session(c.ivan), top)
    assert {:ok, []} = D.list(c.d, Firm.session(c.maria))
  end

  test "a name that the colleague has already gets a number, without the name of anybody", c do
    ivan = Firm.session(c.ivan)
    Firm.tree(ivan, %{"клиенты" => %{}, "Клиенты (2)" => %{}})
    Firm.employed(c.maria, "0")
    assert {:ok, _} = transfer(c.t["Клиенты"], c.ivan.id)
    assert {:ok, {%{name: "Клиенты (3)"}, :owner}} = D.rights(c.d, ivan, c.t["Клиенты"])
  end

  test "a folder in the bin can be given too, and stays there", c do
    {:ok, _} = D.trash(c.d, c.session, c.t["Клиенты"], nil)
    Firm.employed(c.maria, "0")
    assert [%{removed: true}] = stranded()
    assert {:ok, _} = transfer(c.t["Клиенты"], c.ivan.id)
    ivan = Firm.session(c.ivan)
    assert {:ok, []} = D.list(c.d, ivan)
    assert {:ok, [%{id: id}]} = D.bin(c.d, ivan)
    assert {:ok, []} = D.list(c.d, Firm.outside(c.olga))
    assert {:ok, %{viewers: [%{account_id: olga}]}} = D.undelete(c.d, ivan, id)
    assert olga == c.olga.account
  end

  test "an upload that was going on is neither lost nor taken over", c do
    vera = Firm.employee("vera", "Вера Мак", c.office)
    :ok = D.grant(c.d, c.session, c.t["Клиенты"], vera.account, :write)
    guest = Firm.outside(c.olga)
    data = :crypto.strong_rand_bytes(1_500_000)
    <<one::binary-size(1_048_576), two::binary>> = data
    size = byte_size(data)

    begun =
      for {s, name} <- [
            {guest, "гость.bin"},
            {Firm.session(vera), "вера.bin"},
            {c.session, "мария.bin"}
          ] do
        target = {:new, c.t["Счета"], name}
        {:ok, %{id: id}} = D.begin_upload(c.d, s, target, size, :fresh)
        {:ok, next} = D.chunk(c.d, s, id, 0, one)
        {s, target, id, next}
      end

    Firm.employed(c.maria, "0")
    for {s, _, id, next} <- begun, do: assert({:error, _} = D.chunk(c.d, s, id, next, two))
    assert {:ok, _} = transfer(c.t["Клиенты"], c.ivan.id)

    [guest_up, vera_up, {gone, target, id, next}] = begun

    for {s, target, id, next} <- [guest_up, vera_up] do
      assert {:ok, ^size} = D.chunk(c.d, s, id, next, two)
      assert {:ok, %{id: file}} = D.publish(c.d, s, target, size, id)
      assert {:ok, _} = D.open_file(c.d, s, file)
    end

    assert {:error, _} = D.chunk(c.d, gone, id, next, two)
    ivan = Firm.session(c.ivan)
    assert {:error, _} = D.publish(c.d, ivan, target, size, id)
  end

  test "transfers and uploads at the same time never leave a folder half given", c do
    top = c.t["Клиенты"]
    guest = Firm.outside(c.olga)
    Firm.employed(c.maria, "0")

    uploads =
      for n <- 1..20 do
        Task.async(fn -> D.upload(c.d, guest, c.t["Счета"], "#{n}.txt", "x") end)
      end

    assert {:ok, _} = transfer(top, c.ivan.id)
    results = Task.await_many(uploads, 60_000)
    # Before the transfer the folder is not there, and after it everything is as it was.
    assert Enum.all?(results, &(match?({:ok, _}, &1) or &1 == {:error, :not_found}))
    {:ok, nodes} = D.list(c.d, Firm.session(c.ivan), c.t["Счета"])
    assert length(nodes) == 1 + Enum.count(results, &match?({:ok, _}, &1))
  end
end
