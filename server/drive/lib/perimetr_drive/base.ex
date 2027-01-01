defmodule PerimetrDrive.Base do
  @moduledoc """
  Trusted server adapter. Both lookups must consult current Base state on the
  supplied repo, inside Drive's transaction. See docs/interface.md.

  Only Base knows who is a person from outside, `external`, and who an employee. An
  answer without a clear true or false gives no access at all.
  """
  alias PerimetrDrive.Input

  @type principal :: %{
          account_id: binary(),
          workspace_id: binary(),
          active: true,
          member: true,
          external: boolean()
        }
  @type result :: {:ok, principal()} | {:error, :denied}
  @callback interface() :: binary()
  @callback current_principal(module(), binary()) :: result()
  @callback active_account(module(), binary(), binary()) :: result()

  @doc "The person of a session, or `:error` without a complete and valid answer."
  def person(base, repo, session) do
    with {:ok,
          %{workspace_id: w, account_id: a, active: true, member: true, external: external} =
            answer}
         when is_boolean(external) <- base.current_principal(repo, session),
         scope = Map.get(answer, :dav_root),
         true <- is_nil(scope) or (Input.node_id?(scope) and not external),
         true <- Input.identifier?(w) and Input.identifier?(a) do
      {:ok,
       %{
         workspace_id: w,
         account_id: a,
         external: external,
         scope: scope,
         display_name: answer[:display_name]
       }}
    else
      _ -> :error
    end
  end

  @doc "Whether this account is active in the workspace now and of the asked kind."
  def account?(base, repo, workspace, id, external) when is_boolean(external) do
    match?(
      {:ok,
       %{
         account_id: ^id,
         workspace_id: ^workspace,
         active: true,
         member: true,
         external: ^external
       }},
      base.active_account(repo, workspace, id)
    )
  end

  @doc """
  Adds the `hosts`: whose top folders are open to a person from outside at all. That is
  so only while the owner is an active employee, and Base knows that, not the Drive.
  Without them no query for such a person works.
  """
  def hosted(base, repo, store, tx, %{external: true, workspace_id: w} = p),
    do:
      Map.put(
        p,
        :hosts,
        for(id <- store.hosts(tx, p), account?(base, repo, w, id, false), do: id)
      )

  def hosted(_, _, _, _, %{external: false} = p), do: p
end
