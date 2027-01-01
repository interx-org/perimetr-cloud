defmodule PerimetrCloud.PlacesTest do
  @moduledoc "How many people outside may do at once what needs memory."
  use ExUnit.Case, async: false
  alias PerimetrCloud.External.Places

  setup do
    start_supervised!({Places, []})
    :ok
  end

  # Somebody who holds places until told to go. `stubborn` does not listen.
  defp holder(work, stubborn \\ false) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {self(), work.()})
        stay(stubborn)
      end)

    assert_receive {^pid, answer}, 3_000
    {pid, answer}
  end

  defp stay(stubborn) do
    receive do
      :replaced when not stubborn -> :ok
      :go -> :ok
    end
  end

  defp gone(pid) do
    ref = Process.monitor(pid)
    send(pid, :go)
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  test "one person has a few places, all together have more, and an end frees them" do
    take = fn who -> holder(fn -> Places.take(:transfer, who) end) end
    # A person is known with their client.
    mine = for _ <- 1..8, do: take.({1, "1"})
    assert Enum.all?(mine, &(elem(&1, 1) == :ok))
    assert {_, :full} = take.({1, "1"})
    others = for n <- 2..12, _ <- 1..8, do: take.({n, to_string(n)})
    assert Enum.count(others, &(elem(&1, 1) == :ok)) == 40
    assert {_, :full} = take.({99, "99"})
    # Another kind of thing is not concerned.
    assert {_, :ok} = holder(fn -> Places.take(:body, {1, "1"}) end)
    gone(elem(hd(mine), 0))
    assert {_, :ok} = take.({99, "99"})
  end

  test "one client leaves half of every kind to the others" do
    for {kind, half} <- [body: 4, text: 2, transfer: 24, file: 12, asset: 24, load: 1] do
      take = fn client, n -> elem(holder(fn -> Places.take(kind, {client, "p#{n}"}) end), 1) end
      # As many people as they like.
      got = for n <- 1..20, _ <- 1..4, do: take.(1, n)
      assert Enum.count(got, &(&1 == :ok)) == half
      got = for n <- 21..40, _ <- 1..4, do: take.(2, n)
      assert Enum.count(got, &(&1 == :ok)) == half
    end

    join = fn client, n ->
      elem(holder(fn -> Places.connect({client, "p#{n}"}, "page #{n}") end), 1)
    end

    # More than one client has documents open at the same time.
    got = for n <- 1..40, do: join.(1, n)
    assert Enum.count(got, &(&1 == :ok)) == 18
    assert join.(2, 41) == :ok
  end

  test "one person leaves half of the long texts of their client to the others" do
    take = fn n -> elem(holder(fn -> Places.take(:body, {1, n}) end), 1) end
    assert for(_ <- 1..3, do: take.("1")) == [:ok, :ok, :full]
    assert for(_ <- 1..3, do: take.("2")) == [:ok, :ok, :full]
  end

  # The site has the number of a person, the editor the same number as a text.
  test "a person on the site and in the editor is the same one" do
    take = fn who -> elem(holder(fn -> Places.take(:body, {1, who}) end), 1) end
    assert Enum.map([7, "7", 7, "7", 8], take) == [:ok, :ok, :full, :full, :ok]
  end

  test "who waits gets the next place, and a leaver takes nothing with them" do
    holder(fn -> Places.take(:body, {1, "1"}) end)
    {second, :ok} = holder(fn -> Places.take(:body, {1, "1"}) end)
    test = self()
    spawn(fn -> send(test, {:waited, Places.take(:body, {1, "1"}, 3_000)}) end)
    refute_receive {:waited, _}, 200
    gone(second)
    assert_receive {:waited, :ok}, 3_000

    for _ <- 1..20, do: assert(Places.with_place(:body, {1, "2"}, 0, fn -> :done end) == :done)

    assert_raise RuntimeError, fn ->
      Places.with_place(:body, {1, "2"}, 0, fn -> raise "x" end)
    end

    for n <- ["2", "2", "3", "3"],
        do: assert({_, :ok} = holder(fn -> Places.take(:body, {2, n}) end))
  end

  test "a page has two connections, a third ends the oldest even if it does not listen" do
    for stubborn <- [false, true] do
      page = "page #{stubborn}"
      join = fn -> holder(fn -> Places.connect({1, "1"}, page) end, stubborn) end
      {first, :ok} = join.()
      {second, :ok} = join.()
      assert {third, :ok} = join.()
      assert Enum.map([first, second, third], &Process.alive?/1) == [false, true, true]
      assert {_, :ok} = join.()
      refute Process.alive?(second)
    end

    # Other pages of the person, up to their number.
    more = for n <- 1..30, do: elem(holder(fn -> Places.connect({1, "1"}, "p#{n}") end), 1)
    assert Enum.count(more, &(&1 == :ok)) == 6
    assert {_, :ok} = holder(fn -> Places.connect({1, "2"}, "q") end)
  end

  test "a page that lost its connection comes back even if there is no other place" do
    held = for n <- 1..36, do: holder(fn -> Places.connect({n, "#{n}"}, "p#{n}") end)
    assert Enum.all?(held, &(elem(&1, 1) == :ok))
    assert {_, :full} = holder(fn -> Places.connect({40, "40"}, "p40") end)
    assert {_, :ok} = holder(fn -> Places.connect({1, "1"}, "p1") end)
    assert Enum.map(Enum.take(held, 2), &Process.alive?(elem(&1, 0))) == [false, true]
  end

  test "the most that people outside can hold is a known number" do
    message = Places.message()
    # A picture of 4 MB in the letters of a message, with some room for the rest of it.
    assert message in div(4 * 1_048_576 * 4, 3)..((4 * 1_048_576 * 3 / 2 - 500_000) |> trunc())
    mb = 8 * 16 + 48 * 2 + 24 * 4 + 24 + 2 * 48
    # Messages for pages that may lose their connection, and for those that have lost it.
    kept = (36 + 32) * Places.kept()
    assert Places.worst() == 36 * 3 * message + kept + mb * 1_048_576
    assert Places.worst() < 1_100 * 1_048_576
  end
end
