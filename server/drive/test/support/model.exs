defmodule DriveQA.Model do
  @moduledoc """
  The rules for people from outside once more, in plain words and without SQL. The
  tests compare the real store with it.

  A tree is a map of nodes, `id => %{parent: id | nil, name: text, bin: boolean}`.
  Rights are `{account, id} => :read | :write`. `hosts` are the owners of top folders
  that are active now, and `owner` of a top folder is in its node.
  """
  defstruct nodes: %{}, rights: %{}, hosts: MapSet.new()

  @doc "The node itself and all folders above it, the nearest first."
  def line(_, nil), do: []
  def line(m, id), do: [id | line(m, m.nodes[id].parent)]

  def live?(m, id), do: Enum.all?(line(m, id), &(not m.nodes[&1].bin))

  @doc "What the account may do with it: `:write`, `:read`, `:path` for the name only, nil."
  def level(m, account, id) do
    if is_map_key(m.nodes, id) and live?(m, id) and hosted?(m, id), do: returned(m, account, id)
  end

  @doc "The same of something in the bin, once it is back and its owner is there."
  def returned(m, account, id) do
    given = for on <- line(m, id), right = m.rights[{account, on}], do: right

    cond do
      :write in given -> :write
      :read in given -> :read
      leads?(m, account, id) -> :path
      true -> nil
    end
  end

  defp hosted?(m, id), do: m.nodes[List.last(line(m, id))].owner in m.hosts

  # Something that is open lies below, and was not thrown away on its own.
  defp leads?(m, account, id) do
    Enum.any?(m.rights, fn {{who, on}, _} ->
      way = line(m, on)

      who == account and on != id and id in way and
        not Enum.any?(Enum.take_while(way, &(&1 != id)), &m.nodes[&1].bin)
    end)
  end

  def visible(m, account), do: for({id, _} <- m.nodes, level(m, account, id), do: id)

  def children(m, account, folder),
    do: for(id <- visible(m, account), m.nodes[id].parent == folder, do: id) |> Enum.sort()

  @doc "What a search may find: folders on the way to something are not among it."
  def open(m, account),
    do: for({id, _} <- m.nodes, level(m, account, id) in [:read, :write], do: id)
end
