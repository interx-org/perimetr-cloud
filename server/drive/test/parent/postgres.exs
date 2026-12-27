# Run explicitly from a parent's isolated Mix test environment after installing priv/schema.sql.
Code.require_file("../support/base.exs", __DIR__)
Code.require_file("../support/data_plane.exs", __DIR__)
Code.require_file("../support/scenarios.exs", __DIR__)

defmodule PerimetrDrive.PostgresTest do
  use DriveQA.Scenarios
  use DriveQA.DataPlane

  defp build_drive do
    repo = Application.fetch_env!(:perimetr_drive, :qa_repo)
    workspace = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    DriveQA.Base.start(repo, workspace)
    PerimetrDrive.new(repo, DriveQA.Base)
  end

  test "expired staged data is inaccessible and cascades on next start", %{drive: d, f: folder} do
    target = {:new, folder, "expired"}
    {:ok, %{id: id}} = D.begin_upload(d, @owner, target, 3)
    {:ok, 3} = D.chunk(d, @owner, id, 0, "abc")
    {:ok, p} = Identity.current_principal(d.repo, @owner)
    params = [p.workspace_id, id]

    :ok =
      D.Postgres.transaction(d.repo, fn q ->
        :ok = D.Postgres.lock(q, p.workspace_id)

        %{num_rows: 1} =
          q.(
            "UPDATE perimetr_drive.uploads SET expires=clock_timestamp() WHERE workspace_id=$1 AND id=$2",
            params
          )

        :ok
      end)

    assert {:error, :not_found} = D.publish(d, @owner, target, 3, id)
    assert {:ok, %{offset: 0}} = D.begin_upload(d, @owner, target, 3)

    assert [] ==
             D.Postgres.transaction(d.repo, fn q ->
               q.(
                 "SELECT 1 FROM perimetr_drive.chunks WHERE workspace_id=$1 AND upload_id=$2",
                 params
               ).rows
             end)
  end

  test "rollback removes both version and head, and nested calls fail closed", %{drive: d, i: id} do
    repo = d.repo
    {:ok, p} = Identity.current_principal(repo, @owner)

    assert {:error, :abort} =
             D.Postgres.transaction(repo, fn tx ->
               :ok = D.Postgres.lock(tx, p.workspace_id)
               {n, :owner} = D.Postgres.node(tx, p, id)
               :ok = D.Postgres.append(tx, p, n, "uncommitted")
               assert {:error, :unavailable} = D.download(d, @owner, id)
               {:error, :abort}
             end)

    assert {:ok, %{version: 1, bytes: "Москва"}} = D.download(d, @owner, id)
    assert {:error, :not_found} = D.download(d, @owner, id, 2)
  end

  test "a writer queued behind a revocation cannot append", %{drive: d, i: id, r: root} do
    repo = d.repo
    {:ok, p} = Identity.current_principal(repo, @owner)
    :ok = D.grant(d, @owner, root, "editor", :write)
    caller = self()
    ok = Identity.current_principal(repo, @editor)

    Identity.put(@editor, fn ->
      Identity.put(@editor, ok)
      send(caller, :resolved)
      ok
    end)

    assert {:ok, writer} =
             D.Postgres.transaction(repo, fn tx ->
               :ok = D.Postgres.lock(tx, p.workspace_id)
               :ok = D.Postgres.share(tx, p, root, "editor", :revoke)
               writer = Task.async(fn -> D.upload_version(d, @editor, id, 1, "late") end)
               assert_receive :resolved, 3000
               assert Task.yield(writer, 100) == nil
               {:ok, writer}
             end)

    assert {:error, :not_found} = Task.await(writer)
    assert {:ok, [%{version: 1}]} = D.versions(d, @owner, id)
  end
end
