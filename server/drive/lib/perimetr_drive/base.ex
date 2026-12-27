defmodule PerimetrDrive.Base do
  @moduledoc """
  Trusted server adapter. Both lookups must consult current Base state on the
  supplied repo, inside Drive's transaction. See docs/interface.md.
  """
  @type principal :: %{account_id: binary(), workspace_id: binary(), active: true, member: true}
  @type result :: {:ok, principal()} | {:error, :denied}
  @callback interface() :: binary()
  @callback current_principal(module(), binary()) :: result()
  @callback active_account(module(), binary(), binary()) :: result()
end
