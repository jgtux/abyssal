defmodule Abyssal.Datasets.Verifier do
  @moduledoc """
  Checks a published dataset against what its manifest claims.

  Two checks, because they answer different questions:

    * `archive_sha256` -- the artifact on disk is still the file that was
      published: catches truncation, bit rot, a swapped archive. Already
      checked on every mount (see `Abyssal.Datasets.Mounts`); this module is
      the on-demand form of the same check, and the one that can be asked
      for explicitly over gRPC (`VerifyDataset`).
    * DwarFS's own per-block checksums (`dwarfsck --check-integrity`).
      Stronger where it applies: a plaintext image can say *which* section
      is bad, and it checks the decompressed content rather than only the
      bytes on disk.

  An encrypted archive is one AES-GCM message, so its integrity is the tag,
  which needs the key:

    * no key material -> only the digest can be checked, `blocks` comes back
      `:unverified` (nothing is wrong, nothing was proved either)
    * with key material -> the tag is verified instead. AES-GCM over the
      whole archive is a stronger statement than per-block hashes of the
      plaintext, so dwarfsck is not run on a decrypted copy.

  Neither check is authenticity: both are values stored next to the data
  they describe, so someone who can rewrite the archive can rewrite the
  manifest with it (see README's Integrity section).
  """

  alias Abyssal.Crypto.AesGcm
  alias Abyssal.Datasets.{Manifest, ReleaseStore}
  alias Abyssal.Dwarfs

  @type report :: %{
          sha256: :ok | {:error, term()},
          blocks: :ok | :unverified | {:error, term()}
        }

  @doc """
  Runs both checks for `manifest`'s dataset. `key` is the raw 32-byte key,
  only meaningful for an encrypted dataset (nil = absent).
  """
  @spec verify(Manifest.t(), binary() | nil) :: report()
  def verify(%Manifest{} = manifest, key \\ nil) do
    archive = ReleaseStore.archive_path(manifest.name, manifest.version)

    %{
      sha256: verify_sha256(manifest, archive),
      blocks: verify_blocks(manifest, archive, key)
    }
  end

  @doc """
  True when nothing failed: the digest matched and the block check either
  passed or could not run (`:unverified`). Callers that need to know whether
  the block check actually ran should read `blocks` themselves.
  """
  @spec ok?(report()) :: boolean()
  def ok?(%{sha256: :ok, blocks: blocks}), do: blocks in [:ok, :unverified]
  def ok?(_report), do: false

  defp verify_sha256(%Manifest{archive_sha256: expected}, archive) do
    with {:ok, actual} <- sha256_file(archive) do
      if expected == actual, do: :ok, else: {:error, {:sha256_mismatch, expected, actual}}
    end
  end

  defp verify_blocks(%Manifest{encrypted: false}, archive, _key), do: Dwarfs.verify(archive)

  defp verify_blocks(%Manifest{encrypted: true}, _archive, nil), do: :unverified

  defp verify_blocks(%Manifest{encrypted: true}, archive, key) do
    with {:ok, data} <- File.read(archive),
         {:ok, nonce, ct} <- AesGcm.unwrap(data),
         {:ok, _plaintext} <- AesGcm.decrypt(key, nonce, ct) do
      :ok
    end
  end

  @doc """
  Streaming sha256 (lowercase hex) of a file, so verifying a multi-GB archive
  doesn't require it to fit in memory. Shared with `Mounts`, which hashes on
  every mount.
  """
  @spec sha256_file(Path.t()) :: {:ok, String.t()} | {:error, File.posix()}
  def sha256_file(path) do
    with {:ok, fd} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        hash_fd(fd, :crypto.hash_init(:sha256))
      after
        :file.close(fd)
      end
    end
  end

  defp hash_fd(fd, state) do
    case :file.read(fd, 1_048_576) do
      {:ok, chunk} -> hash_fd(fd, :crypto.hash_update(state, chunk))
      :eof -> {:ok, :crypto.hash_final(state) |> Base.encode16(case: :lower)}
      {:error, _} = error -> error
    end
  end
end
