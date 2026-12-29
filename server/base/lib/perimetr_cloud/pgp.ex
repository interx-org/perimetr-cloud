defmodule PerimetrCloud.PGP do
  @moduledoc """
  Streaming RFC 4880 OpenPGP symmetric AES-256 (`tar.gpg`) packer and unpacker.

  Archives written here open directly with `gpg -d | tar -x` without Perimetr,
  and archives written by `tar -c | gpg --symmetric --cipher-algo AES256` open
  here without external `gpg` or `tar` (needed on Windows).
  """
  import Bitwise
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused}

  @chunk_bits 20
  @chunk_size bsl(1, @chunk_bits)
  @partial_byte 0xE0 + @chunk_bits
  @io_block 262_144
  @s2k_byte 0xFF
  @s2k_count 65_011_712

  @doc """
  Packs `<copies_dir>/<tag>` as a POSIX ustar stream and encrypts it to `dest_path`
  as an OpenPGP AES-256 SEIPD v1 archive. Returns `{:ok, sha256_hex}`.
  """
  def pack_and_encrypt!(copies_dir, tag, dest_path, passphrase) do
    root = Path.join(copies_dir, tag)
    need!(File.dir?(root), "copy folder is missing: " <> tag)

    encrypt_producer!(dest_path, passphrase, fn emit -> write_tar_tree!(copies_dir, tag, emit) end)
  end

  @doc "Encrypts a raw binary payload into an OpenPGP AES-256 archive at `dest_path`."
  def encrypt_binary!(payload, dest_path, passphrase) when is_binary(payload) do
    encrypt_producer!(dest_path, passphrase, fn emit -> emit.(payload) end)
  end

  defp encrypt_producer!(dest_path, passphrase, producer) do
    pass = normalize_passphrase!(passphrase)
    salt = :crypto.strong_rand_bytes(8)
    key = s2k_iterated(:sha256, 32, salt, pass, @s2k_count)
    skesk = <<0x8C, 13, 4, 9, 3, 8, salt::binary-8, @s2k_byte>>

    File.open!(dest_path, [:write, :raw, :binary], fn out ->
      Process.put({__MODULE__, :out_sha}, :crypto.hash_init(:sha256))
      write_out!(out, skesk)

      outer = framer_new(0xD2, <<1>>, fn bytes -> write_out!(out, bytes) end)
      Process.put({__MODULE__, :outer}, outer)
      Process.put({__MODULE__, :cfb}, :crypto.crypto_init(:aes_256_cfb128, key, <<0::128>>, true))
      Process.put({__MODULE__, :mdc}, :crypto.hash_init(:sha))

      <<r::binary-14, b1, b2>> = :crypto.strong_rand_bytes(16)
      encrypt_plain!(<<r::binary-14, b1, b2, b1, b2>>)

      inner = framer_new(0xCB, <<?b, 0, 0::32>>, &encrypt_plain!/1)
      Process.put({__MODULE__, :inner}, inner)

      producer.(fn data ->
        if byte_size(data) > 0 do
          Process.put({__MODULE__, :inner}, framer_push(Process.get({__MODULE__, :inner}), data))
        end
      end)

      framer_close(Process.delete({__MODULE__, :inner}))

      encrypt_plain!(<<0xD3, 0x14>>)
      mdc_digest = :crypto.hash_final(Process.delete({__MODULE__, :mdc}))
      cfb = Process.delete({__MODULE__, :cfb})
      ct_mdc = :crypto.crypto_update(cfb, mdc_digest)
      outer = framer_push(Process.delete({__MODULE__, :outer}), ct_mdc)
      framer_close(outer)

      :ok = :file.sync(out)

      sha =
        Process.delete({__MODULE__, :out_sha})
        |> :crypto.hash_final()
        |> Base.encode16(case: :lower)

      {:ok, sha}
    end)
  after
    for k <- [:out_sha, :outer, :cfb, :mdc, :inner], do: Process.delete({__MODULE__, k})
  end

  defp write_out!(out, bytes) do
    :ok = :file.write(out, bytes)

    Process.put(
      {__MODULE__, :out_sha},
      :crypto.hash_update(Process.get({__MODULE__, :out_sha}), bytes)
    )
  end

  defp encrypt_plain!(plain) do
    Process.put({__MODULE__, :mdc}, :crypto.hash_update(Process.get({__MODULE__, :mdc}), plain))
    ct = :crypto.crypto_update(Process.get({__MODULE__, :cfb}), plain)
    Process.put({__MODULE__, :outer}, framer_push(Process.get({__MODULE__, :outer}), ct))
  end

  ## Packet Framer (RFC 4880 §4.2.2.4 Partial Body Lengths)

  defp framer_new(tag_byte, prefix, sink),
    do: %{tag: tag_byte, started: false, buf: prefix, sink: sink}

  defp framer_push(%{buf: buf} = f, data) do
    flush_chunks(%{f | buf: buf <> data})
  end

  defp flush_chunks(%{buf: buf, started: started, tag: tag, sink: sink} = f)
       when byte_size(buf) > @chunk_size do
    <<chunk::binary-size(@chunk_size), rest::binary>> = buf
    header = if started, do: <<@partial_byte>>, else: <<tag, @partial_byte>>
    sink.(header <> chunk)
    flush_chunks(%{f | buf: rest, started: true})
  end

  defp flush_chunks(f), do: f

  defp framer_close(%{buf: buf, started: false, tag: tag, sink: sink}) do
    sink.(<<tag>> <> encode_new_len(byte_size(buf)) <> buf)
  end

  defp framer_close(%{buf: buf, started: true, sink: sink}) do
    sink.(encode_new_len(byte_size(buf)) <> buf)
  end

  defp encode_new_len(n) when n < 192, do: <<n>>

  defp encode_new_len(n) when n < 8384 do
    v = n - 192
    <<bsr(v, 8) + 192, band(v, 0xFF)>>
  end

  defp encode_new_len(n), do: <<0xFF, n::big-32>>

  ## POSIX ustar Tar Writer

  defp write_tar_tree!(base_dir, rel, emit) do
    full = Path.join(base_dir, rel)
    info = File.lstat!(full, time: :posix)

    case info.type do
      :directory ->
        dir_rel = String.trim_trailing(rel, "/") <> "/"
        emit.(tar_header!(dir_rel, ?5, 0, 0o700, info.mtime))

        for name <- full |> File.ls!() |> Enum.sort() do
          write_tar_tree!(base_dir, rel <> "/" <> name, emit)
        end

      :regular ->
        emit.(tar_header!(rel, ?0, info.size, 0o600, info.mtime))

        written =
          File.open!(full, [:read, :raw, :binary], fn f ->
            stream_file!(f, emit, 0)
          end)

        need!(written == info.size, "file size changed during archive creation: " <> rel)
        rem_bytes = rem(written, 512)
        if rem_bytes > 0, do: emit.(:binary.copy(<<0>>, 512 - rem_bytes))

      _ ->
        raise Refused, "unexpected file type in copy: " <> rel
    end

    if not String.contains?(rel, "/"), do: emit.(<<0::8192>>)
  end

  defp stream_file!(f, emit, acc) do
    case :file.read(f, @io_block) do
      {:ok, chunk} ->
        emit.(chunk)
        stream_file!(f, emit, acc + byte_size(chunk))

      :eof ->
        acc

      {:error, reason} ->
        raise Refused, "cannot read copy file: #{:file.format_error(reason)}"
    end
  end

  defp tar_header!(path, typeflag, size, mode, mtime) do
    {prefix, name} = split_ustar_path!(path)

    pre =
      pad_null(name, 100) <>
        octal(mode, 8) <>
        octal(0, 8) <>
        octal(0, 8) <>
        encode_tar_size(size) <>
        octal(max(mtime, 0), 12)

    post =
      <<typeflag>> <>
        :binary.copy(<<0>>, 100) <>
        "ustar\0" <>
        "00" <>
        :binary.copy(<<0>>, 32) <>
        :binary.copy(<<0>>, 32) <>
        octal(0, 8) <>
        octal(0, 8) <>
        pad_null(prefix, 155) <>
        :binary.copy(<<0>>, 12)

    blank = pre <> "        " <> post
    sum = for <<b <- blank>>, reduce: 0, do: (acc -> acc + b)
    chk = String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>>
    header = pre <> chk <> post
    512 = byte_size(header)
    header
  end

  defp split_ustar_path!(path) when byte_size(path) <= 100, do: {"", path}

  defp split_ustar_path!(path) do
    parts = String.split(path, "/")

    found =
      Enum.find_value(1..(length(parts) - 1)//1, fn idx ->
        pre = parts |> Enum.take(idx) |> Enum.join("/")
        rest = parts |> Enum.drop(idx) |> Enum.join("/")
        if byte_size(pre) <= 155 and byte_size(rest) <= 100, do: {pre, rest}
      end)

    need!(found != nil, "path in copy is too long for tar: " <> path)
    found
  end

  defp pad_null(str, len), do: str <> :binary.copy(<<0>>, len - byte_size(str))

  defp octal(val, width),
    do: String.pad_leading(Integer.to_string(val, 8), width - 1, "0") <> <<0>>

  defp encode_tar_size(size) when size < 0o77777777777, do: octal(size, 12)
  defp encode_tar_size(size), do: <<0x80, 0::24, size::big-64>>

  ## Decryption & Safe Streaming Tar Unpacker

  @doc """
  Decrypts an OpenPGP AES-256 `.tar.gpg` archive, verifies its SHA-1 MDC before
  committing anything, and unpacks the single backup folder into `dest_dir`.
  Returns the full path `<dest_dir>/<tag>`.
  """
  def decrypt_and_unpack!(gpg_path, dest_dir, passphrase) do
    pass = normalize_passphrase!(passphrase)
    need!(File.regular?(gpg_path), "archive file is missing")
    need!(File.dir?(dest_dir), "destination folder is missing")
    stage = Path.join(dest_dir, ".unpack-" <> Files.random(8))
    Files.mkdir!(stage)

    try do
      root_name =
        File.open!(gpg_path, [:read, :raw, :binary], fn f ->
          decrypt_stream!(f, stage, pass)
        end)

      need!(is_binary(root_name) and root_name != "", "archive is empty")
      target = Path.join(dest_dir, root_name)
      need!(not File.exists?(target), "copy already exists: " <> root_name)
      File.rename!(Path.join(stage, root_name), target)
      target
    after
      File.rm_rf!(stage)
    end
  end

  defp decrypt_stream!(f, stage, pass) do
    buf = read_more(f, <<>>, 4096)
    need!(byte_size(buf) >= 16, "damaged outside archive")
    {tag1, body1, buf} = read_full_packet!(f, buf)
    need!(tag1 == 3, "unsupported OpenPGP archive header")
    session_key = derive_session_key!(body1, pass)

    {tag2, mode2, buf} = read_packet_header!(f, buf)
    need!(tag2 == 18, "archive lacks integrity protection")
    {ver_bin, mode2, buf} = pull_packet_bytes!(f, buf, mode2, 1)
    need!(ver_bin == <<1>>, "unsupported encrypted packet version")

    cfb = :crypto.crypto_init(:aes_256_cfb128, session_key, <<0::128>>, false)
    sha1 = :crypto.hash_init(:sha)

    {ct_prefix, mode2, buf} = pull_packet_bytes!(f, buf, mode2, 18)
    need!(byte_size(ct_prefix) == 18, "wrong encryption password or damaged archive")
    prefix = :crypto.crypto_update(cfb, ct_prefix)
    <<_::binary-14, b1, b2, c1, c2>> = prefix
    need!(b1 == c1 and b2 == c2, "wrong encryption password")
    sha1 = :crypto.hash_update(sha1, prefix)

    inner = inner_init(stage)

    try do
      {sha1, tail, inner, rest_buf} =
        stream_seipd!(f, buf, mode2, cfb, sha1, <<>>, inner)

      need!(
        rest_buf == <<>> and read_more(f, <<>>, 1) == <<>>,
        "unexpected trailing data in archive"
      )

      need!(byte_size(tail) == 22, "damaged outside archive")
      <<d3, d14, expected_mdc::binary-20>> = tail
      need!(d3 == 0xD3 and d14 == 0x14, "wrong encryption password or damaged archive")
      actual_mdc = :crypto.hash_update(sha1, <<0xD3, 0x14>>) |> :crypto.hash_final()
      need!(:crypto.hash_equals(actual_mdc, expected_mdc), "damaged outside archive")
      inner_finish!(inner)
    after
      inner_cleanup(inner)
    end
  end

  defp stream_seipd!(f, buf, mode, cfb, sha1, tail, inner) do
    case pull_packet_chunk!(f, buf, mode) do
      {:eof, rest_buf} ->
        {sha1, tail, inner, rest_buf}

      {:chunk, ct, next_mode, next_buf} ->
        pt = :crypto.crypto_update(cfb, ct)
        combined = tail <> pt

        if byte_size(combined) > 22 do
          emit_len = byte_size(combined) - 22
          <<safe::binary-size(^emit_len), new_tail::binary-22>> = combined
          sha1 = :crypto.hash_update(sha1, safe)
          inner = inner_feed!(inner, safe)
          stream_seipd!(f, next_buf, next_mode, cfb, sha1, new_tail, inner)
        else
          stream_seipd!(f, next_buf, next_mode, cfb, sha1, combined, inner)
        end
    end
  end

  ## Inner OpenPGP Packet Unwrapper (Tag 8 Compressed / Tag 11 Literal)

  defp inner_init(stage) do
    %{
      phase: :header,
      buf: <<>>,
      comp_mode: nil,
      z: nil,
      lit_state: :header,
      lit_buf: <<>>,
      lit_mode: nil,
      tar: tar_init(stage)
    }
  end

  defp inner_cleanup(%{z: z, tar: tar}) do
    if z do
      try do
        :zlib.close(z)
      rescue
        _ -> :ok
      end
    end

    tar_cleanup(tar)
  end

  defp inner_feed!(%{phase: :header, buf: buf} = st, data) do
    buf = buf <> data

    case parse_mem_packet_header(buf) do
      :more ->
        %{st | buf: buf}

      {8, comp_mode, rest} ->
        inner_feed!(%{st | phase: :comp_algo, comp_mode: comp_mode, buf: <<>>}, rest)

      {11, lit_mode, rest} ->
        feed_literal!(
          %{st | phase: :literal_direct, lit_state: :meta, lit_mode: lit_mode, buf: <<>>},
          rest
        )

      {other, _, _} ->
        raise Refused, "unexpected inner OpenPGP packet (#{other})"
    end
  end

  defp inner_feed!(%{phase: :comp_algo, buf: buf, comp_mode: mode} = st, data) do
    buf = buf <> data

    case pull_mem_chunk(buf, mode, 1) do
      :more ->
        %{st | buf: buf}

      {:chunk, <<algo>>, next_mode, rest} ->
        z = open_inflater!(algo)
        st = %{st | phase: :compressed, comp_mode: next_mode, z: z, buf: <<>>}
        inner_feed!(st, rest)

      :eof ->
        raise Refused, "damaged compressed packet"
    end
  end

  defp inner_feed!(%{phase: :compressed, buf: buf, comp_mode: mode, z: z} = st, data) do
    drain_compressed!(%{st | buf: buf <> data}, mode, z)
  end

  defp inner_feed!(%{phase: :literal_direct} = st, data) do
    feed_literal!(st, data)
  end

  defp inner_feed!(%{phase: :done, buf: buf} = st, data) do
    need!(byte_size(buf <> data) == 0, "unexpected extra packet inside archive")
    st
  end

  defp drain_compressed!(%{buf: buf} = st, mode, z) do
    case pull_mem_chunk(buf, mode, @io_block) do
      :more ->
        st

      :eof ->
        %{st | phase: :done, buf: <<>>}

      {:chunk, chunk, next_mode, rest} ->
        inflated =
          if z == :none do
            chunk
          else
            try do
              IO.iodata_to_binary(:zlib.inflate(z, chunk))
            rescue
              _ -> raise Refused, "damaged compressed stream"
            end
          end

        st = %{st | buf: rest, comp_mode: next_mode}
        st = feed_literal_packet!(st, inflated)
        drain_compressed!(st, next_mode, z)
    end
  end

  defp open_inflater!(0), do: :none

  defp open_inflater!(1) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, -15)
    z
  end

  defp open_inflater!(2) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, 15)
    z
  end

  defp open_inflater!(other), do: raise(Refused, "unsupported compression (#{other})")

  defp feed_literal_packet!(%{lit_state: :header, lit_buf: lbuf} = st, data) do
    lbuf = lbuf <> data

    case parse_mem_packet_header(lbuf) do
      :more ->
        %{st | lit_buf: lbuf}

      {11, lit_mode, rest} ->
        feed_literal!(%{st | lit_state: :meta, lit_mode: lit_mode, lit_buf: <<>>}, rest)

      {other, _, _} ->
        raise Refused, "unexpected literal packet (#{other})"
    end
  end

  defp feed_literal_packet!(st, data), do: feed_literal!(st, data)

  defp feed_literal!(%{lit_state: :meta, lit_buf: lbuf, lit_mode: mode} = st, data) do
    lbuf = lbuf <> data

    case pull_mem_literal_meta(lbuf, mode) do
      :more ->
        %{st | lit_buf: lbuf}

      {:ok, next_mode, rest} ->
        drain_literal!(%{st | lit_state: :body, lit_mode: next_mode, lit_buf: <<>>}, rest)
    end
  end

  defp feed_literal!(%{lit_state: :body} = st, data), do: drain_literal!(st, data)

  defp feed_literal!(%{lit_state: :done} = st, data) do
    need!(data == <<>>, "unexpected trailing literal data")
    st
  end

  defp drain_literal!(%{lit_buf: lbuf, lit_mode: mode, tar: tar} = st, data) do
    lbuf = lbuf <> data

    case pull_mem_chunk(lbuf, mode, @io_block) do
      :more ->
        %{st | lit_buf: lbuf}

      :eof ->
        %{st | lit_state: :done, lit_buf: <<>>}

      {:chunk, chunk, next_mode, rest} ->
        tar = tar_feed!(tar, chunk)
        drain_literal!(%{st | lit_buf: <<>>, lit_mode: next_mode, tar: tar}, rest)
    end
  end

  defp pull_mem_literal_meta(buf, mode) do
    case pull_mem_exact(buf, mode, 2) do
      :more ->
        :more

      {<<_fmt, name_len>>, mode1, rest1} ->
        case pull_mem_exact(rest1, mode1, name_len + 4) do
          :more -> :more
          {_, mode2, rest2} -> {:ok, mode2, rest2}
        end
    end
  end

  defp pull_mem_exact(buf, mode, needed), do: do_pull_mem_exact(buf, mode, needed, <<>>)

  defp do_pull_mem_exact(buf, mode, 0, acc), do: {acc, mode, buf}

  defp do_pull_mem_exact(buf, mode, needed, acc) do
    case pull_mem_chunk(buf, mode, needed) do
      :more ->
        :more

      :eof ->
        raise Refused, "truncated literal packet"

      {:chunk, part, next_mode, rest} ->
        do_pull_mem_exact(rest, next_mode, needed - byte_size(part), acc <> part)
    end
  end

  defp inner_finish!(%{lit_state: lit_state, z: z, tar: tar}) do
    need!(lit_state in [:body, :done], "archive contains no data")

    if z not in [nil, :none] do
      try do
        :zlib.inflateEnd(z)
      rescue
        _ -> :ok
      after
        :zlib.close(z)
      end
    end

    tar_finish!(tar)
  end

  ## Streaming Tar Unpacker

  defp tar_init(stage) do
    %{
      stage: stage,
      root: nil,
      dirs: MapSet.new(),
      state: :header,
      buf: <<>>,
      override_path: nil,
      handle: nil,
      remaining: 0,
      pad: 0,
      meta_kind: nil,
      meta_acc: <<>>
    }
  end

  defp tar_cleanup(%{handle: handle}) do
    if handle, do: :file.close(handle)
  end

  defp tar_finish!(%{state: state, handle: handle, root: root}) do
    if handle, do: :file.close(handle)
    need!(state in [:header, :eof] and is_binary(root), "truncated tar stream")
    root
  end

  defp tar_feed!(%{state: :eof} = t, _data), do: t

  defp tar_feed!(%{state: :header, buf: buf} = t, data) do
    buf = buf <> data

    if byte_size(buf) < 512 do
      %{t | buf: buf}
    else
      <<hdr::binary-512, rest::binary>> = buf

      if hdr == <<0::4096>> do
        %{t | state: :eof, buf: <<>>}
      else
        t = start_tar_entry!(%{t | buf: <<>>}, hdr)
        tar_feed!(t, rest)
      end
    end
  end

  defp tar_feed!(%{state: :file, remaining: 0, pad: pad, handle: h, buf: buf} = t, data) do
    if h do
      :ok = :file.sync(h)
      :ok = :file.close(h)
    end

    t = %{t | handle: nil}
    buf = buf <> data

    if byte_size(buf) < pad do
      %{t | state: :pad, buf: buf}
    else
      <<_::binary-size(^pad), rest::binary>> = buf
      tar_feed!(%{t | state: :header, pad: 0, buf: <<>>}, rest)
    end
  end

  defp tar_feed!(%{state: :file, remaining: rem_len, handle: h} = t, data)
       when byte_size(data) > 0 do
    take = min(rem_len, byte_size(data))
    <<part::binary-size(^take), rest::binary>> = data
    :ok = :file.write(h, part)
    tar_feed!(%{t | remaining: rem_len - take}, rest)
  end

  defp tar_feed!(%{state: :file} = t, <<>>), do: t

  defp tar_feed!(%{state: :pad, pad: pad, buf: buf} = t, data) do
    buf = buf <> data

    if byte_size(buf) < pad do
      %{t | buf: buf}
    else
      <<_::binary-size(^pad), rest::binary>> = buf
      tar_feed!(%{t | state: :header, pad: 0, buf: <<>>}, rest)
    end
  end

  defp tar_feed!(
         %{state: :meta, remaining: 0, pad: pad, meta_kind: kind, meta_acc: macc, buf: buf} = t,
         data
       ) do
    buf = buf <> data

    if byte_size(buf) < pad do
      %{t | buf: buf}
    else
      <<_::binary-size(^pad), rest::binary>> = buf
      override = apply_tar_meta(kind, macc, t.override_path)

      tar_feed!(
        %{
          t
          | state: :header,
            pad: 0,
            meta_kind: nil,
            meta_acc: <<>>,
            override_path: override,
            buf: <<>>
        },
        rest
      )
    end
  end

  defp tar_feed!(%{state: :meta, remaining: rem_len, meta_acc: macc} = t, data)
       when byte_size(data) > 0 do
    need!(byte_size(macc) + rem_len <= 65_536, "oversized tar metadata")
    take = min(rem_len, byte_size(data))
    <<part::binary-size(^take), rest::binary>> = data
    tar_feed!(%{t | remaining: rem_len - take, meta_acc: macc <> part}, rest)
  end

  defp tar_feed!(%{state: :meta} = t, <<>>), do: t

  defp start_tar_entry!(t, hdr) do
    verify_tar_checksum!(hdr)

    <<raw_name::binary-100, _mode::binary-8, _uid::binary-8, _gid::binary-8, raw_size::binary-12,
      _mtime::binary-12, _chk::binary-8, typeflag, _link::binary-100, magic::binary-6,
      _ver::binary-2, _rest::binary-64, _dev::binary-16, raw_prefix::binary-155, _::binary-12>> =
      hdr

    size = parse_tar_size!(raw_size)
    pad = rem(512 - rem(size, 512), 512)

    cond do
      typeflag in [?x, ?g, ?L] ->
        %{t | state: :meta, remaining: size, pad: pad, meta_kind: typeflag, meta_acc: <<>>}

      typeflag in [?5, ?0, 0] ->
        raw_path =
          t.override_path ||
            join_ustar_name(
              if(String.starts_with?(magic, "ustar"), do: cstr(raw_prefix), else: ""),
              cstr(raw_name)
            )

        clean = raw_path |> String.trim_trailing("/") |> Files.relative!()
        [top | _] = parts = String.split(clean, "/")
        need!(t.root in [nil, top], "archive must contain a single copy folder")
        t = %{t | root: top, override_path: nil}

        if typeflag == ?5 do
          need!(size == 0, "directory entry with body")
          t = ensure_tar_dirs!(t, parts)
          %{t | state: :header}
        else
          parent_parts = Enum.drop(parts, -1)
          need!(parent_parts != [], "unexpected file outside copy folder")
          t = ensure_tar_dirs!(t, parent_parts)
          dest = Path.join(t.stage, clean)
          need!(not File.exists?(dest), "duplicate file in archive: " <> clean)
          {:ok, h} = File.open(dest, [:write, :exclusive, :raw, :binary])
          if not Files.windows?(), do: File.chmod!(dest, 0o600)
          %{t | state: :file, handle: h, remaining: size, pad: pad}
        end

      true ->
        raise Refused, "unsafe entry in archive"
    end
  end

  defp ensure_tar_dirs!(t, parts) do
    Enum.reduce(1..length(parts)//1, t, fn idx, acc ->
      rel = parts |> Enum.take(idx) |> Enum.join("/")

      if MapSet.member?(acc.dirs, rel) do
        acc
      else
        Files.mkdir!(Path.join(acc.stage, rel))
        %{acc | dirs: MapSet.put(acc.dirs, rel)}
      end
    end)
  end

  defp apply_tar_meta(?g, _data, prev), do: prev
  defp apply_tar_meta(?L, data, _prev), do: cstr(data)

  defp apply_tar_meta(?x, data, prev) do
    parse_pax_path(data) || prev
  end

  defp parse_pax_path(<<>>), do: nil

  defp parse_pax_path(data) do
    case :binary.split(data, " ") do
      [len_str, rest] ->
        with {len, ""} when len > byte_size(len_str) + 1 and len <= byte_size(data) <-
               Integer.parse(len_str) do
          body_len = len - byte_size(len_str) - 1
          <<record::binary-size(^body_len), tail::binary>> = rest
          record = String.trim_trailing(record, "\n")

          case record do
            "path=" <> path -> path
            _ -> parse_pax_path(tail)
          end
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp verify_tar_checksum!(<<pre::binary-148, chk_field::binary-8, post::binary-356>>) do
    expected = parse_octal!(chk_field)
    blank = pre <> "        " <> post
    unsigned = for <<b <- blank>>, reduce: 0, do: (acc -> acc + b)
    signed = for <<b::signed-8 <- blank>>, reduce: 0, do: (acc -> acc + b)
    need!(expected in [unsigned, signed], "damaged tar header in archive")
  end

  defp parse_tar_size!(<<0x80, 0::24, size::big-64>>), do: size
  defp parse_tar_size!(field), do: parse_octal!(field)

  defp parse_octal!(field) do
    text = field |> cstr() |> String.trim()

    if text == "" do
      0
    else
      case Integer.parse(text, 8) do
        {n, ""} when n >= 0 -> n
        _ -> raise Refused, "damaged tar header in archive"
      end
    end
  end

  defp join_ustar_name("", name), do: name
  defp join_ustar_name(prefix, name), do: prefix <> "/" <> name

  defp cstr(bin) do
    case :binary.split(bin, <<0>>) do
      [head | _] -> head
      _ -> bin
    end
  end

  ## OpenPGP Packet Framing & S2K Helpers

  defp derive_session_key!(<<4, 9, s2k_type, hash_id, rest::binary>>, pass) do
    hash = s2k_hash!(hash_id)

    {s2k_key, esk} =
      case s2k_type do
        3 ->
          need!(byte_size(rest) >= 9, "damaged key packet")
          <<salt::binary-8, c, tail::binary>> = rest
          count = bsl(16 + band(c, 15), bsr(c, 4) + 6)
          {s2k_iterated(hash, 32, salt, pass, count), tail}

        1 ->
          need!(byte_size(rest) >= 8, "damaged key packet")
          <<salt::binary-8, tail::binary>> = rest
          {s2k_iterated(hash, 32, salt, pass, byte_size(salt) + byte_size(pass)), tail}

        0 ->
          {s2k_iterated(hash, 32, <<>>, pass, byte_size(pass)), rest}

        _ ->
          raise Refused, "unsupported OpenPGP S2K mode"
      end

    case esk do
      <<>> ->
        s2k_key

      <<_::binary-33>> ->
        case :crypto.crypto_one_time(:aes_256_cfb128, s2k_key, <<0::128>>, esk, false) do
          <<9, sk::binary-32>> -> sk
          _ -> raise Refused, "wrong encryption password"
        end

      _ ->
        raise Refused, "unsupported session key packet"
    end
  end

  defp derive_session_key!(_, _),
    do: raise(Refused, "unsupported OpenPGP cipher (AES-256 expected)")

  defp s2k_hash!(8), do: :sha256
  defp s2k_hash!(10), do: :sha512
  defp s2k_hash!(9), do: :sha384
  defp s2k_hash!(2), do: :sha
  defp s2k_hash!(other), do: raise(Refused, "unsupported OpenPGP S2K hash (#{other})")

  defp s2k_iterated(hash, key_len, salt, pass, count) do
    unit = salt <> pass
    total = max(count, byte_size(unit))
    block = repeat_to_at_least(unit, 65_536)
    derive_passes(hash, key_len, block, total, 0, <<>>)
  end

  defp derive_passes(_hash, key_len, _block, _total, _pass_idx, acc)
       when byte_size(acc) >= key_len,
       do: binary_part(acc, 0, key_len)

  defp derive_passes(hash, key_len, block, total, pass_idx, acc) do
    ctx = :crypto.hash_init(hash)
    ctx = if pass_idx > 0, do: :crypto.hash_update(ctx, :binary.copy(<<0>>, pass_idx)), else: ctx
    digest = feed_s2k(ctx, block, total) |> :crypto.hash_final()
    derive_passes(hash, key_len, block, total, pass_idx + 1, acc <> digest)
  end

  defp feed_s2k(ctx, _block, 0), do: ctx

  defp feed_s2k(ctx, block, remaining) when remaining >= byte_size(block) do
    feed_s2k(:crypto.hash_update(ctx, block), block, remaining - byte_size(block))
  end

  defp feed_s2k(ctx, block, remaining) do
    :crypto.hash_update(ctx, binary_part(block, 0, remaining))
  end

  defp repeat_to_at_least(unit, target) when byte_size(unit) >= target, do: unit
  defp repeat_to_at_least(unit, target), do: :binary.copy(unit, div(target, byte_size(unit)) + 1)

  defp normalize_passphrase!(passphrase) do
    pass = passphrase |> to_string() |> String.trim_trailing("\n") |> String.trim_trailing("\r")
    need!(pass != "", "missing encryption password")
    pass
  end

  defp read_full_packet!(f, buf) do
    {tag, mode, buf} = read_packet_header!(f, buf)
    {body, :done, buf} = pull_all_packet_bytes!(f, buf, mode, <<>>)
    {tag, body, buf}
  end

  defp pull_all_packet_bytes!(f, buf, mode, acc) do
    case pull_packet_chunk!(f, buf, mode) do
      {:eof, rest} -> {acc, :done, rest}
      {:chunk, chunk, next_mode, rest} -> pull_all_packet_bytes!(f, rest, next_mode, acc <> chunk)
    end
  end

  defp read_packet_header!(f, buf) do
    buf = read_more(f, buf, 6)

    case parse_mem_packet_header(buf) do
      :more -> raise Refused, "truncated OpenPGP packet header"
      {tag, mode, rest} -> {tag, mode, rest}
    end
  end

  defp parse_mem_packet_header(<<>>), do: :more

  defp parse_mem_packet_header(<<ctb, rest::binary>>) do
    need!(band(ctb, 0x80) != 0, "invalid OpenPGP packet header")

    if band(ctb, 0x40) != 0 do
      tag = band(ctb, 0x3F)
      parse_new_len(tag, rest)
    else
      tag = band(bsr(ctb, 2), 0x0F)
      parse_old_len(tag, band(ctb, 0x03), rest)
    end
  end

  defp parse_new_len(_tag, <<>>), do: :more
  defp parse_new_len(tag, <<b, rest::binary>>) when b < 192, do: {tag, {:fixed, b}, rest}

  defp parse_new_len(_tag, <<b, rest::binary>>) when b < 224 and byte_size(rest) < 1, do: :more

  defp parse_new_len(tag, <<b1, b2, rest::binary>>) when b1 < 224 do
    len = bsl(b1 - 192, 8) + b2 + 192
    {tag, {:fixed, len}, rest}
  end

  defp parse_new_len(tag, <<b, rest::binary>>) when b >= 224 and b < 255 do
    {tag, {:partial, bsl(1, band(b, 0x1F))}, rest}
  end

  defp parse_new_len(_tag, <<255, rest::binary>>) when byte_size(rest) < 4, do: :more
  defp parse_new_len(tag, <<255, len::big-32, rest::binary>>), do: {tag, {:fixed, len}, rest}

  defp parse_old_len(_tag, 0, <<>>), do: :more
  defp parse_old_len(tag, 0, <<len, rest::binary>>), do: {tag, {:fixed, len}, rest}
  defp parse_old_len(_tag, 1, rest) when byte_size(rest) < 2, do: :more
  defp parse_old_len(tag, 1, <<len::big-16, rest::binary>>), do: {tag, {:fixed, len}, rest}
  defp parse_old_len(_tag, 2, rest) when byte_size(rest) < 4, do: :more
  defp parse_old_len(tag, 2, <<len::big-32, rest::binary>>), do: {tag, {:fixed, len}, rest}
  defp parse_old_len(tag, 3, rest), do: {tag, :indeterminate, rest}

  defp pull_packet_bytes!(f, buf, mode, count) do
    do_pull_bytes!(f, buf, mode, count, <<>>)
  end

  defp do_pull_bytes!(_f, buf, mode, 0, acc), do: {acc, mode, buf}

  defp do_pull_bytes!(f, buf, mode, needed, acc) do
    case pull_packet_chunk!(f, buf, mode, needed) do
      {:eof, _} ->
        raise Refused, "truncated OpenPGP packet"

      {:chunk, chunk, next_mode, next_buf} ->
        do_pull_bytes!(f, next_buf, next_mode, needed - byte_size(chunk), acc <> chunk)
    end
  end

  defp pull_packet_chunk!(f, buf, mode, max_take \\ @io_block)

  defp pull_packet_chunk!(_f, buf, {:fixed, 0}, _max), do: {:eof, buf}

  defp pull_packet_chunk!(f, buf, {:fixed, rem_len}, max_take) do
    want = min(rem_len, max_take)
    buf = read_more(f, buf, min(want, 65_536))
    need!(byte_size(buf) > 0, "truncated OpenPGP packet")
    take = min(want, byte_size(buf))
    <<chunk::binary-size(^take), rest::binary>> = buf
    {:chunk, chunk, {:fixed, rem_len - take}, rest}
  end

  defp pull_packet_chunk!(f, buf, {:partial, 0}, max_take) do
    buf = read_more(f, buf, 5)

    case parse_new_len(0, buf) do
      :more -> raise Refused, "truncated OpenPGP partial length"
      {0, next_mode, rest} -> pull_packet_chunk!(f, rest, next_mode, max_take)
    end
  end

  defp pull_packet_chunk!(f, buf, {:partial, rem_len}, max_take) do
    want = min(rem_len, max_take)
    buf = read_more(f, buf, min(want, 65_536))
    need!(byte_size(buf) > 0, "truncated OpenPGP partial body")
    take = min(want, byte_size(buf))
    <<chunk::binary-size(^take), rest::binary>> = buf
    {:chunk, chunk, {:partial, rem_len - take}, rest}
  end

  defp pull_packet_chunk!(f, buf, :indeterminate, max_take) do
    buf = read_more(f, buf, min(max_take, 65_536))

    if buf == <<>> do
      {:eof, <<>>}
    else
      take = min(max_take, byte_size(buf))
      <<chunk::binary-size(^take), rest::binary>> = buf
      {:chunk, chunk, :indeterminate, rest}
    end
  end

  defp pull_mem_chunk(_buf, {:fixed, 0}, _max), do: :eof
  defp pull_mem_chunk(<<>>, {:fixed, _}, _max), do: :more

  defp pull_mem_chunk(buf, {:fixed, rem_len}, max_take) do
    take = min(min(rem_len, max_take), byte_size(buf))
    <<chunk::binary-size(^take), rest::binary>> = buf
    {:chunk, chunk, {:fixed, rem_len - take}, rest}
  end

  defp pull_mem_chunk(buf, {:partial, 0}, max_take) do
    case parse_new_len(0, buf) do
      :more -> :more
      {0, next_mode, rest} -> pull_mem_chunk(rest, next_mode, max_take)
    end
  end

  defp pull_mem_chunk(<<>>, {:partial, _}, _max), do: :more

  defp pull_mem_chunk(buf, {:partial, rem_len}, max_take) do
    take = min(min(rem_len, max_take), byte_size(buf))
    <<chunk::binary-size(^take), rest::binary>> = buf
    {:chunk, chunk, {:partial, rem_len - take}, rest}
  end

  defp pull_mem_chunk(<<>>, :indeterminate, _max), do: :more

  defp pull_mem_chunk(buf, :indeterminate, max_take) do
    take = min(max_take, byte_size(buf))
    <<chunk::binary-size(^take), rest::binary>> = buf
    {:chunk, chunk, :indeterminate, rest}
  end

  defp read_more(_f, buf, min_bytes) when byte_size(buf) >= min_bytes, do: buf

  defp read_more(f, buf, min_bytes) do
    case :file.read(f, max(@io_block, min_bytes - byte_size(buf))) do
      {:ok, more} -> read_more(f, buf <> more, min_bytes)
      :eof -> buf
      {:error, reason} -> raise Refused, "cannot read archive: #{:file.format_error(reason)}"
    end
  end
end
