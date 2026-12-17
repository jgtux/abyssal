defmodule Abyssal.Datasets.Publisher do
  @moduledoc """
  Builds a `.dwarfs` artifact by shelling out to `mkdwarfs`, the same
  System.cmd shell-out pattern already used by
  `Abyssal.ZfsMonitor.Collector` for `zpool list`. Deliberate, not a
  shortcut: upstream dwarfs itself says the writer APIs are likely to
  change pre-1.0, while `mkdwarfs` the CLI is the stable, versioned
  interface -- see the discussion in the plan's Context section.

  Optionally encrypts the built archive at rest (see `publish/4`).
  """
  require Logger

  alias Abyssal.Crypto.{AesGcm, Identity, Mnemonic, Shamir}
  alias Abyssal.Datasets.{CompressionPolicy, Manifest, Mounts, ReleaseStore}

  @default_shamir_threshold 3
  @default_shamir_shares 5

  @compression_profiles [:hot, :balanced, :archive]

  @type key_material :: %{
          raw_key_hex: String.t(),
          recovery_phrase: String.t() | nil,
          shares: [String.t()] | nil,
          shamir_threshold: pos_integer() | nil,
          shamir_total: pos_integer() | nil
        }

  @doc """
  Publishes `source_dir` as `name`/`version`.

  With no opts, behaves exactly as before: builds the plaintext archive,
  returns `{:ok, manifest}`.

  Pass `encrypt: true, recovery: :phrase | :split | :both` (plus optional
  `shamir_threshold:`/`shamir_shares:`, defaulting to #{@default_shamir_threshold}-of-#{@default_shamir_shares})
  to encrypt the archive at rest with a freshly generated per-dataset key.
  Returns the extra `key_material` element in that case -- the manager
  never persists keys (see `Abyssal.Crypto.KeyMaterial`'s moduledoc), so
  this return value is the *only* place that key material is ever
  surfaced.

  Pass `compression_profile: :hot | :balanced | :archive` to control the
  `mkdwarfs -l` level used to build the archive -- see README.md's
  Compression Profiles section. If omitted, the profile is chosen
  dynamically based on current ZFS pool capacity -- see
  `Abyssal.Datasets.CompressionPolicy` and README.md's Dynamic
  Compression Behavior section.
  """
  @spec publish(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Manifest.t()} | {:ok, Manifest.t(), key_material()} | {:error, term()}
  def publish(name, version, source_dir, opts \\ []) do
    encrypt? = Keyword.get(opts, :encrypt, false)
    sign? = Keyword.get(opts, :sign, false)

    with :ok <- ensure_source_dir(source_dir),
         :ok <- validate_encrypt_opts(encrypt?, opts),
         {:ok, compression_profile} <- resolve_compression_profile(opts),
         # Resolved before prepare_release/3 so a publish that asked to be
         # signed and cannot be never creates a release dataset on the way.
         {:ok, signer} <- resolve_signer(sign?),
         {:ok, _release_dir} <- ReleaseStore.prepare_release(name, version, compression_profile) do
      archive_path = ReleaseStore.archive_path(name, version)

      case run_mkdwarfs(source_dir, archive_path, compression_profile) do
        :ok ->
          finish_publish_safely(
            name,
            version,
            source_dir,
            archive_path,
            compression_profile,
            encrypt?,
            signer,
            opts
          )

        {:error, _} = error ->
          # Nothing publishes this name/version unless prepare_release/3
          # left a dataset behind: :dir retries overwrite anyway, :zfs
          # would refuse the retry as :already_published.
          ReleaseStore.abort_release(name, version)
          error
      end
    end
  end

  # A raise partway through publishing (full disk while encrypting,
  # unreadable source file while hashing, ...) is re-raised unchanged --
  # but the release dataset is rolled back first, for the same reason the
  # mkdwarfs failure path above rolls back. Only :zfs has anything to undo.
  defp finish_publish_safely(
         name,
         version,
         source_dir,
         archive_path,
         compression_profile,
         encrypt?,
         signer,
         opts
       ) do
    try do
      finish_publish(
        name,
        version,
        source_dir,
        archive_path,
        compression_profile,
        encrypt?,
        signer,
        opts
      )
    rescue
      error ->
        ReleaseStore.abort_release(name, version)
        reraise error, __STACKTRACE__
    end
  end

  defp validate_encrypt_opts(false, _opts), do: :ok

  defp validate_encrypt_opts(true, opts) do
    case Keyword.get(opts, :recovery) do
      r when r in [:phrase, :split, :both] -> :ok
      other -> {:error, {:invalid_recovery, other}}
    end
  end

  defp resolve_compression_profile(opts) do
    case Keyword.fetch(opts, :compression_profile) do
      :error -> {:ok, CompressionPolicy.resolve_dynamic_profile()}
      {:ok, profile} when profile in @compression_profiles -> {:ok, profile}
      {:ok, other} -> {:error, {:invalid_compression_profile, other}}
    end
  end

  defp finish_publish(
         name,
         version,
         source_dir,
         archive_path,
         compression_profile,
         false,
         signer,
         _opts
       ) do
    manifest =
      build_manifest(name, version, source_dir, archive_path, compression_profile, %{})
      |> maybe_sign(signer)

    write_manifest!(name, version, manifest)
    snapshot_published(name, version, manifest)
    mount_after_publish(manifest)
    {:ok, manifest}
  end

  defp finish_publish(
         name,
         version,
         source_dir,
         archive_path,
         compression_profile,
         true,
         signer,
         opts
       ) do
    {crypto_fields, key_material} = encrypt_archive!(archive_path, opts)

    manifest =
      build_manifest(name, version, source_dir, archive_path, compression_profile, crypto_fields)
      |> maybe_sign(signer)

    write_manifest!(name, version, manifest)
    snapshot_published(name, version, manifest)
    {:ok, manifest, key_material}
  end

  # README's first principle made mechanical: on :zfs this is what makes
  # "published versions cannot be modified" true rather than a convention.
  # A failed snapshot does not fail the publish -- the artifact and manifest
  # are already durable, the same reasoning as mount_after_publish/1 -- but
  # it is logged as an error, and the manifest keeps recording the snapshot
  # that should exist (`zfs snapshot <dataset>@published` is the one-liner
  # that finishes the job).
  defp snapshot_published(name, version, _manifest) do
    case ReleaseStore.snapshot_published(name, version) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "published #{name}@#{version} but snapshotting it failed: #{inspect(reason)}"
        )
    end
  end

  # README's lifecycle ends at "consumed through mount or API", so a
  # plaintext dataset is mounted as soon as it exists. A mount failure
  # doesn't fail the publish -- the artifact is already durably on disk,
  # and ReadRange mounts lazily on first use anyway. Encrypted datasets
  # are never mounted here: that needs key material on purpose (see
  # Abyssal.Datasets.Mounts).
  defp mount_after_publish(manifest) do
    # verify: false -- build_manifest/6 hashed this exact file moments ago
    # (archive_sha256 *is* that hash), so re-reading a multi-GB archive here
    # would only re-verify what this same process just wrote.
    case Mounts.ensure_mounted(manifest, nil, verify: false) do
      {:ok, _mountpoint} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "published #{manifest.name}@#{manifest.version} but mounting it failed: #{inspect(reason)}"
        )
    end
  end

  defp write_manifest!(name, version, manifest) do
    File.write!(ReleaseStore.manifest_path(name, version), Manifest.to_json(manifest))
  end

  # Encrypts the archive already written to `archive_path` (by
  # run_mkdwarfs) in place, overwriting the plaintext with
  # magic <> nonce <> ciphertext <> tag (see Abyssal.Crypto.AesGcm.wrap/2).
  # Whole-file, not streaming: AES-GCM needs the entire message to produce
  # one tag, OTP's :crypto has no streaming AEAD, and the dwarfs driver
  # needs one complete plaintext image to mount anyway -- acceptable at
  # this project's current scale (see Abyssal.Crypto.AesGcm's moduledoc).
  defp encrypt_archive!(archive_path, opts) do
    plaintext = File.read!(archive_path)
    key = AesGcm.generate_key()
    {nonce, ciphertext_with_tag} = AesGcm.encrypt(plaintext, key)
    File.write!(archive_path, AesGcm.wrap(nonce, ciphertext_with_tag))

    crypto_fields = %{
      encrypted: true,
      cipher: "aes-256-gcm",
      nonce: Base.encode16(nonce, case: :lower)
    }

    {crypto_fields, build_key_material(key, opts)}
  end

  defp build_key_material(key, opts) do
    recovery = Keyword.fetch!(opts, :recovery)
    threshold = Keyword.get(opts, :shamir_threshold, @default_shamir_threshold)
    total = Keyword.get(opts, :shamir_shares, @default_shamir_shares)

    phrase =
      if recovery in [:phrase, :both] do
        {:ok, phrase} = Mnemonic.encode(key)
        phrase
      end

    shares =
      if recovery in [:split, :both] do
        {:ok, shares} = Shamir.split(key, threshold, total)
        shares
      end

    %{
      raw_key_hex: Base.encode16(key, case: :lower),
      recovery_phrase: phrase,
      shares: shares,
      shamir_threshold: if(shares, do: threshold),
      shamir_total: if(shares, do: total)
    }
  end

  # `sign: true` signs the manifest with the manager's identity key
  # (ABYSSAL_IDENTITY_KEY -- a private key file written by `abyssal keygen`).
  # A nil signer means unsigned, which is still the default: authenticity is
  # opt-in until an operator has actually set up an identity.
  defp resolve_signer(false) do
    # Under ABYSSAL_REQUIRE_SIGNATURE an unsigned publish is refused, not
    # quietly allowed: with the policy on, an unsigned dataset could not be
    # mounted or read afterwards anyway.
    if Application.get_env(:abyssal, :require_signature, false) == true do
      {:error, :signature_required}
    else
      {:ok, nil}
    end
  end

  defp resolve_signer(true) do
    case Application.get_env(:abyssal, :identity_key_path) do
      path when is_binary(path) and path != "" -> Identity.load_private(path)
      _ -> {:error, :signing_key_not_configured}
    end
  end

  defp maybe_sign(manifest, nil), do: manifest

  defp maybe_sign(manifest, signer) do
    # The payload is the manifest without the signature fields -- see
    # Manifest.canonical_payload/1. Built from the struct, so the signature
    # covers every field the manifest actually carries, including
    # archive_sha256 and the entries list.
    payload = Manifest.canonical_payload(manifest)

    %Manifest{
      manifest
      | signature_alg: Identity.algorithm_name(),
        signer_key_id: signer.key_id,
        signature: Identity.encode(Identity.sign(payload, signer.private))
    }
  end

  defp ensure_source_dir(source_dir) do
    if File.dir?(source_dir) do
      :ok
    else
      {:error, {:source_dir_not_found, source_dir}}
    end
  end

  # -l N is mkdwarfs's single "sensible defaults bundle" flag (block size +
  # compression algorithm + window size + inode order together, see
  # `mkdwarfs --long-help`'s level table) -- deliberately not using
  # `--compression`/category flags: -l alone gives three real,
  # verified-distinct behaviors that line up with README's Hot/Balanced/
  # Archive text.
  #
  # The level numbers are picked from measurement, not from where they sit on
  # the scale. What each one actually is:
  #
  #   -l 4  zstd:11, 4 MiB blocks
  #   -l 8  lzma:9, 16 MiB blocks
  #   -l 9  lzma:9, 64 MiB blocks
  #
  # On a 64 MiB text corpus that is 1.3 s / 5.8x, 12.9 s / 7.6x, 49 s / 7.8x.
  # Balanced is 8 and not 7 because -l 7 (zstd:22, same 16 MiB blocks) comes
  # out at 18.6 s / 7.2x -- beaten on both time and ratio. Archive stays for
  # cold data: ratio saturates while cost per extra point explodes (~1 s per
  # point at 4, ~180 s per point at 9). Numbers and method: bench/
  # publish_read.exs.
  defp mkdwarfs_level(:hot), do: "4"
  defp mkdwarfs_level(:balanced), do: "8"
  defp mkdwarfs_level(:archive), do: "9"

  defp run_mkdwarfs(source_dir, archive_path, compression_profile) do
    case System.cmd(
           "mkdwarfs",
           [
             "-i",
             source_dir,
             "-o",
             archive_path,
             "-l",
             mkdwarfs_level(compression_profile),
             "--progress",
             "none"
           ],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        :ok

      {output, code} ->
        Logger.error("mkdwarfs failed (#{code}): #{output}")
        {:error, {:mkdwarfs_failed, code, output}}
    end
  end

  # crypto_fields is %{} for a plaintext publish, or %{encrypted:, cipher:,
  # nonce:} for an encrypted one. sha256_file runs against whatever is
  # physically on disk at archive_path at this point -- plaintext, or
  # ciphertext when encrypt_archive!/2 has already overwritten it -- so
  # archive_sha256 always means "hash of the file actually stored in the
  # release store", and for an encrypted dataset additionally proves the
  # encrypted-at-rest file wasn't corrupted without needing the key.
  defp build_manifest(name, version, source_dir, archive_path, compression_profile, crypto_fields) do
    entries =
      source_dir
      |> list_files()
      |> Enum.map(fn path ->
        relative = Path.relative_to(path, source_dir)
        %{path: relative, size: File.stat!(path).size}
      end)

    Map.merge(
      %Manifest{
        name: name,
        version: version,
        created_at: DateTime.utc_now(),
        archive_path: archive_path,
        archive_sha256: sha256_file(archive_path),
        entries: entries,
        compression_profile: Atom.to_string(compression_profile)
      },
      Map.merge(ReleaseStore.manifest_storage_fields(name, version), crypto_fields)
    )
  end

  defp list_files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&File.dir?/1)
  end

  # File.stream!/3 is (path, line_or_bytes, modes) -- the modes-first form
  # this used to call is deprecated since Elixir 1.16.
  defp sha256_file(path) do
    path
    |> File.stream!(2048, [])
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
