defmodule Abyssal.Datasets.ReleaseStore do
  @moduledoc """
  Resolves name/version to on-disk paths under a configurable root, and
  owns the storage-side state a publish leaves behind.

  Two backends, chosen by `:release_backend` (env `ABYSSAL_RELEASE_BACKEND`,
  default `:dir`):

  - `:dir` -- `root/<name>/<version>/` is a plain directory: what this
    module was before ZFS integration, kept as the default because it needs
    no pool and is what dev and the test env run on.
  - `:zfs` -- `root/<name>/<version>/` is a real ZFS dataset
    `<parent>/<name>/<version>`, `parent` from `:release_zfs_dataset` (env
    `ABYSSAL_RELEASE_ZFS_DATASET`, e.g. `tank/abyssal`). `root/0` becomes
    that parent dataset's mountpoint, which is why every caller of this
    module (`Mounts`, `ManagerServer`) is unchanged: the paths are identical
    either way.

  The `:zfs` backend adds three things per publish: `zfs create -p` for the
  version dataset, a `compression=` property taken from the compression
  profile (see `zfs_compression/1`), and `zfs snapshot <dataset>@published`
  once the artifact and manifest are written -- README's first principle
  ("once a dataset version is published, it cannot be modified") as an
  actual mechanism rather than a convention, and the source a future
  `zfs send` replication would use.

  Two behavioral differences on `:zfs`, both deliberate:

  - Publishing an existing name/version again is refused
    (`{:error, {:already_published, name, version}}`): a ZFS dataset cannot
    be rewritten in place. `:dir` keeps its old overwrite behavior, which
    `abyssal demo` relies on when it runs twice.
  - name/version are also checked against the ZFS dataset-name charset
    (`valid_zfs_segment?/1`) -- `A@B` passes the path-traversal check but
    is a snapshot separator to ZFS, not part of a dataset name.
  """

  require Logger

  alias Abyssal.Datasets.Mounts
  alias Abyssal.Datasets.Zfs

  @default_root "data/releases"
  @published_snapshot "published"

  @mountpoint_cache_key :zfs_mountpoint

  # ZFS dataset components allow alphanumerics plus . _ - : ; this is
  # stricter (no colon) since nothing needs it, must not start with a
  # punctuation character, and is checked only where a ZFS dataset name is
  # actually built -- valid_segment?/1 stays the path-traversal gate for
  # every backend, this is the ZFS charset gate on top.
  @zfs_segment ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/

  ## backend + paths

  @spec backend() :: :dir | :zfs
  def backend, do: Application.get_env(:abyssal, :release_backend, :dir)

  @spec root() :: String.t()
  def root do
    case backend() do
      :dir ->
        Application.get_env(:abyssal, :release_root, @default_root)
        |> Path.expand()

      :zfs ->
        zfs_mountpoint!()
    end
  end

  @doc """
  True iff `segment` is safe to use as a single path component under
  `root()`. Rejects anything that could escape the release root once the
  OS resolves the path (empty, ".." anywhere, or a path separator) --
  `Path.join`/`Path.expand` do NOT collapse ".." themselves, but every
  actual filesystem call downstream (File.mkdir_p!, File.write!, the
  archive_path handed to the dwarfs driver) resolves it via the kernel,
  so an unvalidated name/version is a real path-traversal primitive, not
  just a theoretical one. `name`/`version` reach here straight from the
  gRPC request with no other validation, so this is the enforcement
  point -- called from `release_dir/2` so every path built through this
  module is covered, not just the ones the manager's gRPC handlers
  happen to check.
  """
  @spec valid_segment?(String.t()) :: boolean()
  def valid_segment?(segment) do
    is_binary(segment) and segment != "" and
      not String.contains?(segment, ["/", "\\", ".."])
  end

  @doc """
  True iff `segment` is also a legal ZFS dataset-name component.

  A subset of `valid_segment?/1`: ZFS additionally rejects `@`, `#`, `%`
  and whitespace in dataset names, and a leading punctuation character is
  legal to ZFS but produces names nobody wants. Only enforced when the
  `:zfs` backend actually builds a dataset name -- reads of an existing
  release stay on `valid_segment?/1` alone.
  """
  @spec valid_zfs_segment?(String.t()) :: boolean()
  def valid_zfs_segment?(segment) do
    valid_segment?(segment) and Regex.match?(@zfs_segment, segment)
  end

  @spec release_dir(String.t(), String.t()) :: String.t()
  def release_dir(name, version) do
    unless valid_segment?(name) and valid_segment?(version) do
      raise ArgumentError,
            "invalid dataset name/version: #{inspect(name)}/#{inspect(version)}"
    end

    Path.join([root(), name, version])
  end

  def archive_path(name, version) do
    Path.join(release_dir(name, version), "archive.dwarfs")
  end

  def manifest_path(name, version) do
    Path.join(release_dir(name, version), "manifest.json")
  end

  @doc """
  Makes `name`/`version` ready to publish into, before `mkdwarfs` runs.

  `:dir` creates the directory (`mkdir_p!`, overwriting whatever a previous
  publish of the same name/version left, as it always has). `:zfs` creates
  the version dataset and sets its `compression=` from
  `compression_profile`, refusing a name/version that already exists.

  Returns `{:ok, release_dir}` so the caller's next step is the same
  `archive_path/2` it was before; the failure tuples are what the caller
  has to act on:
  - `{:error, {:already_published, name, version}}`
  - `{:error, {:invalid_zfs_dataset_name, name, version}}`
  - `{:error, :zfs_dataset_unset}`
  - `{:error, {:zfs_unavailable, _} | {:zfs_failed, _, _, _}}`
  """
  @spec prepare_release(String.t(), String.t(), atom()) ::
          {:ok, String.t()} | {:error, term()}
  def prepare_release(name, version, compression_profile) do
    case backend() do
      :dir ->
        dir = release_dir(name, version)
        File.mkdir_p!(dir)
        {:ok, dir}

      :zfs ->
        # Everything that can fail is a returned error here, never a raise:
        # this is on the gRPC publish path, where a raise can only reach the
        # caller as a generic internal error. The path is then built from the
        # resolved mountpoint by hand rather than through release_dir/2,
        # which would call root/0 and raise instead.
        with :ok <- validate_zfs_segments(name, version),
             {:ok, parent} <- require_zfs_parent(),
             {:ok, mountpoint} <- resolve_zfs_mountpoint(parent) do
          dir = Path.join([mountpoint, name, version])
          dataset = Enum.join([parent, name, version], "/")

          if Zfs.exists?(dataset) do
            {:error, {:already_published, name, version}}
          else
            create_release_dataset(dataset, compression_profile, dir)
          end
        end
    end
  end

  defp create_release_dataset(dataset, compression_profile, dir) do
    case Zfs.create_dataset(dataset) do
      :ok ->
        apply_zfs_compression(dataset, compression_profile, dir)

      # Nothing was created, so there is nothing to roll back -- and
      # destroying on this path would try to destroy a dataset that never
      # existed (or worse, one that does exist under this name).
      {:error, _} = error ->
        error
    end
  end

  defp apply_zfs_compression(dataset, compression_profile, dir) do
    case Zfs.set_property(dataset, "compression", zfs_compression(compression_profile)) do
      :ok ->
        {:ok, dir}

      {:error, _} = error ->
        # The dataset exists but is unusable (property refused, pool went
        # read-only mid-create, ...). Destroy it: an empty dataset left behind
        # would make the very next publish of this name/version fail as
        # :already_published, turning a transient error into a permanent name
        # squat.
        destroy_quietly(dataset)
        error
    end
  end

  @doc """
  Undoes `prepare_release/3` for a publish that failed after it ran.

  Same reasoning as the rollback inside `prepare_release/3`: an empty or
  half-written dataset that refuses the retry is worse than no dataset.
  No-op on `:dir`, where a retry overwrites whatever was left.
  """
  @spec abort_release(String.t(), String.t()) :: :ok
  def abort_release(name, version) do
    case backend() do
      :dir ->
        :ok

      :zfs ->
        with true <- valid_zfs_segment?(name) and valid_zfs_segment?(version),
             parent when is_binary(parent) <- zfs_parent() do
          dataset = Enum.join([parent, name, version], "/")

          # A release can still be mounted when it is aborted -- a plaintext
          # publish auto-mounts and the DwarFS mount sits inside the dataset's
          # mountpoint -- and `zfs destroy -r` refuses a busy dataset. Detach
          # first; unmounting something that was never mounted is a no-op
          # error we don't care about here.
          _ = Mounts.unmount(name, version)
          destroy_quietly(dataset)
        end
        |> case do
          :ok -> :ok
          # The with-chain falls through with whatever failed (false, nil) or
          # with the destroy error; anything that isn't :ok is "not cleaned
          # up", and the caller of an abort path is already handling failure.
          {:error, _} = error -> error
          _ -> :ok
        end
    end
  end

  @doc """
  Takes the published snapshot for a release.

  `:dir` has nothing to snapshot and returns `:ok`. `:zfs` runs
  `zfs snapshot <dataset>@published`; the caller decides whether a failed
  snapshot fails the publish (Publisher logs it -- the artifact and
  manifest are already durable by then).
  """
  @spec snapshot_published(String.t(), String.t()) :: :ok | {:error, term()}
  def snapshot_published(name, version) do
    case backend() do
      :dir -> :ok
      :zfs -> Zfs.snapshot(dataset_name!(name, version), @published_snapshot)
    end
  end

  @doc """
  Manifest fields recording where the release physically lives: empty on
  `:dir`, `%{zfs_dataset: ..., zfs_snapshot: "published"}` on `:zfs`, so an
  operator (and a future replication) can find the dataset from the
  manifest alone.
  """
  @spec manifest_storage_fields(String.t(), String.t()) :: map()
  def manifest_storage_fields(name, version) do
    case backend() do
      :dir -> %{}
      :zfs -> %{zfs_dataset: dataset_name!(name, version), zfs_snapshot: @published_snapshot}
    end
  end

  @doc """
  ZFS-side `compression=` for a compression profile -- README's Compression
  Profiles name a ZFS setting next to the DwarFS one.

  All three land on `off` or `lz4`, never a heavier ZFS algorithm: the
  `.dwarfs` payload is already compressed by mkdwarfs (`-l 4`/`7`/`9`, see
  `Abyssal.Datasets.Publisher`), so a stronger ZFS algorithm buys close to
  nothing on it while adding a decompression to every read.

  - `:hot` -> `off`: README's "lz4 or disabled". Hot trades disk for read
    latency, and the cheapest read is one with no decompression at all.
  - `:balanced` -> `lz4`: cheap, and it does catch what mkdwarfs left
    uncompressed -- `manifest.json`, and source files it stored as-is
    because they were already compressed.
  - `:archive` -> `off`: mkdwarfs already ran lzma:9 here; there is
    nothing left for ZFS to find.
  """
  @spec zfs_compression(atom()) :: String.t()
  def zfs_compression(:hot), do: "off"
  def zfs_compression(:balanced), do: "lz4"
  def zfs_compression(:archive), do: "off"

  ## ZFS release names

  @doc """
  The ZFS dataset backing `name`/`version`, e.g. `tank/abyssal/hello/v1`.
  """
  @spec dataset_name!(String.t(), String.t()) :: String.t()
  def dataset_name!(name, version), do: Enum.join([zfs_parent!(), name, version], "/")

  @doc "The configured parent dataset, or nil when unset."
  @spec zfs_parent() :: String.t() | nil
  def zfs_parent, do: Application.get_env(:abyssal, :release_zfs_dataset)

  @doc "Snapshot name every published release gets; a fixed name because a version is published once."
  def published_snapshot, do: @published_snapshot

  defp require_zfs_parent do
    case zfs_parent() do
      parent when is_binary(parent) and parent != "" ->
        {:ok, parent}

      _ ->
        {:error, :zfs_dataset_unset}
    end
  end

  defp zfs_parent! do
    case require_zfs_parent() do
      {:ok, parent} ->
        parent

      {:error, :zfs_dataset_unset} ->
        raise RuntimeError,
              "ABYSSAL_RELEASE_BACKEND=zfs needs ABYSSAL_RELEASE_ZFS_DATASET " <>
                "(the parent ZFS dataset releases live under, e.g. tank/abyssal)"
    end
  end

  defp validate_zfs_segments(name, version) do
    if valid_zfs_segment?(name) and valid_zfs_segment?(version) do
      :ok
    else
      {:error, {:invalid_zfs_dataset_name, name, version}}
    end
  end

  defp destroy_quietly(dataset) do
    case Zfs.destroy(dataset) do
      :ok ->
        :ok

      {:error, reason} ->
        # Still logged -- this only ever runs on a path that is already
        # returning an error, and the original error is the one the operator
        # needs to see -- but the failure is returned as well: a dataset that
        # refused to go away (mounted, busy, permission) is a real leak and
        # must not look like a clean rollback.
        Logger.warning("could not clean up ZFS dataset #{dataset}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  ## root() resolution

  # Persistent term, not a GenServer or an app-env lookup: `root/0` is on
  # every read path (archive_path/2 -> release_dir/2), and `zfs get` is a
  # fork+exec. Resolved once per boot; the dataset's mountpoint is an
  # operator-level fact that doesn't change under a running manager. Tests
  # that reconfigure the backend in one VM call reset_cache/0.
  defp resolve_zfs_mountpoint(parent) do
    key = {@mountpoint_cache_key, parent}

    case :persistent_term.get(key, nil) do
      nil ->
        case Zfs.mountpoint(parent) do
          {:ok, mountpoint} ->
            :persistent_term.put(key, mountpoint)
            {:ok, mountpoint}

          {:error, _} = error ->
            error
        end

      mountpoint ->
        {:ok, mountpoint}
    end
  end

  defp zfs_mountpoint! do
    parent = zfs_parent!()

    case resolve_zfs_mountpoint(parent) do
      {:ok, mountpoint} ->
        mountpoint

      {:error, reason} ->
        raise RuntimeError,
              "cannot resolve the mountpoint of ZFS release dataset " <>
                "#{inspect(parent)}: #{inspect(reason)} -- the parent dataset must " <>
                "exist with a managed mountpoint (zfs create -o mountpoint=/srv/abyssal " <>
                "tank/abyssal), not \"legacy\" or \"none\""
    end
  end

  @doc """
  Drops cached ZFS mountpoint lookups. For tests that reconfigure the
  backend inside one VM; a running manager never needs it.
  """
  @spec reset_cache() :: :ok
  def reset_cache do
    for {{@mountpoint_cache_key, _parent} = key, _value} <- :persistent_term.get() do
      :persistent_term.erase(key)
    end

    :ok
  end

  ## manifests

  @spec load_manifest(String.t(), String.t()) ::
          {:ok, Abyssal.Datasets.Manifest.t()} | {:error, term()}
  def load_manifest(name, version) do
    path = manifest_path(name, version)

    with {:ok, json} <- File.read(path),
         {:ok, manifest} <- Abyssal.Datasets.Manifest.from_json(json) do
      # The manifest has to be *this* release's manifest. Without this check
      # a signed manifest copied into another version's directory is taken
      # at its word: every path below is derived from manifest.name/version,
      # so a replayed v1 manifest answering a v2 request would verify v1's
      # archive and serve v1's data as v2. The signature cannot catch it --
      # the replayed manifest is a genuinely signed one.
      if manifest.name == name and manifest.version == version do
        {:ok, manifest}
      else
        {:error, {:manifest_mismatch, {name, version}, {manifest.name, manifest.version}}}
      end
    end
  end
end
