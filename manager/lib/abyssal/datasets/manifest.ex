defmodule Abyssal.Datasets.Manifest do
  @moduledoc """
  The manifest published alongside every `.dwarfs` archive under
  ReleaseStore. This is deliberately small for the skeleton milestone --
  just enough to describe what got published and verify it later.
  `compression_profile` records which of README.md's Compression Profiles
  (Hot/Balanced/Archive) built the archive; retention policy etc. remain
  future additions.
  """

  @enforce_keys [:name, :version, :created_at, :archive_path, :archive_sha256, :entries]
  defstruct [
    :name,
    :version,
    :created_at,
    :archive_path,
    :archive_sha256,
    entries: [],
    encrypted: false,
    cipher: nil,
    nonce: nil,
    compression_profile: "balanced",
    zfs_dataset: nil,
    zfs_snapshot: nil,
    signature_alg: nil,
    signer_key_id: nil,
    signature: nil
  ]

  @type entry :: %{path: String.t(), size: non_neg_integer()}
  @type t :: %__MODULE__{
          name: String.t(),
          version: String.t(),
          created_at: DateTime.t(),
          archive_path: String.t(),
          archive_sha256: String.t(),
          entries: [entry()],
          encrypted: boolean(),
          # "aes-256-gcm" when encrypted, else nil.
          cipher: String.t() | nil,
          # Hex-encoded 12-byte AES-GCM nonce, for operator visibility only --
          # decryption always reads the real nonce back out of the archive
          # file itself (see Abyssal.Crypto.AesGcm.unwrap/1), never from here. The key
          # itself is never a manifest field: no persistent keystore.
          nonce: String.t() | nil,
          # "hot" | "balanced" | "archive" -- which mkdwarfs -l level built
          # this archive. Stored as a plain string (not an atom) so JSON
          # round-trips symmetrically through Jason's keys: :atoms decode
          # in from_json/1.
          compression_profile: String.t(),
          # Set by the :zfs release backend only (nil on :dir, and on
          # manifests written before ZFS integration): the dataset holding
          # this version and the snapshot taken of it. Recorded so the
          # dataset is findable from the manifest alone -- that's what a
          # future replication would `zfs send` from.
          zfs_dataset: String.t() | nil,
          zfs_snapshot: String.t() | nil,
          # Publisher's signature over canonical_payload/1, added by
          # `publish --sign`. All three are nil on an unsigned manifest.
          # signature_alg names the algorithm ("ml-dsa-65") rather than
          # being implied, so a second algorithm can be added without
          # guessing at old manifests; signer_key_id is the sha256 of the
          # publisher's public key in hex -- what a verifier looks up in its
          # trusted keys; signature is base64 of the raw signature bytes.
          signature_alg: String.t() | nil,
          signer_key_id: String.t() | nil,
          signature: String.t() | nil
        }

  # Left out of canonical_payload/1: these are the signature, they can't
  # also be part of what is signed.
  @signature_fields [:signature_alg, :signer_key_id, :signature]

  @doc """
  The exact bytes a publisher's signature covers.

  Every manifest field except the signature fields themselves, serialised
  deterministically: object keys sorted, no whitespace, `created_at` as
  ISO-8601. Anything that changes what a dataset claims -- archive_sha256,
  entries, encryption fields, compression_profile, the ZFS fields,
  signer_key_id -- changes these bytes, which is the whole point; the
  signature is bound to the manifest rather than to one field of it.

  Deterministic because two builds of the same manifest must serialise to
  the same bytes: map ordering is made explicit by sorting keys (Erlang map
  iteration order is not a contract), and Jason's pretty printer is not
  used. `entries` keeps its published order -- it is a list, and its order
  is part of what was claimed.
  """
  @spec canonical_payload(t()) :: String.t()
  def canonical_payload(%__MODULE__{} = manifest) do
    manifest
    |> Map.from_struct()
    |> Map.drop(@signature_fields)
    |> Map.update!(:created_at, &DateTime.to_iso8601/1)
    |> canonical_value()
    |> Jason.encode!()
  end

  # Ordered objects all the way down: sorting only at the top level would
  # leave nested objects (entries) at the mercy of map iteration order.
  defp canonical_value(value) when is_map(value) do
    value
    |> Enum.map(fn {key, val} -> {to_string(key), canonical_value(val)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp canonical_value(value) when is_list(value), do: Enum.map(value, &canonical_value/1)
  defp canonical_value(value), do: value

  @spec to_json(t()) :: String.t()
  def to_json(%__MODULE__{} = manifest) do
    manifest
    |> Map.from_struct()
    |> Map.update!(:created_at, &DateTime.to_iso8601/1)
    |> Jason.encode!(pretty: true)
  end

  @spec from_json(String.t()) :: {:ok, t()} | {:error, term()}
  def from_json(json) do
    with {:ok, decoded} <- Jason.decode(json, keys: :atoms),
         :ok <- validate_required(decoded),
         {:ok, created_at, _} <- DateTime.from_iso8601(decoded.created_at) do
      {:ok,
       %__MODULE__{
         name: decoded.name,
         version: decoded.version,
         created_at: created_at,
         archive_path: decoded.archive_path,
         archive_sha256: decoded.archive_sha256,
         entries: decoded.entries || [],
         # Map.get with defaults: manifests written before this feature
         # existed have none of these keys and must keep loading.
         encrypted: Map.get(decoded, :encrypted, false),
         cipher: Map.get(decoded, :cipher),
         nonce: Map.get(decoded, :nonce),
         compression_profile: Map.get(decoded, :compression_profile, "balanced"),
         zfs_dataset: Map.get(decoded, :zfs_dataset),
         zfs_snapshot: Map.get(decoded, :zfs_snapshot),
         signature_alg: Map.get(decoded, :signature_alg),
         signer_key_id: Map.get(decoded, :signer_key_id),
         signature: Map.get(decoded, :signature)
       }}
    end
  end

  @required_keys [:name, :version, :archive_path, :archive_sha256, :created_at]

  # A manifest with a missing required field used to be a KeyError on
  # `decoded.name`, which is a raise out of a function typed {:ok, _} |
  # {:error, _} -- and its one caller (Mounts' boot scan) walks every
  # manifest in the release store, so one truncated or hand-edited file took
  # the whole manager down on start. An error tuple instead, so the scan
  # skips that release and the rest boot normally.
  defp validate_required(decoded) do
    case Enum.find(@required_keys, &(not is_binary(Map.get(decoded, &1)))) do
      nil -> :ok
      missing -> {:error, {:missing_manifest_field, missing}}
    end
  end
end
