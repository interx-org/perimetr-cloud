exclude =
  case :os.type() do
    {:win32, _} -> [:unix, :linux, :mac]
    {_, :darwin} -> [:windows, :linux]
    _ -> [:windows, :mac]
  end

ExUnit.start(exclude: exclude)
