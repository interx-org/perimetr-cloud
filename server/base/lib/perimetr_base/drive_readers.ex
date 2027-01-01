defmodule PerimetrBase.DriveReaders do
  @moduledoc """
  Who reads which version of a file at this moment, so that `PerimetrCloud.Thinning` leaves it
  there. A reader comes and then looks whether the version is being removed; whoever removes
  it says so and then looks for readers. So at least one of the two sees the other.
  """
  @readers __MODULE__

  def child_spec(_), do: Registry.child_spec(keys: :duplicate, name: @readers)

  @doc "Runs the function as a reader, or returns `:gone` if this version is just being removed."
  def read(file, version, fun) do
    key = {:read, file, version}
    {:ok, _} = Registry.register(@readers, key, nil)

    try do
      if Registry.lookup(@readers, {:close, file, version}) == [], do: fun.(), else: :gone
    after
      Registry.unregister(@readers, key)
    end
  end

  @doc "These versions of a file are to go. Returns those that nobody reads."
  def close(file, versions) do
    for version <- versions, do: Registry.register(@readers, {:close, file, version}, nil)
    Enum.filter(versions, &(Registry.lookup(@readers, {:read, file, &1}) == []))
  end

  @doc "It is done."
  def open(file) do
    for {:close, ^file, _} = key <- Registry.keys(@readers, self()),
        do: Registry.unregister(@readers, key)

    :ok
  end
end
