defmodule Abyssal.Test.ZfsStub do
  @moduledoc """
  Installs a fake ZFS command runner for one test and restores whatever was
  configured before it.

  `Abyssal.Datasets.Zfs` calls out through a single injectable runner
  (`:zfs_runner` app env) precisely so the ZFS release backend can be
  exercised without a pool, without root and without a `zfs` binary: the
  test hands in a function of the argv and gets back the `{output, code}`
  pair `System.cmd/3` would have returned.

  Every call is also sent to the calling process as `{:zfs_call, argv}` --
  the runner runs synchronously in the caller's process, so `send(self(), ...)`
  inside it is the test process talking to itself. That's what makes
  `assert_receive {:zfs_call, ["create", "-p", ...]}` an assertion about the
  exact commands issued, in order, rather than just about the return value.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Replaces the ZFS runner with `respond` (arity 1: argv -> {output, code}).

  The real binary is stubbed out entirely, which also makes `Zfs.available?/0`
  true on a host with no ZFS at all -- see its implementation.
  """
  @spec stub_runner(([String.t()] -> {String.t(), non_neg_integer()})) :: :ok
  def stub_runner(respond) do
    previous = Application.fetch_env(:abyssal, :zfs_runner)

    Application.put_env(:abyssal, :zfs_runner, fn _bin, argv, _opts ->
      send(self(), {:zfs_call, argv})
      respond.(argv)
    end)

    on_exit(fn ->
      case previous do
        {:ok, fun} -> Application.put_env(:abyssal, :zfs_runner, fun)
        :error -> Application.delete_env(:abyssal, :zfs_runner)
      end
    end)

    :ok
  end

  @doc """
  Runs `fun` as a `:zfs` release backend pointed at `parent`, then restores
  the backend, the parent dataset and the resolved-mountpoint cache.

  `respond` answers argv like `stub_runner/1`. Nothing here touches a real
  pool: it's config + the fake runner.
  """
  @spec with_zfs_backend(
          String.t(),
          ([String.t()] -> {String.t(), non_neg_integer()}),
          (-> any())
        ) ::
          any()
  def with_zfs_backend(parent, respond, fun) do
    previous_backend = Application.fetch_env(:abyssal, :release_backend)
    previous_dataset = Application.fetch_env(:abyssal, :release_zfs_dataset)

    Application.put_env(:abyssal, :release_backend, :zfs)
    Application.put_env(:abyssal, :release_zfs_dataset, parent)
    stub_runner(respond)

    on_exit(fn ->
      # Before the config goes back: the cache is keyed by parent dataset
      # name, so a stale entry would leak a mountpoint from this test into
      # the next one that happens to reuse the name.
      Abyssal.Datasets.ReleaseStore.reset_cache()

      Enum.each(
        [{:release_backend, previous_backend}, {:release_zfs_dataset, previous_dataset}],
        fn
          {key, {:ok, value}} -> Application.put_env(:abyssal, key, value)
          {key, :error} -> Application.delete_env(:abyssal, key)
        end
      )
    end)

    fun.()
  end

  @doc """
  A mountpoint directory for the fake parent dataset to resolve to, cleaned
  up on exit. `prepare_release/3` on `:zfs` doesn't create directories
  itself (ZFS mounts them), so the fake needs somewhere real for mkdwarfs to
  write into.
  """
  @spec tmp_mountpoint() :: String.t()
  def tmp_mountpoint do
    dir = Path.join(System.tmp_dir!(), "abyssal_test_zfs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end
end
