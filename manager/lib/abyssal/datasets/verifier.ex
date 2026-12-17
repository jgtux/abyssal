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
  manifest with it. Authenticity is `verify_signature/1` -- a third check
  over the manifest's ML-DSA-65 signature, which is what says *who*
  published a dataset.
  """

  alias Abyssal.Crypto.{AesGcm, Identity, TrustedKeys}
  alias Abyssal.Datasets.{Manifest, ReleaseStore}
  alias Abyssal.Dwarfs

  @type signature_status :: :ok | :unsigned | :untrusted | {:error, term()}

  @type report :: %{
          sha256: :ok | {:error, term()},
          blocks: :ok | :unverified | {:error, term()},
          signature: signature_status()
        }

  @doc """
  Runs every check for `manifest`'s dataset. `key` is the raw 32-byte key,
  only meaningful for an encrypted dataset (nil = absent).
  """
  @spec verify(Manifest.t(), binary() | nil) :: report()
  def verify(%Manifest{} = manifest, key \\ nil) do
    archive = ReleaseStore.archive_path(manifest.name, manifest.version)
    signature = signature_status(manifest)

    %{
      sha256: verify_sha256(manifest, archive),
      blocks: verify_blocks(manifest, archive, key),
      # Under ABYSSAL_REQUIRE_SIGNATURE an unsigned dataset is a failure, not
      # a neutral observation: that policy is the only thing that separates
      # "never signed" from "signature stripped".
      signature: apply_signature_policy(signature)
    }
  end

  @doc """
  Signature status of a manifest on its own, without touching the archive:
  `:ok | :unsigned | :untrusted | {:error, term()}`.

  Exposed because mounting uses it too -- with `ABYSSAL_REQUIRE_SIGNATURE` on,
  Mounts refuses a dataset whose signature is not `:ok` (see
  `Abyssal.Datasets.Mounts`), and `:signature_required` is what it gets for
  an unsigned manifest.
  """
  @spec signature_status(Manifest.t()) :: signature_status()
  def signature_status(%Manifest{} = manifest), do: verify_signature(manifest)

  @doc """
  The policy in one place: with `ABYSSAL_REQUIRE_SIGNATURE` on, `:unsigned`
  becomes `{:error, :signature_required}`. `:untrusted` and a bad signature
  already fail `ok?/1`; an unsigned one only does so under the policy.
  """
  @spec apply_signature_policy(signature_status()) :: signature_status()
  def apply_signature_policy(:unsigned) do
    if require_signature?(), do: {:error, :signature_required}, else: :unsigned
  end

  def apply_signature_policy(status), do: status

  defp require_signature?, do: Application.get_env(:abyssal, :require_signature, false) == true

  @doc """
  True when nothing failed: the digest matched, the block check either
  passed or could not run (`:unverified`), and the signature is either
  valid or absent.

  An unsigned dataset is *not* reported as a failure here -- most datasets
  are unsigned -- but it is not authenticity either. A caller that needs
  provenance (`abyssal verify --require-signature`) has to look at
  `signature` itself.
  """
  @spec ok?(report()) :: boolean()
  def ok?(%{sha256: :ok, blocks: blocks, signature: signature}) do
    blocks in [:ok, :unverified] and signature in [:ok, :unsigned]
  end

  def ok?(_report), do: false

  ## Signature

  defp verify_signature(%Manifest{signature: nil}), do: :unsigned

  defp verify_signature(%Manifest{} = manifest) do
    %Manifest{signature_alg: alg, signer_key_id: key_id, signature: signature_b64} = manifest

    with :ok <- check_algorithm(alg),
         {:ok, signature} <- decode_signature(signature_b64),
         {:ok, public} <- TrustedKeys.fetch(key_id) do
      payload = Manifest.canonical_payload(manifest)

      if Identity.verify(payload, signature, public) do
        :ok
      else
        {:error, :bad_signature}
      end
    else
      # Signed, but not by a key this verifier has been told to trust. Its
      # own category: not a failed signature, and not authenticity either.
      {:error, :unknown_key} -> :untrusted
      {:error, _} = error -> error
    end
  end

  # The algorithm is named in the manifest, so an unknown one is refused
  # rather than assumed -- otherwise "alg" would be attacker-chosen input
  # deciding which verification runs.
  defp check_algorithm(alg) do
    if alg == Identity.algorithm_name(),
      do: :ok,
      else: {:error, {:unsupported_signature_algorithm, alg}}
  end

  defp decode_signature(text) do
    case Identity.decode(text) do
      {:ok, signature} -> {:ok, signature}
      :error -> {:error, :malformed_signature}
    end
  end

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
