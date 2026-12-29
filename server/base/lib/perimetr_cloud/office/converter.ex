defmodule PerimetrCloud.Office.Converter do
  @moduledoc """
  One job for the converter of the engine.

  It leaves its input and output in the cache of the engine, among the files of
  open documents. We delete exactly the jobs that hold our input.
  """
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Engine, Http, Jwt, Sandbox}
  require Logger

  # The engine names a job at random. Its input tells whose it is.
  @forget """
  cd /data
  for job in conv_*; do
    [ -f "$job/origin.$1" ] && [ ! -L "$job" ] || continue
    [ "$(sha256sum < "$job/origin.$1")" = "$2  -" ] && rm -rf -- "$job"
  done
  exit 0
  """

  @doc """
  The answer for a file of the type `kind`, or `:error`. Options: `:limit` in bytes
  and `:time` in ms, after which we do not wait any more.
  """
  def run(engine, kind, data, params, opts) do
    boundary = Files.random(24)

    params =
      Map.merge(params, %{
        operation: "converter",
        filetype: kind,
        title: "view." <> kind,
        key: Files.random(24),
        exp: System.os_time(:second) + div(opts[:time], 1000) + 7
      })

    part = "--#{boundary}\r\nContent-Disposition: form-data; name="

    body = [
      [part, ~s("token"\r\n\r\n), Jwt.sign(params, engine.key), "\r\n"],
      [part, ~s("file"; filename="view.#{kind}"\r\n)],
      ["Content-Type: application/octet-stream\r\n\r\n", data, "\r\n--#{boundary}--\r\n"]
    ]

    headers = [{"content-type", "multipart/form-data; boundary=" <> boundary}]

    limits = [
      limit: opts[:limit],
      timeout: opts[:time] - 6_000,
      until: System.monotonic_time(:millisecond) + opts[:time]
    ]

    try do
      with {:ok, 200, _, result} <-
             Http.request(engine.socket, "POST", "/converter/from-file", headers, body, limits),
           do: {:ok, result},
           else: (_ -> :error)
    after
      forget(engine, kind, data)
    end
  end

  defp forget(engine, kind, data) do
    if File.dir?(engine.files) do
      with {_, status} when status != 0 <- forget(:os.type(), engine, kind, Files.sha256(data)),
           do: Logger.warning("Office: a converted file was not deleted from the engine")
    end
  end

  defp forget({:unix, :linux}, engine, kind, sha256),
    do: Sandbox.inside(engine.files, ["/bin/sh", "-c", @forget, "sh", kind, sha256])

  defp forget(_, engine, kind, sha256), do: Engine.discard(engine, kind, sha256)
end
