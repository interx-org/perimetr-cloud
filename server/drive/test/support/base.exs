# The shape of a Postgrex error, which this application does not depend on.
defmodule DriveQA.Failure do
  defexception [:postgres, message: "failed"]
end

defmodule DriveQA.Base do
  @behaviour PerimetrDrive.Base
  @provider Code.eval_file("../fixtures/provider.exs", __DIR__) |> elem(0)

  def start(repo, workspace) do
    :ets.new(__MODULE__, [:named_table, :public])
    put(:repo, repo)
    put(:interface, @provider.interface)

    for {token, account} <- @provider.sessions do
      space = if account.workspace_id == "space", do: workspace, else: "other_" <> workspace
      put(token, {:ok, %{account | workspace_id: space}})
    end
  end

  def put(key, value), do: :ets.insert(__MODULE__, {key, value})
  def interface, do: get(:interface)
  def repo, do: get(:repo)

  defp get(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> {:error, :denied}
    end
  end

  def current_principal(repo, token) do
    true = repo == get(:repo)

    case get(token) do
      fun when is_function(fun, 0) -> fun.()
      result -> result
    end
  end

  def active_account(repo, workspace, id) do
    true = repo == get(:repo)

    case get(:override) do
      {:error, :denied} ->
        Enum.find_value(:ets.tab2list(__MODULE__), {:error, :denied}, fn
          {_, {:ok, %{workspace_id: ^workspace, account_id: ^id} = account}} -> {:ok, account}
          _ -> nil
        end)

      value ->
        value
    end
  end
end
