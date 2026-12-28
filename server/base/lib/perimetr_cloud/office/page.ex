defmodule PerimetrCloud.Office.Page do
  @moduledoc """
  The page around the editor. The desktop clients call `perimetrClose` and
  `perimetrStay` in it and read `data-close`; see `page.html`.
  """
  @file_path Path.join(__DIR__, "page.html")
  @external_resource @file_path
  @page File.read!(@file_path)

  # A long edit goes to the engine a little before the autosave of 30 s.
  @handover 24_000

  @doc "The page and its content security policy."
  def render(config, home) do
    nonce = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

    values = %{
      "nonce" => nonce,
      "home" => home,
      "handover" => to_string(@handover),
      "config" => config |> Jason.encode!() |> String.replace("<", "\\u003c")
    }

    # In one pass: nothing inside a value is replaced.
    page = Regex.replace(~r/@@([a-z]+)@@/, @page, fn _, name -> Map.fetch!(values, name) end)

    policy =
      "default-src 'none'; connect-src 'self'; script-src 'self' 'nonce-#{nonce}'; " <>
        "style-src 'nonce-#{nonce}'; frame-src 'self'; img-src 'self' data:; " <>
        "frame-ancestors 'none'; base-uri 'none'"

    {page, policy}
  end
end
