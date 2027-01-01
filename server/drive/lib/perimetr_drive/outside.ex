defmodule PerimetrDrive.Outside do
  @moduledoc """
  What Base adds to the work of people from outside: limits, a journal, and the seal of a
  download that has begun. `PerimetrDrive` calls the module that is set as `outside`, always
  inside of its transaction, under the lock of the workspace and after it has checked the
  rights. A refusal rolls everything back. Employees are asked nothing of this.
  """
  @type person :: map()

  @doc """
  Whether so many bytes may still come in: `:begin` with the size of a whole file before it
  is sent, `:part` with a part of one.
  """
  @callback accept(person(), :begin | :part, non_neg_integer()) :: :ok | {:error, atom()}

  @doc """
  A new file, a new version of one, or a copy beside it, is in the Drive. `upload` is the
  transfer that has brought it, `nil` if it came in one piece.
  """
  @callback stored(
              person(),
              node :: map(),
              :new | :version | :copy,
              size :: non_neg_integer(),
              upload :: binary() | nil
            ) :: :ok

  @doc "An employee has given a right to an account from outside or has taken it back."
  @callback shared(person(), node :: map(), account :: binary(), action :: term()) :: :ok

  @doc "A node has another place now, where these accounts from outside see it and did not before."
  @callback moved(person(), node :: map(), accounts :: [binary()]) :: :ok

  @doc "A node is back from the bin, and these accounts from outside see it or something in it."
  @callback returned(person(), node :: map(), accounts :: [binary()]) :: :ok

  @doc "A code of this text that nobody can make without Base. The same after a restart."
  @callback seal(binary()) :: binary()
end
