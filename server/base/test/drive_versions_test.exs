Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.DriveVersionsTest do
  @moduledoc "A file of which only some versions are left, see `PerimetrCloud.Thinning`."
  use ExUnit.Case, async: false
  alias PerimetrBase.{DriveEditor, Firm, Pages}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  @gone "Этой версии больше нет: версии старше суток хранятся по одной за час"

  setup %{tmp_dir: dir} do
    Firm.start(dir)
    firm = Firm.staff()
    web = Firm.web(firm.maria)
    id = Firm.tree(web.session, %{"Отчёты" => %{"отчёт.txt" => "первая"}})["отчёт.txt"]
    d = PerimetrBase.Drive.handle()
    # The program may not remove versions, so here they are just never made.
    Firm.rows("UPDATE perimetr_drive.nodes SET head=300 WHERE id=$1 RETURNING id", [id])
    for n <- 300..302, do: {:ok, _} = D.upload_version(d, web.session, id, n, "версия #{n + 1}")
    %{id: id, web: web, d: d}
  end

  test "every version that is left can be found, read and brought back", c do
    assert {:ok, versions} = D.versions(c.d, c.web.session, c.id)
    assert Enum.map(versions, & &1.version) == [1, 301, 302, 303]
    assert {:ok, %{bytes: "первая"}} = D.download(c.d, c.web.session, c.id, 1)
    assert {:error, :version_gone} = D.download(c.d, c.web.session, c.id, 17)
    assert {:error, :version_gone} = D.open_file(c.d, c.web.session, c.id, 17)
    assert {:error, :not_found} = D.open_file(c.d, c.web.session, c.id, 304)

    # The program asks for the next page until there is none.
    pages =
      Stream.unfold(:first, fn
        nil ->
          nil

        before ->
          {:ok, page} = DriveEditor.history(c.web, c.id, if(before != :first, do: before))
          {Enum.map(page.versions, & &1.version), page.before}
      end)

    assert Enum.to_list(pages) == [[303, 302, 301], [1]]

    assert {:error, :version_gone} = DriveEditor.rollback(c.web.session, c.id, 17, 303, true)
    assert {:ok, %{version: 304}} = DriveEditor.rollback(c.web.session, c.id, 1, 303, true)
    assert {:ok, %{bytes: "первая"}} = D.download(c.d, c.web.session, c.id)
  end

  test "the page says what is kept, and an old link what has happened", c do
    maria = Pages.enter("maria")
    page = Pages.text("/drive/history?id=#{c.id}&all=1", maria)
    assert page =~ "Версии старше суток хранятся по одной за час."
    for n <- [1, 301, 302], do: assert(page =~ ~r/верси\S* #{n}\b/i)

    link = &"/drive/download?id=#{c.id}&version=#{&1}"
    assert Pages.get(link.(1), maria).resp_body == "первая"
    answer = Pages.get(link.(17), maria)
    assert answer.status == 410
    assert Pages.plain(answer) =~ @gone
    assert Pages.get(link.(999), maria).status == 404

    form = %{"id" => c.id, "source" => "17", "expected" => "303", "confirmed" => "1"}
    answer = Pages.post(Pages.get("/drive/history?id=#{c.id}", maria), "/drive/restore", form)
    assert answer.status == 410
    assert Pages.plain(answer) =~ @gone

    Pages.saved(Pages.get("/drive/history?id=#{c.id}", maria), "/drive/restore", %{
      form
      | "source" => "1"
    })

    assert {:ok, %{version: 304}} = D.stat(c.d, c.web.session, c.id)
  end
end
