defmodule PerimetrBase.HTTPSStatusTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.{HTTPSStatus, I18n, Locale}

  @today ~D[2027-01-01]
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{status_file: Path.join(dir, "https-status.json")}
  end

  test "each read reflects the latest launcher state and recovery", %{
    status_file: file,
    tmp_dir: dir
  } do
    assert HTTPSStatus.read(dir, @today) == :unavailable

    for status <- ~w(renewal_failed expiring rollback) do
      File.write!(file, ~s({"expires": "2028-02-29", "status": "#{status}"}\n))
      assert HTTPSStatus.read(dir, @today) == {status, "2028-02-29"}
    end

    File.write!(file, ~s({"status":"ok","expires":"2027-01-16"}))
    assert HTTPSStatus.read(dir, @today) == nil
    assert HTTPSStatus.read(dir, Date.add(@today, 1)) == {"expiring", "2027-01-16"}
    assert HTTPSStatus.read(dir, ~D[2027-01-17]) == {"expiring", "2027-01-16"}
  end

  test "malformed, ambiguous or oversized data yields only a generic warning", %{
    status_file: file,
    tmp_dir: dir
  } do
    for input <- [
          "",
          <<255>>,
          "null",
          "[]",
          "{}",
          ~s({"status":"ok"}),
          ~s({"status":"ok","expires":null}),
          ~s({"status":"ok","expires":"2027-02-29"}),
          ~s({"status":"ok","expires":"2027-12-30T00:00:00Z"}),
          ~s({"status":"ok","expires":"2027-12-30","secret":"never display"}),
          ~s({"status":"rollback","status":"ok","expires":"2027-12-30"}),
          ~s({"status":"unknown","expires":"2027-12-30"}),
          ~s({"status":"ok","expires":"2027-12-30"} garbage),
          String.duplicate(" ", 4096) <> ~s({"status":"ok","expires":"2027-12-30"})
        ] do
      File.write!(file, input)
      assert HTTPSStatus.read(dir, @today) == :unavailable
    end
  end

  if match?({:unix, _}, :os.type()) do
    test "do not follow links", %{status_file: file, tmp_dir: dir} do
      source = Path.join(dir, "other")
      File.write!(source, ~s({"status":"ok","expires":"2027-12-30"}))
      File.ln_s!(source, file)
      assert HTTPSStatus.read(dir, @today) == :unavailable
    end
  end

  test "all nine languages provide the warnings and expiration date" do
    assert length(Locale.languages()) == 9

    for {code, _} <- Locale.languages() do
      Locale.with_locale({code, code}, fn ->
        assert I18n.t("https.unavailable") =~ "HTTPS"

        for status <- ~w(renewal_failed expiring rollback) do
          message = I18n.t("https." <> status, %{"expires" => "2027-01-15"})
          assert message =~ "HTTPS"
          assert message =~ "2027-01-15"
        end
      end)
    end
  end
end
