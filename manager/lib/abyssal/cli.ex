defmodule Abyssal.CLI do
  @moduledoc """
  Pure gRPC client of an already-running Abyssal.Grpc.ManagerServer (see
  mix.exs's `escript: [app: nil]` -- this process never starts
  Abyssal.Application itself). Start the manager separately first:

      mix run --no-halt

  then, from another shell:

      ./abyssal publish --name hello --version v1 --source ../testdata/hello
      ./abyssal publish --name hello --version v1 --source ../testdata/hello --profile archive
      ./abyssal read-range --name hello --version v1 --entry hello.txt --offset 0 --length 11
      ./abyssal demo

      ./abyssal publish --name hello --version v1 --source ../testdata/hello \\
        --encrypt --recovery both
      ./abyssal read-range --name hello --version v1 --entry hello.txt --offset 0 --length 11 \\
        --key <hex from publish>
      ./abyssal recover-key --phrase "24 words..."
      ./abyssal demo --encrypt

      ./abyssal mount --name hello --version v1 --key <hex from publish>
      ./abyssal unmount --name hello --version v1
      ./abyssal verify --name hello --version v1
  """

  def main(args) do
    Application.ensure_all_started(:grpc)

    case args do
      ["publish" | rest] -> publish(rest)
      ["read-range" | rest] -> read_range(rest)
      ["mount" | rest] -> mount(rest)
      ["unmount" | rest] -> unmount(rest)
      ["verify" | rest] -> verify(rest)
      ["keygen" | rest] -> keygen(rest)
      ["recover-key" | rest] -> recover_key(rest)
      ["demo" | rest] -> demo(rest)
      _ -> usage()
    end
  end

  defp publish(args) do
    opts =
      parse(args,
        name: :string,
        version: :string,
        source: :string,
        encrypt: :boolean,
        recovery: :string,
        shamir_threshold: :integer,
        shamir_shares: :integer,
        profile: :string,
        sign: :boolean
      )

    publish_opts = [
      encrypt: opts[:encrypt] || false,
      recovery: opts[:recovery] || "",
      shamir_threshold: opts[:shamir_threshold] || 0,
      shamir_shares: opts[:shamir_shares] || 0,
      compression_profile: opts[:profile] || "",
      sign: opts[:sign] || false
    ]

    case call_publish(opts[:name], opts[:version], opts[:source], publish_opts) do
      {:ok, resp} ->
        IO.puts(
          "published #{opts[:name]}@#{opts[:version]} " <>
            "(#{resp.archive_path}, #{resp.entry_count} entr#{plural(resp.entry_count)})"
        )

        if resp.encrypted, do: print_key_material(resp)

        if resp.signer_key_id != "",
          do: IO.puts(:stderr, "signed by key #{resp.signer_key_id}")

        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "publish failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp print_key_material(resp) do
    IO.puts(:stderr, """

    *** SAVE THIS NOW -- it will not be shown again ***
    raw key (hex): #{resp.raw_key_hex}\
    """)

    if resp.recovery_phrase != "",
      do: IO.puts(:stderr, "recovery phrase: #{resp.recovery_phrase}")

    if resp.shares != [] do
      IO.puts(:stderr, "shamir shares (#{resp.shamir_threshold}-of-#{resp.shamir_total}):")
      Enum.each(resp.shares, &IO.puts(:stderr, "  #{&1}"))
    end

    IO.puts(:stderr, "")
  end

  defp read_range(args) do
    opts =
      parse(args,
        name: :string,
        version: :string,
        entry: :string,
        offset: :integer,
        length: :integer,
        key: :string,
        phrase: :string,
        shares: :keep
      )

    key_material = key_material_from_opts(opts)

    case call_read_range(
           opts[:name],
           opts[:version],
           opts[:entry],
           opts[:offset],
           opts[:length],
           key_material
         ) do
      {:ok, resp} ->
        IO.write(resp.data)
        IO.puts(:stderr, "\n(#{resp.bytes_read} bytes, eof=#{resp.eof})")
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "read-range failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp mount(args) do
    opts =
      parse(args, name: :string, version: :string, key: :string, phrase: :string, shares: :keep)

    case call_mount(opts[:name], opts[:version], key_material_from_opts(opts)) do
      {:ok, resp} ->
        IO.puts(resp.mountpoint)

        if resp.encrypted,
          do: IO.puts(:stderr, "(decrypted copy held in RAM until `abyssal unmount`)")

        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "mount failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp unmount(args) do
    opts = parse(args, name: :string, version: :string)

    case call_unmount(opts[:name], opts[:version]) do
      {:ok, _resp} ->
        IO.puts(:stderr, "unmounted #{opts[:name]}@#{opts[:version]}")
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "unmount failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp verify(args) do
    opts =
      parse(args,
        name: :string,
        version: :string,
        key: :string,
        phrase: :string,
        shares: :keep,
        require_signature: :boolean
      )

    case call_verify(opts[:name], opts[:version], key_material_from_opts(opts)) do
      {:ok, resp} ->
        # "unverified" blocks (an encrypted archive with no key material)
        # is not a failure: the digest was checked and nothing was wrong.
        data_ok? = resp.sha256_ok and resp.blocks in ["ok", "unverified"]
        # An unsigned dataset is integrity-clean but has no provenance, so
        # --require-signature is what turns "not signed" into a failure.
        signature_ok? =
          resp.signature == "ok" or (resp.signature == "unsigned" and !opts[:require_signature])

        ok? = data_ok? and signature_ok?

        IO.puts("#{opts[:name]}@#{opts[:version]}: #{if ok?, do: "OK", else: "FAILED"}")
        IO.puts("  sha256: #{if resp.sha256_ok, do: "ok", else: "MISMATCH"}")
        IO.puts("  blocks: #{resp.blocks}")

        IO.puts(
          "  signature: #{resp.signature}" <>
            if(resp.signer_key_id != "", do: " (#{resp.signer_key_id})", else: "")
        )

        if resp.detail != "", do: IO.puts("  detail: #{resp.detail}")
        System.halt(if ok?, do: 0, else: 1)

      {:error, reason} ->
        IO.puts(:stderr, "verify failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  # Pure local key management, no gRPC: the identity key belongs to whoever
  # runs the manager (ABYSSAL_IDENTITY_KEY points at the private file), and
  # trusting a publisher is copying its .pub file into
  # ABYSSAL_TRUSTED_KEYS_DIR on the verifying side.
  defp keygen(args) do
    opts = parse(args, identity_key: :string, passphrase_file: :string)

    case opts[:identity_key] do
      nil ->
        IO.puts(:stderr, "keygen failed: supply --identity-key PATH")
        System.halt(1)

      path ->
        cond do
          File.exists?(path) ->
            IO.puts(
              :stderr,
              "keygen failed: #{path} already exists (refusing to overwrite a key)"
            )

            System.halt(1)

          true ->
            passphrase = read_passphrase_file(opts[:passphrase_file])
            identity = Abyssal.Crypto.Identity.generate()

            case Abyssal.Crypto.Identity.write_private(path, identity.private, passphrase) do
              :ok ->
                File.write!(path <> ".pub", Abyssal.Crypto.Identity.encode(identity.public))

                IO.puts("identity key written:")
                IO.puts("  private: #{path} (0600#{if passphrase, do: ", encrypted", else: ""})")
                IO.puts("  public:  #{path}.pub")
                IO.puts("  key id:  #{identity.key_id}")

                IO.puts(
                  :stderr,
                  "\nGive the .pub file to verifiers; keep the private key to yourself."
                )

                if passphrase do
                  IO.puts(
                    :stderr,
                    "Encrypted: give the manager ABYSSAL_IDENTITY_PASSPHRASE_FILE (or _PASSPHRASE)."
                  )
                end

                System.halt(0)

              {:error, reason} ->
                IO.puts(:stderr, "keygen failed: #{inspect(reason)}")
                System.halt(1)
            end
        end
    end
  end

  # nil when not asked for; halts on a file that cannot be read, because
  # silently writing an *unencrypted* key after --passphrase-file was passed
  # is the kind of quiet failure that only shows up after a breach.
  defp read_passphrase_file(nil), do: nil

  defp read_passphrase_file(path) do
    case File.read(path) do
      {:ok, text} ->
        case text |> String.trim_trailing("\n") |> String.trim_trailing("\r") do
          "" ->
            IO.puts(:stderr, "keygen failed: passphrase file #{path} is empty")
            System.halt(1)

          passphrase ->
            passphrase
        end

      {:error, reason} ->
        IO.puts(:stderr, "keygen failed: cannot read passphrase file #{path}: #{reason}")
        System.halt(1)
    end
  end

  # --key / --phrase / --shares are mutually exclusive; whichever is
  # present wins, checked in that order.
  defp key_material_from_opts(opts) do
    cond do
      opts[:key] ->
        {:raw_key_hex, opts[:key]}

      opts[:phrase] ->
        {:recovery_phrase, opts[:phrase]}

      true ->
        case Keyword.get_values(opts, :shares) do
          [] -> nil
          shares -> {:shares, shares}
        end
    end
  end

  defp recover_key(args) do
    opts = parse(args, phrase: :string, shares: :keep)

    key_material =
      cond do
        opts[:phrase] ->
          {:recovery_phrase, opts[:phrase]}

        true ->
          case Keyword.get_values(opts, :shares) do
            [] -> nil
            shares -> {:shares, shares}
          end
      end

    # Pure math, no gRPC connection at all -- recovery isn't a special
    # server-side flow, so this doesn't need the manager running.
    case key_material && Abyssal.Crypto.KeyMaterial.resolve(key_material) do
      nil ->
        IO.puts(:stderr, "recover-key failed: supply --phrase or --shares")
        System.halt(1)

      {:ok, key} ->
        IO.puts(Base.encode16(key, case: :lower))
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "recover-key failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp demo(args) do
    opts = parse(args, encrypt: :boolean)
    source = Path.join(__DIR__, "../../../testdata/hello") |> Path.expand()
    expected = File.read!(Path.join(source, "hello.txt"))

    if opts[:encrypt] do
      demo_encrypted(source, expected)
    else
      demo_plain(source, expected)
    end
  end

  defp demo_plain(source, expected) do
    with {:ok, _} <- call_publish("hello", "v1", source),
         {:ok, resp} <- call_read_range("hello", "v1", "hello.txt", 0, 11, nil) do
      report_match([{"plain", resp.data}], expected)
    else
      {:error, reason} ->
        IO.puts(:stderr, "demo failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  # Exercises all three recovery forms independently end to end: raw key, recovery phrase, and a Shamir combine from just
  # `threshold` of the shares -- this is the feature's own acceptance
  # test, the same role plain `demo` already plays for the unencrypted
  # path. Uses a distinct version from demo_plain/2 so both can run
  # back-to-back without clobbering each other's release directory.
  defp demo_encrypted(source, expected) do
    publish_opts = [encrypt: true, recovery: "both", shamir_threshold: 3, shamir_shares: 5]

    with {:ok, pub} <- call_publish("hello", "v1-encrypted", source, publish_opts),
         {:ok, by_key} <-
           call_read_range(
             "hello",
             "v1-encrypted",
             "hello.txt",
             0,
             11,
             {:raw_key_hex, pub.raw_key_hex}
           ),
         {:ok, by_phrase} <-
           call_read_range(
             "hello",
             "v1-encrypted",
             "hello.txt",
             0,
             11,
             {:recovery_phrase, pub.recovery_phrase}
           ),
         {:ok, by_shares} <-
           call_read_range(
             "hello",
             "v1-encrypted",
             "hello.txt",
             0,
             11,
             {:shares, Enum.take(pub.shares, pub.shamir_threshold)}
           ) do
      report_match(
        [{"raw key", by_key.data}, {"phrase", by_phrase.data}, {"shares", by_shares.data}],
        expected
      )
    else
      {:error, reason} ->
        IO.puts(:stderr, "demo --encrypt failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp report_match(labeled_results, expected) do
    mismatches = for {label, data} <- labeled_results, data != expected, do: label

    if mismatches == [] do
      IO.puts("MATCH (#{labeled_results |> Enum.map(&elem(&1, 0)) |> Enum.join(", ")})")
      System.halt(0)
    else
      IO.puts(:stderr, "MISMATCH: #{Enum.join(mismatches, ", ")} did not match source bytes")
      System.halt(1)
    end
  end

  defp call_publish(name, version, source, opts \\ []) do
    with {:ok, channel} <- connect() do
      request = %Abyssal.V1.PublishDatasetRequest{
        name: name,
        version: version,
        source_dir: source,
        encrypt: Keyword.get(opts, :encrypt, false),
        recovery: Keyword.get(opts, :recovery, ""),
        shamir_threshold: Keyword.get(opts, :shamir_threshold, 0),
        shamir_shares: Keyword.get(opts, :shamir_shares, 0),
        compression_profile: Keyword.get(opts, :compression_profile, ""),
        sign: Keyword.get(opts, :sign, false)
      }

      result = Abyssal.V1.AbyssalManager.Stub.publish_dataset(channel, request, auth_opts())
      GRPC.Stub.disconnect(channel)
      result
    end
  end

  defp call_read_range(name, version, entry, offset, length, key_material) do
    with {:ok, channel} <- connect() do
      request =
        %Abyssal.V1.ReadRangeRequest{
          name: name,
          version: version,
          entry_path: entry,
          offset: offset,
          length: length
        }
        |> apply_key_material(key_material)

      result = Abyssal.V1.AbyssalManager.Stub.read_range(channel, request, auth_opts())
      GRPC.Stub.disconnect(channel)
      result
    end
  end

  defp call_mount(name, version, key_material) do
    with {:ok, channel} <- connect() do
      request =
        %Abyssal.V1.MountDatasetRequest{name: name, version: version}
        |> apply_key_material(key_material)

      result = Abyssal.V1.AbyssalManager.Stub.mount_dataset(channel, request, auth_opts())
      GRPC.Stub.disconnect(channel)
      result
    end
  end

  defp call_unmount(name, version) do
    with {:ok, channel} <- connect() do
      request = %Abyssal.V1.UnmountDatasetRequest{name: name, version: version}
      result = Abyssal.V1.AbyssalManager.Stub.unmount_dataset(channel, request, auth_opts())
      GRPC.Stub.disconnect(channel)
      result
    end
  end

  defp call_verify(name, version, key_material) do
    with {:ok, channel} <- connect() do
      request =
        %Abyssal.V1.VerifyDatasetRequest{name: name, version: version}
        |> apply_key_material(key_material)

      result = Abyssal.V1.AbyssalManager.Stub.verify_dataset(channel, request, auth_opts())
      GRPC.Stub.disconnect(channel)
      result
    end
  end

  # ReadRangeRequest's/MountDatasetRequest's raw_key_hex/recovery_phrase/shares are a proto3
  # `oneof`, which the protobuf lib collapses into a single struct field
  # (key_material) holding a tagged tuple -- not three separate flat
  # fields as the .proto source's field list might suggest at a glance.
  defp apply_key_material(request, nil), do: request

  defp apply_key_material(request, {:raw_key_hex, hex}),
    do: %{request | key_material: {:raw_key_hex, hex}}

  defp apply_key_material(request, {:recovery_phrase, phrase}),
    do: %{request | key_material: {:recovery_phrase, phrase}}

  defp apply_key_material(request, {:shares, shares}),
    do: %{request | key_material: {:shares, %Abyssal.V1.KeyShares{share: shares}}}

  # Carries the shared-secret bearer token when one is configured, the same
  # ABYSSAL_AUTH_TOKEN the manager checks (Abyssal.Grpc.AuthInterceptor).
  # Empty when unset: the manager then requires no token either.
  defp auth_opts do
    case System.get_env("ABYSSAL_AUTH_TOKEN") do
      token when is_binary(token) and token != "" ->
        [metadata: %{"authorization" => "Bearer #{token}"}]

      _ ->
        []
    end
  end

  defp connect do
    addr = System.get_env("ABYSSAL_MANAGER_ADDR", "127.0.0.1:50051")
    GRPC.Stub.connect(addr)
  end

  defp parse(args, spec) do
    {opts, _rest} = OptionParser.parse!(args, strict: spec)
    opts
  end

  defp plural(1), do: "y"
  defp plural(_), do: "ies"

  defp usage do
    IO.puts(:stderr, """
    usage: abyssal <publish|read-range|mount|unmount|verify|keygen|recover-key|demo> [options]

      publish      --name NAME --version VERSION --source SOURCE_DIR
                   [--profile hot|balanced|archive] [--sign]
                   [--encrypt --recovery phrase|split|both]
                   [--shamir-threshold N] [--shamir-shares N]
      read-range   --name NAME --version VERSION --entry ENTRY --offset N --length N
                   [--key HEX | --phrase "words..." | --shares HEX --shares HEX ...]
      mount        --name NAME --version VERSION
                   [--key HEX | --phrase "words..." | --shares HEX --shares HEX ...]
      unmount      --name NAME --version VERSION
      verify       --name NAME --version VERSION [--require-signature]
                   [--key HEX | --phrase "words..." | --shares HEX --shares HEX ...]
      keygen       --identity-key PATH [--passphrase-file FILE]
      recover-key  --phrase "words..." | --shares HEX --shares HEX ...
      demo         [--encrypt]
    """)

    System.halt(1)
  end
end
