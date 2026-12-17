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
    zfs_snapshot: nil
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
          zfs_snapshot: String.t() | nil
        }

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
         zfs_snapshot: Map.get(decoded, :zfs_snapshot)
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
