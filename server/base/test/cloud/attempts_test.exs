defmodule PerimetrCloud.External.AttemptsTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.External.Attempts

  @here {203, 0, 113, 7}

  setup do
    clock = :atomics.new(1, signed: true)
    start_supervised!({Attempts, now: fn -> :atomics.get(clock, 1) end})
    {:ok, clock: clock}
  end

  defp fail(login, address \\ @here, known \\ nil),
    do: Attempts.run(login, address, known, fn -> {:error, :credentials} end)

  defp pass(login, address \\ @here, known \\ nil),
    do: Attempts.run(login, address, known, fn -> {:ok, :in} end)

  defp fails(count, login, address \\ @here, known \\ nil),
    do: for(_ <- 1..count, do: fail(login, address, known))

  defp advance(ctx, seconds), do: :atomics.add(ctx.clock, 1, seconds)
  defp address(n), do: {198, 51, div(n, 250), rem(n, 250)}
  @no {:error, :credentials}

  test "five failures of a login from one address in a minute", ctx do
    assert Enum.uniq(fails(5, "olga")) == [@no]
    assert {:wait, 60, true} = fail("olga")
    # Also with the right password, or the answer would tell.
    assert {:wait, 60, false} = pass("olga")
    # The others behind the same address, and the same person somewhere else.
    assert {:ok, :in} = pass("pavel")
    assert {:ok, :in} = pass("olga", address(1))
    advance(ctx, 61)
    assert {:ok, :in} = pass("olga")
    # Whoever has signed in begins anew.
    assert Enum.uniq(fails(5, "olga")) == [@no]
  end

  test "a login has a limit whatever addresses the other side names", ctx do
    results = for n <- 1..100, do: fail("olga", address(n))
    assert Enum.count(results, &(&1 == @no)) == 20
    assert {:wait, 600, _} = pass("olga", address(200))
    # The browser that this person used before is not kept out by that, but has a limit too.
    assert {:ok, :in} = pass("olga", @here, "browser")
    assert Enum.uniq(fails(5, "olga", @here, "browser")) == [@no]
    assert {:wait, 60, _} = pass("olga", @here, "browser")
    advance(ctx, 601)
    assert {:ok, :in} = pass("olga", address(200))
  end

  test "an address that tries many logins has fewer tries for each, and stays open", _ do
    for n <- 1..200, do: assert(fail("guess#{n}") == @no)
    # Everybody behind it still comes in, with one typing error.
    assert {:ok, :in} = pass("olga")
    assert fail("pavel") == @no
    assert {:ok, :in} = pass("pavel")
    # Guessing does not go on with a second and a third password.
    for n <- 1..20, do: assert(fail("guess#{n}") == @no)
    for n <- 1..20, do: assert({:wait, 600, _} = fail("guess#{n}"))
    assert {:ok, :in} = pass("guess1", address(1))
  end

  test "the addresses of one subscriber are one", _ do
    for n <- 1..5, do: assert(fail("olga", {8193, 3512, 1, 2, n, n, n, n}) == @no)
    assert {:wait, 60, _} = fail("olga", {8193, 3512, 1, 2, 9, 9, 9, 9})
    assert fail("olga", {8193, 3512, 1, 3, 9, 9, 9, 9}) == @no
  end

  test "many at once count like one after the other, and only a few are checked at a time", _ do
    me = self()
    count = :atomics.new(2, signed: true)

    slow = fn ->
      now = :atomics.add_get(count, 1, 1)
      if now > :atomics.get(count, 2), do: :atomics.put(count, 2, now)
      Process.sleep(30)
      :atomics.sub(count, 1, 1)
      @no
    end

    tasks = for _ <- 1..15, do: Task.async(fn -> Attempts.run("olga", @here, nil, slow) end)
    results = Task.await_many(tasks)
    assert Enum.count(results, &(&1 == @no)) == 5
    assert Enum.count(results, &match?({:wait, _, _}, &1)) == 10
    assert :atomics.get(count, 2) == 1

    # Two of strangers, and one more of the browsers that are known.
    tasks =
      for n <- 1..20, known <- [nil, "browser"] do
        Task.async(fn -> Attempts.run("p#{n}", address(n), known, slow) end)
      end

    assert Enum.uniq(Task.await_many(tasks)) == [@no]
    assert :atomics.get(count, 2) == 3

    # Whoever left in the middle gives the place back.
    for _ <- 1..2 do
      pid =
        spawn(fn ->
          Attempts.run("a", @here, nil, fn ->
            send(me, :in)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :in
      Process.exit(pid, :kill)
    end

    assert {:ok, :in} = pass("pavel")
  end

  # Somebody who checks one password until told otherwise.
  defp held(name, address, known \\ nil) do
    me = self()

    task =
      Task.async(fn ->
        Attempts.run(name, address, known, fn ->
          send(me, {:in, name})
          receive do: (:go -> @no)
        end)
      end)

    Process.sleep(5)
    task
  end

  defp go(tasks) do
    for task <- tasks, do: send(task.pid, :go)
    Task.await_many(tasks)
  end

  test "one address has one place, whatever it holds, and the others come in", _ do
    held = for n <- 1..60, do: held("guess#{n}", address(1))
    assert_receive {:in, "guess1"}
    refute_receive {:in, _}, 50
    # Not only one other address, and without waiting for the long queue.
    for n <- 2..30, do: assert({:ok, :in} = pass("olga", address(n)))
    results = go(held)
    # So many may wait. The rest is sent away at once.
    assert Enum.count(results, &(&1 == @no)) == 41
    assert Enum.count(results, &(&1 == {:wait, 5, false})) == 19
  end

  test "ten people behind one address come in at the same moment", _ do
    results =
      for n <- 1..10,
          do:
            Task.async(fn ->
              Attempts.run("person#{n}", @here, nil, fn -> Process.sleep(50) && {:ok, n} end)
            end)

    assert Task.await_many(results) == for(n <- 1..10, do: {:ok, n})
  end

  test "strangers from everywhere do not keep a known browser waiting", _ do
    held = for n <- 1..230, do: held("guess#{n}", address(n))
    assert {:ok, :in} = pass("olga", address(300), "browser")
    # Nor does somebody with a known browser of their own.
    own = for _ <- 1..60, do: held("pavel", address(301), "other")
    waiting = Task.async(fn -> pass("olga", address(300), "browser") end)
    Process.sleep(20)
    send(hd(own).pid, :go)
    assert {:ok, :in} = Task.await(waiting)
    # Everything has an end: who waits in the longest line makes room for a newcomer.
    late = held("late", address(302))
    assert_receive {:in, "guess1"}
    assert {:wait, 5, false} in go(tl(own) ++ held)
    assert go([late]) == [@no]
  end

  test "one address cannot use up the failures of a login by itself", ctx do
    for _ <- 1..180 do
      fails(5, "olga", address(1))
      assert {:ok, :in} = pass("olga")
      advance(ctx, 61)
    end

    # There it has fewer tries than before, and a few addresses together still close it.
    assert Enum.count(fails(30, "pavel", address(1)), &(&1 == @no)) == 5
    advance(ctx, 61)
    assert Enum.count(fails(30, "pavel", address(1)), &(&1 == @no)) == 5
    advance(ctx, 61)
    assert {:wait, 600, _} = fail("pavel", address(1))
    for n <- 2..4, do: fails(5, "pavel", address(n))
    assert {:wait, 600, _} = pass("pavel")
  end

  test "with a new password the count of a login begins anew", _ do
    for n <- 1..4, do: fails(5, "olga", address(n))
    for n <- 1..4, do: fails(5, "pavel", address(n))
    assert {:wait, 600, _} = pass("olga")
    Attempts.forget("olga")
    assert {:ok, :in} = pass("olga")
    assert {:wait, 600, _} = pass("pavel")
  end

  test "an address of the old kind is the same inside of the new kind", _ do
    mapped = fn n -> {0, 0, 0, 0, 0, 0xFFFF, 0xC633, n} end
    for n <- 1..5, do: assert(fail("olga", mapped.(n)) == @no)
    assert {:ok, :in} = pass("olga", mapped.(200))
    for _ <- 1..4, do: fail("olga", {198, 51, 0, 5})
    assert {:wait, 60, _} = pass("olga", mapped.(5))
  end
end
