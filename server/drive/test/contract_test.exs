defmodule PerimetrDrive.ContractTest do
  use ExUnit.Case
  alias DriveQA.Base
  alias PerimetrDrive, as: Drive
  @consumer Code.eval_file("fixtures/consumer.exs", __DIR__) |> elem(0)

  setup do
    Base.start(:injected, "space")
    :ok
  end

  test "provider exports the exact consumer contract" do
    assert Base.interface() == @consumer.required_interface
    assert Drive.interface() == @consumer.required_interface

    assert Enum.sort(Drive.Base.behaviour_info(:callbacks)) ==
             [active_account: 3, current_principal: 2, interface: 0]

    {session, space, id} = @consumer.actor

    assert {:ok, %{workspace_id: ^space, account_id: ^id, active: true, member: true}} =
             Base.current_principal(:injected, session)

    {space, id} = @consumer.recipient

    assert {:ok, %{workspace_id: ^space, account_id: ^id, active: true, member: true}} =
             Base.active_account(:injected, space, id)
  end

  test "missing Base never falls back to an account ID or anonymous access" do
    d = %{Drive.new(DriveQA.Memory.start(), nil) | store: DriveQA.Memory}
    assert {:error, :unavailable} = Drive.create_folder(d, "owner", nil, "QA")
    assert {:error, :unauthorized} = Drive.list(d, nil)
  end

  test "consumer fails closed on drift and malformed identities" do
    repo = DriveQA.Memory.start()
    Base.put(:repo, repo)
    d = %{Drive.new(repo, Base) | store: DriveQA.Memory}

    for token <- @consumer.denied_sessions ++ [nil, %{account_id: "owner", role: :admin}] do
      assert {:error, :unauthorized} = Drive.list(d, token)
    end

    {:ok, root} = Drive.create_folder(d, "qa-one", nil, "QA")

    for id <- @consumer.denied_recipients do
      assert {:error, :invalid_account} = Drive.grant(d, "qa-one", root.id, id, :read)
    end

    for {w, a} <- [{"other", "reader"}, {"space", "editor"}] do
      Base.put(:override, {:ok, %{workspace_id: w, account_id: a, active: true, member: true}})
      assert {:error, :invalid_account} = Drive.grant(d, "qa-one", root.id, "reader", :read)
    end

    Base.put(:interface, "newer")
    assert {:error, :unauthorized} = Drive.list(d, "qa-one")
  end
end
