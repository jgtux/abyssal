# Manifest signing cost: ML-DSA-65 (OTP's :crypto) over the canonical manifest
# payload, plus the concurrency behaviour of the verify path.
#
#   cd manager && mix run --no-start bench/signing.exs
#
# The question this answers is whether signing is free enough to leave on:
# a publish already spends seconds in mkdwarfs, so a millisecond signature
# does not register, and a verifier doing a handful of verifies per second
# should never see it in a latency budget either. Numbers are per-operation
# wall time on the machine running this.

defmodule Abyssal.SigningBench do
  alias Abyssal.Crypto.Identity
  alias Abyssal.Datasets.Manifest

  def main do
    me = Identity.generate()

    small = manifest(0)
    big = manifest(10_000)
    tiny_payload = Manifest.canonical_payload(small)
    big_payload = Manifest.canonical_payload(big)

    IO.puts(
      "ML-DSA-65: pub #{Identity.public_key_bytes()} B, " <>
        "priv #{Identity.private_key_bytes()} B, sig #{Identity.signature_bytes()} B"
    )

    IO.puts(
      "manifest payload: 0 entries #{byte_size(tiny_payload)} B, " <>
        "10k entries #{byte_size(big_payload)} B\n"
    )

    io = fn label, fun, n ->
      IO.puts("  #{String.pad_trailing(label, 34)} #{avg_ms(fun, n)} ms/op (n=#{n})")
    end

    IO.puts("per operation:")
    io.("keygen", fn -> Identity.generate() end, 20)
    io.("sign   (0 entries)", fn -> Identity.sign(tiny_payload, me.private) end, 200)
    io.("sign   (10k entries)", fn -> Identity.sign(big_payload, me.private) end, 20)

    sig_small = Identity.sign(tiny_payload, me.private)
    sig_big = Identity.sign(big_payload, me.private)

    io.(
      "verify (0 entries)",
      fn -> true = Identity.verify(tiny_payload, sig_small, me.public) end,
      200
    )

    io.(
      "verify (10k entries)",
      fn -> true = Identity.verify(big_payload, sig_big, me.public) end,
      20
    )

    IO.puts("""

    manifest overhead from signing:
      signature base64  #{byte_size(Identity.encode(sig_small))} B
      + alg + key id    ~140 B
      (one signature per manifest, never per block)
    """)

    concurrency_bench(tiny_payload, sig_small, me)
  end

  defp concurrency_bench(payload, sig, me) do
    workers = System.schedulers_online()

    IO.puts(
      "unsigned vs signed publish cost: sign is ~#{avg_ms(fn -> Identity.sign(payload, me.private) end, 100)} ms " <>
        "against seconds of mkdwarfs, so it does not move publish time\n"
    )

    for {label, n, fun} <- [
          {"200 concurrent verifies", 200, fn -> Identity.verify(payload, sig, me.public) end},
          {"50 concurrent signs", 50, fn -> Identity.sign(payload, me.private) end}
        ] do
      {us, _} =
        :timer.tc(fn ->
          1..n
          |> Task.async_stream(fn _ -> fun.() end, max_concurrency: workers, timeout: 60_000)
          |> Stream.run()
        end)

      IO.puts(
        "  #{String.pad_trailing(label, 26)} #{Float.round(us / 1000, 1)} ms wall " <>
          "(#{workers} workers, #{Float.round(n / (us / 1_000_000), 0)} op/s)"
      )
    end

    IO.puts("""

    no failure modes exercised here -- throughput only. The adversarial cases
    live in test/abyssal/datasets/signing_attack_test.exs.
    """)
  end

  defp manifest(entry_count) do
    %Manifest{
      name: "bench",
      version: "v1",
      created_at: DateTime.utc_now(),
      archive_path: "/srv/abyssal/bench/v1/archive.dwarfs",
      archive_sha256: String.duplicate("a", 64),
      entries: for(i <- 1..entry_count//1, do: %{path: "dir/sub/file_#{i}.bin", size: i})
    }
  end

  defp avg_ms(fun, n) do
    {us, _} = :timer.tc(fn -> Enum.each(1..n, fn _ -> fun.() end) end)
    Float.round(us / n / 1000, 3)
  end
end

Abyssal.SigningBench.main()
