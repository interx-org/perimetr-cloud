defmodule PerimetrBase.LocaleTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Locale

  test "missing, unsupported, weighted and regional browser preferences" do
    assert Locale.negotiate([]) == "ru"
    assert Locale.negotiate(["kk, *;q=0.5"]) == "en"
    assert Locale.negotiate(["ru;q=0, en;q=0.1, ZH-Hant-TW;q=0.8", "pt-BR;q=0.8"]) == "zh"
    assert Locale.negotiate(["fr;q=bogus,ru;q=1.5, ar;q=0, TR-tr;Q=0.001"]) == "tr"
    assert Locale.negotiate(["ru;q=0"]) == "en"
    assert Locale.negotiate(["*;q=1,pt-BR;q=.7, en-US;q=.5"]) == "pt"
    assert Locale.negotiate(["de-DE;q=0, zh;q=0.000, fr;q=INVALID,es;q=1.000"]) == "es"
    assert Locale.negotiate([<<255>>, "ar-EG"]) == "ar"
    assert Enum.map(Locale.languages(), &elem(&1, 0)) == ~w(ru en tr zh fr de es pt ar)

    for code <- ~w(ru en tr zh fr de es pt ar) do
      assert Locale.negotiate([code <> "-XX"]) == code
    end
  end

  test "cookie changes persist only recognized codes and reset uses the same scope" do
    assert {:delete, scope} = Locale.preference("auto")
    assert scope == [path: "/", http_only: true, same_site: "Strict"]

    for {code, _} <- Locale.languages() do
      assert {:set, ^code, options} = Locale.preference(code)
      assert options[:max_age] > 0
      assert Keyword.delete(options, :max_age) == scope
    end

    for invalid <- [nil, ["ru"], %{"locale" => "ru"}, "kk", "fr-CA", "ru; Path=/"] do
      assert Locale.preference(invalid) == :invalid
    end
  end

  test "independent LiveView processes keep their mounted locales" do
    tasks =
      for code <- ~w(ar en ru tr) do
        Task.async(fn ->
          Locale.mount(code)
          Locale.with_locale({"de", "auto"}, fn -> assert Locale.current() == "de" end)
          Locale.current()
        end)
      end

    assert Task.await_many(tasks) == ~w(ar en ru tr)
    Locale.mount("unrecognized")
    assert Locale.current() == "ru"
  end

  test "explicit choices are isolated, reset restores browser negotiation" do
    assert Locale.cookie(47631) != Locale.cookie(47632)
    assert Locale.resolve("fr", ["de"]) == {"fr", "fr"}

    for value <- [nil, "kk", "auto", "fr-CA", "<script>"] do
      assert Locale.resolve(value, ["de"]) == {"de", "auto"}
    end

    Locale.with_locale({"es", "es"}, fn ->
      assert Locale.current() == "es"
      assert Task.async(fn -> Locale.current() end) |> Task.await() == "ru"

      assert_raise RuntimeError, fn ->
        Locale.with_locale({"ar", "auto"}, fn ->
          assert Locale.direction() == "rtl"
          raise "boom"
        end)
      end

      assert Locale.current() == "es"
      assert Locale.direction() == "ltr"
    end)

    assert Locale.current() == "ru"
  end

  test "form return target is rebuilt, including native tab changes and Drive paging" do
    assert Locale.return_path("/manage?catalog=entities&edit=1", "offices") ==
             "/manage?catalog=offices"

    assert Locale.return_path("/manage?catalog=staff&department_id=2&q=private") ==
             "/manage?catalog=staff&department_id=2"

    assert Locale.return_path("/employees/new?department_id=3&code=secret") ==
             "/employees/new?department_id=3"

    assert Locale.return_path("/password?current_password=private") == "/password"
    assert Locale.return_path("/manage?catalog=offices&edit=1%0D%0A") == "/manage?catalog=offices"
    id = String.duplicate("a", 32)

    assert Locale.return_path("/drive/history?id=#{id}&after=2") ==
             "/drive/history?id=#{id}&after=2"

    assert Locale.return_path("/drive?folder=#{id}&after=#{id}") ==
             "/drive?folder=#{id}&after=#{id}"

    assert Locale.return_path("/drive?q=private&after=#{id}") == "/drive"

    for payload <- [
          nil,
          [],
          "//outside.invalid",
          "https://outside.invalid",
          "/%2Fevil",
          "/drive/download?id=#{id}",
          "/employees/0",
          "/employees/1/delete"
        ] do
      assert Locale.return_path(payload) == "/"
    end
  end

  test "only known local pages and typed navigation parameters survive" do
    assert Locale.destination("/manage", %{
             "catalog" => "positions",
             "edit" => "42",
             "password" => "private"
           }) == "/manage?catalog=positions&edit=42"

    assert Locale.destination("/employees/9", %{}) == "/employees/9"
    assert Locale.destination("/drive", %{"q" => "private"}) == "/drive"

    for value <- [
          "//evil",
          "/\\evil",
          "/logout",
          "/drive/device",
          "/manage?password=x",
          "/%2f",
          "/password\n",
          %{}
        ] do
      assert Locale.destination(value, %{}) == "/"
    end
  end
end
