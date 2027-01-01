defmodule PerimetrBase.DriveGuests do
  @moduledoc false
  # The rights of people from outside in the Drive, see PerimetrDrive.Guests. The table
  # is made at the first start of a release that knows it, in the transaction of the start:
  # an interrupted update leaves nothing. An earlier release does not look at it.
  alias PerimetrBase.DB
  alias PerimetrDrive.Guests

  # The startup transaction holds the advisory lock and the core settings lock. A lost
  # table only closes what was open, so it needs no marker.
  def open!(db, digest) do
    schema = Guests.schema()
    ddl = Guests.ddl()

    unless DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema]) do
      DB.run(db, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
      1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])
    end

    stored = DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE")

    if stored != %{"id" => 1, "schema_digest" => digest.(ddl, schema)},
      do: raise("missing or invalid installation of the rights from outside")

    :ok
  end
end
