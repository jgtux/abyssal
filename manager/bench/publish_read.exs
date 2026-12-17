# Publish + read benchmark across the three compression profiles.
#
#   cd manager && mix run --no-start bench/publish_read.exs [--size-mb 128] [--mix mixed]
#
# Answers README's "compression strategy evaluation" focus question with
# numbers: what each profile costs at publish time, what it buys in archive
# size, and what it costs again at read time -- through the real path, i.e.
# mkdwarfs for the build, the dwarfs FUSE driver for the mount, and
# Reader.read_range's pread for the reads (the same call ManagerServer makes;
# only the gRPC hop is excluded).
#
# --no-start on purpose: the release/mount/decrypt roots and the gRPC port are
# pointed at a throwaway dir and a free port *before* the application boots,
# so this never touches a dev manager's datasets, mounts or listener -- the
# same isolation the test suite gets from Abyssal.Test.IsolatedRoots.
#
# The generated dataset is deliberately mixed, because a benchmark that is all
# one kind of data answers the wrong question. --mix picks the proportions:
#   mixed (default)  25% big text, 45% small text, 30% incompressible
#   text             25% big text, 75% small text -- what the profiles are for
#   random           25% big random, 75% small random -- the floor no
#                    compression level can bea
#
# big/mixed.dat is the entry the sequential and random reads go through (25%
# of the dataset, one file); text/*.txt and random/*.bin are the small files.

defmodule Abyssal.Bench do
  alias Abyssal.Datasets.{Mounts, Publisher, Reader}

  @words ~w(abyssal dataset archive zfs dwarfs immutable publish snapshot
            recovery key share threshold pool capacity checksum scrub replica
            block window dedup entry manifest release version stripe)

  @big_entry "big/mixed.dat"
  @text_dir "text"
  @random_dir "random"

  def main(argv) do
    {opts, _rest, _invalid} =
      OptionParser.parse(argv, strict: [size_mb: :integer, reads: :integer, mix: :string])

    size_mb = opts[:size_mb] || 128
    reads = opts[:reads] || 200
    mix = parse_mix(opts[:mix])

    tmp = Path.join(System.tmp_dir!(), "abyssal_bench_#{System.unique_integer([:positive])}")
    src = Path.join(tmp, "src")

    isolate!(tmp)
    boot!()

    total = size_mb * 1024 * 1024
    IO.puts("generating #{size_mb} MiB (#{mix} mix) in #{src} ...")
    {generate_us, entries} = :timer.tc(fn -> generate(src, total, mix) end)
    IO.puts("generated #{entries} entries in #{seconds(generate_us)}s")
    report_uniqueness(src)
    IO.puts("")

    source_bytes = total
    rows = Enum.map([:hot, :balanced, :archive], &bench_profile(&1, src, source_bytes, reads))

    print_table(rows)

    Mounts.unmount_all()
    File.rm_rf!(tmp)
    :ok
  end

  ## isolation + boot

  defp isolate!(tmp) do
    for {key, sub} <- [
          {:release_root, "releases"},
          {:mount_root, "mnt"},
          {:decrypt_root, "shm"}
        ] do
      dir = Path.join(tmp, sub)
      File.mkdir_p!(dir)
      Application.put_env(:abyssal, key, dir)
    end

    # The dir backend: a pool-backed release store would add zfs create/set/
    # snapshot to the publish column, which is a different question (and needs
    # root). Read performance is identical either way -- both hand Reader the
    # same mountpoint.
    Application.put_env(:abyssal, :release_backend, :dir)

    # A free port, so a manager already running on 50051 isn't a conflict.
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    Application.put_env(:abyssal, :grpc_port, port)
  end

  defp boot! do
    {:ok, _} = Application.ensure_all_started(:abyssal)
  end

  ## dataset generation

  defp parse_mix(nil), do: :mixed
  defp parse_mix("mixed"), do: :mixed
  defp parse_mix("text"), do: :text
  defp parse_mix("random"), do: :random
  defp parse_mix(other), do: raise("--mix must be mixed, text or random, got: #{inspect(other)}")

  defp generate(src, total, mix) do
    {big_kind, big_pct, text_pct, _random_pct} =
      case mix do
        :mixed -> {:text, 25, 45, 30}
        :text -> {:text, 25, 75, 0}
        :random -> {:random, 25, 0, 75}
      end

    big_bytes = div(total * big_pct, 100)
    text_bytes = div(total * text_pct, 100)
    random_bytes = total - big_bytes - text_bytes

    case big_kind do
      # Each file gets its own disjoint seed space. The first version of this
      # generator only offset each file's start seed by 1, which made every
      # text file a shifted copy of its predecessor; mkdwarfs deduplicated 30
      # files down to roughly one and the reported ratio was ~3x what the
      # data supports (19-25x instead of ~7x). report_uniqueness/1 is the
      # guard against that class of mistake.
      :text -> write_text(Path.join(src, @big_entry), big_bytes, 1_000_000)
      :random -> write_random(Path.join(src, @big_entry), big_bytes)
    end

    text_files = if text_bytes > 0, do: 30, else: 0
    random_files = if random_bytes > 0, do: 6, else: 0

    Enum.each(1..text_files//1, fn i ->
      write_text(
        Path.join(src, "#{@text_dir}/file_#{pad(i)}.txt"),
        div(text_bytes, text_files),
        10_000 * i
      )
    end)

    Enum.each(1..random_files//1, fn i ->
      write_random(
        Path.join(src, "#{@random_dir}/blob_#{pad(i)}.bin"),
        div(random_bytes, random_files)
      )
    end)

    1 + text_files + random_files
  end

  # A benchmark corpus that DwarFS deduplicates is measuring dedup, not
  # compression. Hash every 64 KiB slice of every generated file and report
  # how much of the corpus is actually distinct -- 100% is what a synthetic
  # corpus must show, or the ratio numbers below are fiction.
  @slice_size 65_536

  defp report_uniqueness(src) do
    hashes =
      for path <- Path.wildcard(Path.join(src, "**/*")),
          File.regular?(path),
          slice <- slices(File.read!(path)) do
        :crypto.hash(:sha256, slice)
      end

    unique = hashes |> Enum.uniq() |> length()
    total = length(hashes)
    distinct_pct = if total == 0, do: 100.0, else: 100.0 * unique / total

    IO.puts(
      "corpus: #{total} x 64 KiB slices, #{unique} distinct (#{:erlang.float_to_binary(distinct_pct, decimals: 1)}%)"
    )

    if distinct_pct < 99.0 do
      raise "generated corpus is #{:erlang.float_to_binary(100 - distinct_pct, decimals: 1)}% duplicate slices -- " <>
              "ratios below would measure dedup, not compression"
    end
  end

  defp slices(binary), do: do_slices(binary, [])

  defp do_slices(<<slice::binary-size(@slice_size), rest::binary>>, acc),
    do: do_slices(rest, [slice | acc])

  defp do_slices(_rest, acc), do: Enum.reverse(acc)

  defp write_text(path, bytes, seed) do
    File.mkdir_p!(Path.dirname(path))

    File.open!(path, [:write, :raw, :binary], fn io ->
      write_text_chunks(io, bytes, seed)
    end)
  end

  defp write_text_chunks(_io, remaining, _seed) when remaining <= 0, do: :ok

  defp write_text_chunks(io, remaining, seed) do
    chunk = text_block(seed, min(remaining, 64 * 1024))
    :ok = IO.binwrite(io, chunk)
    write_text_chunks(io, remaining - byte_size(chunk), seed + 1)
  end

  # Pseudo-prose: varied words (compressible, not a repeated constant, so
  # DwarFS dedup can't collapse it to nothing) plus a counter that changes
  # every line, so no two blocks are identical.
  defp text_block(seed, target) do
    :rand.seed(:exsss, {seed, seed * 31 + 7, seed * 17 + 5})
    lines = build_lines([], 0, target, 1)
    binary_part(IO.iodata_to_binary(lines), 0, target)
  end

  defp build_lines(acc, size, target, _line_no) when size >= target, do: Enum.reverse(acc)

  defp build_lines(acc, size, target, line_no) do
    line = "#{line_no} " <> Enum.map_join(1..12, " ", fn _ -> Enum.random(@words) end) <> "\n"
    build_lines([line | acc], size + byte_size(line), target, line_no + 1)
  end

  defp write_random(path, bytes) do
    File.mkdir_p!(Path.dirname(path))

    File.open!(path, [:write, :raw, :binary], fn io ->
      write_random_chunks(io, bytes)
    end)
  end

  defp write_random_chunks(_io, remaining) when remaining <= 0, do: :ok

  defp write_random_chunks(io, remaining) do
    n = min(remaining, 1_048_576)
    :ok = IO.binwrite(io, :crypto.strong_rand_bytes(n))
    write_random_chunks(io, remaining - n)
  end

  ## one profile

  defp bench_profile(profile, src, source_bytes, reads) do
    version = "bench-#{profile}"

    {publish_us, {:ok, manifest}} =
      :timer.tc(fn -> Publisher.publish("bench", version, src, compression_profile: profile) end)

    archive_bytes = File.stat!(manifest.archive_path).size

    # publish auto-mounts a plaintext dataset, so unmount first or the mount
    # column would measure ensure_mounted's already-mounted fast path.
    :ok = Mounts.unmount("bench", version)
    {mount_us, {:ok, mountpoint}} = :timer.tc(fn -> Mounts.ensure_mounted(manifest, nil) end)

    big_size = File.stat!(Path.join(mountpoint, @big_entry)).size
    chunk = 1_048_576

    # Two passes: the first is cold for the dwarfs block cache the fresh mount
    # starts with, the second is warm.
    {cold_us, _} =
      :timer.tc(fn -> sequential_scan(mountpoint, @big_entry, big_size, chunk) end)

    {warm_us, _} =
      :timer.tc(fn -> sequential_scan(mountpoint, @big_entry, big_size, chunk) end)

    random_latencies = random_reads(mountpoint, @big_entry, big_size, reads)
    small_latencies = small_file_reads(mountpoint, reads)

    :ok = Mounts.unmount("bench", version)

    %{
      profile: profile,
      # Includes the plaintext auto-mount publish does itself; the mount column
      # below is a separate cold remount after an explicit unmount.
      publish_us: publish_us,
      archive_bytes: archive_bytes,
      ratio: source_bytes / archive_bytes,
      mount_us: mount_us,
      cold_mb_s: megabytes_per_second(big_size, cold_us),
      warm_mb_s: megabytes_per_second(big_size, warm_us),
      random_median_us: percentile(random_latencies, 0.5),
      random_p95_us: percentile(random_latencies, 0.95),
      small_median_us: percentile(small_latencies, 0.5),
      small_p95_us: percentile(small_latencies, 0.95)
    }
  end

  defp sequential_scan(mountpoint, entry, size, chunk) do
    scan(mountpoint, entry, 0, size, chunk, 0)
  end

  defp scan(_mountpoint, _entry, offset, size, _chunk, acc) when offset >= size, do: acc

  defp scan(mountpoint, entry, offset, size, chunk, acc) do
    length = min(chunk, size - offset)
    {:ok, data, _eof} = Reader.read_range(mountpoint, entry, offset, length)
    scan(mountpoint, entry, offset + length, size, chunk, acc + byte_size(data))
  end

  defp random_reads(mountpoint, entry, size, count) do
    length = 32 * 1024

    for _ <- 1..count do
      offset = :rand.uniform(size - length)

      {us, {:ok, _, _}} =
        :timer.tc(fn -> Reader.read_range(mountpoint, entry, offset, length) end)

      us
    end
    |> Enum.sort()
  end

  defp small_file_reads(mountpoint, count) do
    entries =
      (@text_dir <> "/*.txt")
      |> then(fn glob -> Path.wildcard(Path.join(mountpoint, glob)) end)
      |> Enum.map(&Path.relative_to(&1, mountpoint))

    # The random mix has no text files; fall back to the random blobs so the
    # column still means "small file reads" rather than crashing.
    entries =
      if entries == [] do
        Path.wildcard(Path.join(mountpoint, @random_dir <> "/*.bin"))
        |> Enum.map(&Path.relative_to(&1, mountpoint))
      else
        entries
      end

    for i <- 1..count do
      entry = Enum.at(entries, rem(i, length(entries)))
      {us, {:ok, _, _}} = :timer.tc(fn -> Reader.read_range(mountpoint, entry, 0, 4096) end)
      us
    end
    |> Enum.sort()
  end

  ## reporting

  defp print_table(rows) do
    header = [
      "profile",
      "publish s",
      "archive",
      "ratio",
      "mount ms",
      "seq cold MB/s",
      "seq warm MB/s",
      "rand med/p95 ms",
      "small med/p95 ms"
    ]

    body =
      Enum.map(rows, fn r ->
        [
          Atom.to_string(r.profile),
          seconds(r.publish_us),
          mb(r.archive_bytes),
          "#{:erlang.float_to_binary(r.ratio, decimals: 1)}x",
          ms(r.mount_us),
          mb_s(r.cold_mb_s),
          mb_s(r.warm_mb_s),
          "#{ms(r.random_median_us)}/#{ms(r.random_p95_us)}",
          "#{ms(r.small_median_us)}/#{ms(r.small_p95_us)}"
        ]
      end)

    widths =
      [header | body]
      |> Enum.zip()
      |> Enum.map(fn col ->
        col |> Tuple.to_list() |> Enum.map(&String.length/1) |> Enum.max()
      end)

    print_row(header, widths)
    IO.puts(Enum.map_join(widths, "  ", fn w -> String.duplicate("-", w) end))
    Enum.each(body, &print_row(&1, widths))

    IO.puts("")

    IO.puts("""
    publish s includes the mount publish does itself; mount ms is a cold remount
    after an explicit unmount. seq cold/warm are two passes over the same 25%
    big file, 1 MiB preads. rand = 32 KiB preads at random offsets in that file;
    small = 4 KiB reads of the 30 text files. Page cache was NOT dropped between
    profiles (needs root), so the first read of each archive still benefits from
    the publish that just wrote it -- treat the read columns as an upper bound
    and compare profiles against each other, not against a cold-cache ideal.
    """)
  end

  defp print_row(cells, widths) do
    IO.puts(
      cells
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
    )
  end

  ## units

  defp seconds(us), do: :erlang.float_to_binary(us / 1_000_000, decimals: 2)
  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 2)
  defp mb(bytes), do: :erlang.float_to_binary(bytes / 1_048_576, decimals: 1) <> " MiB"
  defp mb_s(nil), do: "n/a"
  defp mb_s(value), do: :erlang.float_to_binary(value, decimals: 1)
  defp megabytes_per_second(_bytes, 0), do: nil

  defp megabytes_per_second(bytes, us),
    do: bytes / 1_048_576 / (us / 1_000_000)

  defp percentile([], _p), do: 0

  defp percentile(sorted, p) do
    idx = round(p * (length(sorted) - 1))
    Enum.at(sorted, idx)
  end

  defp pad(i), do: i |> Integer.to_string() |> String.pad_leading(2, "0")
end

Abyssal.Bench.main(System.argv())
