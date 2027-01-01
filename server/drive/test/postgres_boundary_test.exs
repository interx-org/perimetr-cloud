defmodule PerimetrDrive.PostgresBoundaryTest do
  use ExUnit.Case
  alias PerimetrDrive, as: Drive

  test "default backend uses the injected repo and rejects ambient transactions" do
    assert %Drive{repo: __MODULE__, store: Drive.Postgres} = Drive.new(__MODULE__, DriveQA.Base)

    assert {:error, :unavailable} =
             Drive.Postgres.transaction(__MODULE__, fn _ -> flunk("ran nested") end)
  end

  def in_transaction?, do: true

  test "schema limits payloads and protects the module namespace" do
    ddl = File.read!(Path.expand("../priv/schema.sql", __DIR__))
    assert ddl =~ "REVOKE ALL ON SCHEMA perimetr_drive FROM PUBLIC"
    assert ddl =~ "REVOKE ALL ON ALL TABLES IN SCHEMA perimetr_drive FROM PUBLIC"
    assert ddl =~ "octet_length(payload) <= 1048576"
    assert ddl =~ "PRIMARY KEY (workspace_id, file_id, version)"
  end

  test "SQL passes values separately and scopes and bounds visible metadata" do
    p = %{workspace_id: "qa_space", account_id: "qa_user", external: false}
    id = String.duplicate("b", 32)

    n = %{
      id: id,
      root_id: String.duplicate("a", 32),
      parent_id: String.duplicate("a", 32),
      name: "a'%.txt",
      version: 1,
      link: nil,
      kind: :file
    }

    query = fn sql, params ->
      send(self(), {:sql, sql, params})
      %{num_rows: 1, rows: [[id, n.root_id, n.parent_id, n.name, 1, nil, nil, "read"]]}
    end

    assert {^n, :read} = Drive.Postgres.node(query, p, id)
    assert_received {:sql, lookup, ["qa_space", "qa_user", ^id]}
    assert lookup =~ "r.owner_id = $2"
    assert lookup =~ "g.account_id = $2"
    assert lookup =~ "n.workspace_id = $1"
    assert [^n] = Drive.Postgres.page(query, p, {:search, "'_%"}, "")
    assert_received {:sql, search, ["qa_space", "qa_user", "", "'_%"]}
    assert search =~ "strpos(n.name_key, $4)"
    assert search =~ "LIMIT 50"
    refute search =~ "payload"
    refute search =~ "'_%"
    assert :ok = Drive.Postgres.insert(query, p, n, <<255>>)

    assert_received {:sql, insert,
                     ["qa_space", ^id, _, _, nil, "a'%.txt", "a'%.txt", "", 1, nil, nil]}

    assert insert =~ "INSERT INTO perimetr_drive.nodes"
    refute insert =~ n.name
    assert_received {:sql, version, ["qa_space", ^id, 1, <<255>>]}
    assert version =~ "INSERT INTO perimetr_drive.versions"

    assert :stale =
             Drive.Postgres.append(
               fn sql, params ->
                 assert sql =~ "AND head = $3"
                 assert ["qa_space", ^id, 1, "новый"] = params
                 %{num_rows: 0}
               end,
               p,
               n,
               "Новый"
             )
  end

  test "password reset clears only the account's devices and locks across organization offices" do
    query = fn sql, args -> send(self(), {sql, args}) end
    assert :ok = Drive.Postgres.revoke_devices!(query, "qa_test_ab", "7")

    assert_received {devices, ["qa_test_ab_", "7"]}
    assert_received {locks, ["qa_test_ab_", "7"]}

    for {table, sql} <- [{"devices", devices}, {"locks", locks}] do
      assert sql =~ "DELETE FROM perimetr_drive." <> table
      assert sql =~ "account_id=$2"
      assert_office_scope(sql)
    end

    refute_received {_, _}

    assert_raise RuntimeError, fn ->
      Drive.Postgres.revoke_devices!(
        fn sql, _ -> if sql =~ "perimetr_drive.locks", do: raise("lock cleanup failed") end,
        "qa_test_ab",
        "7"
      )
    end
  end

  defp assert_office_scope(sql) do
    assert sql =~ "starts_with(workspace_id,$1)"
    assert sql =~ "substr(workspace_id,length($1)+1) ~ '^[1-9][0-9]*$'"
  end

  test "membership and recovery cleanup target exact workspaces and propagate failures" do
    query = fn sql, args ->
      send(self(), {sql, args})
      %{num_rows: 0}
    end

    assert :ok = Drive.Postgres.revoke_member!(query, "qa_test_ab_2", "7")

    for table <- ["grants", "devices", "locks"] do
      assert_received {sql, ["qa_test_ab_2", "7"]}
      assert sql =~ "DELETE FROM perimetr_drive." <> table
      assert sql =~ "workspace_id=$1"
      assert sql =~ "account_id=$2"
      assert sql =~ "owner_id=$2"
    end

    assert :ok = Drive.Postgres.recover!(query, "qa_test_ab")

    for table <- ["grants", "devices", "locks"] do
      assert_received {sql, ["qa_test_ab_"]}
      assert sql =~ "DELETE FROM perimetr_drive." <> table
      assert_office_scope(sql)
    end

    assert_raise RuntimeError, fn ->
      Drive.Postgres.recover!(fn _, _ -> raise "missing fixture" end, "qa_test_ab")
    end
  end

  test "path and tombstone operations stay qualified, indexed and parameterized" do
    p = %{workspace_id: "space", account_id: "actor", external: false}

    q = fn sql, params ->
      send(self(), {sql, params})
      %{num_rows: 1, rows: []}
    end

    assert nil == Drive.Postgres.child(q, p, "folder", "Ёлка")
    assert_received {lookup, ["space", "actor", "folder", "ёлка"]}
    assert lookup =~ "n.parent_id=$3 AND n.name_key=$4"
    assert lookup =~ "NOT n.removed"
    assert :ok == Drive.Postgres.remove(q, p, %{id: "file"})
    assert_received {remove, ["space", "file"]}
    assert remove =~ "UPDATE perimetr_drive.nodes SET removed=true"
    assert_received {unlock, ["space", "file"]}
    assert unlock =~ "DELETE FROM perimetr_drive.locks"
    refute_received {_, _}
  end

  defmodule Broken do
    def lock(_, _), do: raise(Process.get(:failure))
    def transaction(_, fun), do: fun.(nil)
  end

  test "only a lack of space is told apart from other failures of the database" do
    DriveQA.Base.start(:repo, "space")
    d = %{Drive.new(:repo, DriveQA.Base) | store: Broken}

    for row <- [
          {:disk_full, "could not extend file", :no_space},
          {:internal_error, "could not extend file: Disk quota exceeded", :no_space},
          {:io_error, "could not read block", :unavailable},
          # PostgreSQL died, perhaps during the commit: the result is unknown.
          {:disk_full, "could not write to file pg_wal/x", :unavailable, "PANIC"},
          {:internal_error, "something else", :unavailable}
        ] do
      {code, text, reason, severity} =
        if tuple_size(row) == 4, do: row, else: Tuple.insert_at(row, 3, "ERROR")

      postgres = %{code: code, message: text, severity: severity}
      Process.put(:failure, %DriveQA.Failure{postgres: postgres})
      assert {:error, ^reason} = Drive.create_folder(d, "qa-one", nil, "x")
    end

    Process.put(:failure, "no database")
    assert {:error, :unavailable} = Drive.create_folder(d, "qa-one", nil, "x")
  end
end
