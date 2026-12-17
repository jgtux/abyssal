defmodule Abyssal.Datasets.Zfs do
  @moduledoc """
  Thin shell-out wrapper over the `zfs` CLI -- the same explicit
  `System.cmd` pattern `Abyssal.ZfsMonitor.Collector` uses for `zpool list`
  and `Abyssal.Datasets.Publisher` uses for `mkdwarfs`. Deliberate, not a
  shortcut: the CLI is the stable, versioned interface to ZFS, and shelling
  out keeps the manager free of a native libzfs dependency.

  Only the operations `Abyssal.Datasets.ReleaseStore`'s ZFS backend needs to
  turn `root/<name>/<version>/` into a real ZFS dataset are here: exists,
  mountpoint lookup, create, set property, snapshot, destroy. Replication
  (`zfs send`/`receive`) and retention are not -- nothing calls them yet.

  argv construction is pure and unit-tested on its own. The command runner
  itself is a single injectable function (`:zfs_runner` app env, default
  `System.cmd/3`) so tests can assert exact argv without a pool, without
  root, and without a `zfs` binary at all -- `available?/0` treats a
  configured runner as available for exactly that reason.
  """

  @type error ::
          {:zfs_unavailable, String.t()}
          | {:zfs_failed, [String.t()], non_neg_integer(), String.t()}
          | {:mountpoint_unusable, String.t(), String.t()}

  @spec zfs_bin() :: String.t()
  def zfs_bin, do: Application.get_env(:abyssal, :zfs_bin, "zfs")

  @doc """
  Whether the `zfs` CLI can be invoked at all.

  Guards every other function here so a host without ZFS (a laptop, a
  container) gets one clear `{:zfs_unavailable, "zfs"}` instead of an
  `:enoent` from `System.cmd` -- the same guard `Collector` puts around
  `zpool list`.
  """
  @spec available?() :: boolean()
  def available? do
    runner_configured?() or System.find_executable(zfs_bin()) != nil
  end

  defp runner_configured?, do: is_function(Application.get_env(:abyssal, :zfs_runner), 3)

  ## argv builders (pure)

  # -p: create the <name> container dataset along the way when it doesn't
  # exist yet. The parent (tank/abyssal) is *not* created for you -- its
  # mountpoint is what ReleaseStore.root/0 resolves, so it has to be there
  # already.
  def create_args(dataset), do: ["create", "-p", dataset]

  def set_args(dataset, property, value), do: ["set", "#{property}=#{value}", dataset]

  def snapshot_args(dataset, snapshot), do: ["snapshot", "#{dataset}@#{snapshot}"]

  def get_args(dataset, property), do: ["get", "-H", "-o", "value", property, dataset]

  def list_args(dataset), do: ["list", "-H", "-o", "name", dataset]

  # -r: also drops the dataset's snapshots (a published dataset has one)
  # and, for the release's <name> container, nothing else -- siblings are
  # separate datasets and survive.
  def destroy_args(dataset), do: ["destroy", "-r", dataset]

  ## operations

  @doc """
  True iff the dataset exists.

  Any failure (permission denied, pool unavailable) reads as false here;
  the caller's next call (`create_dataset/1` or `mountpoint/1`) is where a
  real failure gets reported, and a spurious "doesn't exist" only costs
  that one call.
  """
  @spec exists?(String.t()) :: boolean()
  def exists?(dataset) do
    case run(list_args(dataset)) do
      {_out, 0} -> true
      _ -> false
    end
  end

  @spec mountpoint(String.t()) :: {:ok, String.t()} | {:error, error()}
  def mountpoint(dataset) do
    args = get_args(dataset, "mountpoint")

    with :ok <- ensure_available(),
         {out, 0} <- run(args) do
      case String.trim(out) do
        # "none" = mounted nowhere, "legacy" = the operator manages the
        # mount themselves, "-" = property not set. None of the three gives
        # a path to put archives under, and guessing one would write the
        # dataset's contents outside the dataset.
        mp when mp in ["none", "legacy", "-", ""] ->
          {:error, {:mountpoint_unusable, dataset, mp}}

        mp ->
          {:ok, mp}
      end
    else
      {:error, _} = error -> error
      {out, code} -> {:error, {:zfs_failed, args, code, String.trim(out)}}
    end
  end

  @spec create_dataset(String.t()) :: :ok | {:error, error()}
  def create_dataset(dataset), do: run_ok(create_args(dataset))

  @spec set_property(String.t(), String.t(), String.t()) :: :ok | {:error, error()}
  def set_property(dataset, property, value),
    do: run_ok(set_args(dataset, property, value))

  @spec snapshot(String.t(), String.t()) :: :ok | {:error, error()}
  def snapshot(dataset, name), do: run_ok(snapshot_args(dataset, name))

  @spec destroy(String.t()) :: :ok | {:error, error()}
  def destroy(dataset), do: run_ok(destroy_args(dataset))

  ## internals

  defp ensure_available do
    if available?(), do: :ok, else: {:error, {:zfs_unavailable, zfs_bin()}}
  end

  defp run_ok(args) do
    with :ok <- ensure_available() do
      case run(args) do
        {_out, 0} -> :ok
        {out, code} -> {:error, {:zfs_failed, args, code, String.trim(out)}}
      end
    end
  end

  # stderr_to_stdout so a failure's message travels with the error tuple
  # instead of leaking to the manager's stderr.
  defp run(args) do
    runner = Application.get_env(:abyssal, :zfs_runner, &System.cmd/3)
    runner.(zfs_bin(), args, stderr_to_stdout: true)
  end
end
