defmodule Abyssal.Datasets.ZfsPoolTest do
  @moduledoc """
  The :zfs release backend against a real pool, with the real `zfs` CLI.

  Excluded by default (`test_helper.exs`) because creating a pool needs
  root. Run it explicitly, with the device for a scratch file-backed pool:

      sudo -E mix test --include requires_zpool test/abyssal/datasets/zfs_pool_test.exs

  Everything else in the ZFS backend's coverage is stubbed at the runner
  seam (see Abyssal.Test.ZfsStub) and needs no privileges; this is the one
  test that proves the argv the stubs assert is argv `zfs` actually accepts.
  """

  use ExUnit.Case, async: false

  alias Abyssal.Datasets.{Mounts, Publisher, ReleaseStore}

  import Abyssal.Test.IsolatedRoots, only: [setup_isolated_roots: 1]

  @moduletag :requires_zpool
  @moduletag timeout: 120_000

  setup :setup_isolated_roots

  setup do
    # Unique per test: pools are kernel-wide, so a leftover from a crashed run
    # or a failed teardown would otherwise surface as "pool already exists" in
    # the *next* test instead of in the one that leaked it.
    pool = "abyssal_test_#{System.unique_integer([:positive])}"
    parent = "#{pool}/abyssal"

    # A file-backed pool in tmp: no device to lose, gone with the test.
    device =
      System.get_env("ABYSSAL_TEST_ZPOOL_DEVICE") ||
        Path.join(System.tmp_dir!(), "#{pool}.img")

    File.rm(device)
    {_, 0} = System.cmd("truncate", ["-s", "128M", device])

    # -f: the file isn't a "whole disk"; -m none: we don't want a pool root
    # mountpoint, only the datasets below.
    {out, code} =
      System.cmd("zpool", ["create", "-f", "-m", "none", pool, device], stderr_to_stdout: true)

    assert code == 0, "zpool create failed: #{out}"

    mountpoint = Path.join(System.tmp_dir!(), "#{pool}_mnt")

    {out, code} =
      System.cmd("zfs", ["create", "-o", "mountpoint=#{mountpoint}", parent],
        stderr_to_stdout: true
      )

    assert code == 0, "zfs create #{parent} failed: #{out}"

    previous_backend = Application.get_env(:abyssal, :release_backend)
    previous_dataset = Application.get_env(:abyssal, :release_zfs_dataset)
    Application.put_env(:abyssal, :release_backend, :zfs)
    Application.put_env(:abyssal, :release_zfs_dataset, parent)

    on_exit(fn ->
      # DwarFS mounts sit inside this dataset's mountpoint, and a pool cannot
      # be destroyed while they are mounted. on_exit callbacks run in reverse
      # registration order, so this one runs BEFORE IsolatedRoots' teardown
      # unmounts them -- unmount here first, or `zpool destroy` fails and the
      # next test hits "pool already exists". That is exactly how the first CI
      # run of this file failed, and the destroy result is checked now so a
      # failed cleanup fails loudly instead of in some later test.
      Mounts.unmount_all()
      ReleaseStore.reset_cache()
      Application.put_env(:abyssal, :release_backend, previous_backend)
      Application.put_env(:abyssal, :release_zfs_dataset, previous_dataset)

      {out, code} = System.cmd("zpool", ["destroy", "-f", pool], stderr_to_stdout: true)

      if code != 0, do: raise("zpool destroy #{pool} failed (#{code}): #{out}")

      File.rm_rf(mountpoint)
      File.rm(device)
    end)

    {:ok, mountpoint: mountpoint, pool: pool, parent: parent}
  end

  test "publishing creates a real dataset with the profile's compression and a @published snapshot",
       %{mountpoint: mountpoint, pool: pool, parent: parent} do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} =
             Publisher.publish("hello", "v1", source, compression_profile: :balanced)

    assert manifest.zfs_dataset == "#{pool}/abyssal/hello/v1"
    assert manifest.zfs_snapshot == "published"
    assert manifest.archive_path == Path.join(mountpoint, "hello/v1/archive.dwarfs")

    # The artifact really is inside the dataset -- which is the whole point
    # of resolving root/0 to the parent's mountpoint.
    assert File.exists?(manifest.archive_path)

    assert compression("#{parent}/hello/v1") == "lz4"

    assert {:ok, snapshots} =
             zfs_lines(["list", "-t", "snapshot", "-H", "-o", "name", manifest.zfs_dataset])

    assert snapshots == ["#{manifest.zfs_dataset}@published"]
  end

  test "republishing the same version is refused, and leaves the first artifact alone" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} = Publisher.publish("hello", "v1", source, compression_profile: :hot)

    assert {:error, {:already_published, "hello", "v1"}} =
             Publisher.publish("hello", "v1", source, compression_profile: :hot)

    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "v1")
    assert reloaded.archive_sha256 == manifest.archive_sha256
  end

  test "a second version of the same dataset is its own dataset, with its own snapshot",
       %{parent: parent} do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, _} = Publisher.publish("hello", "v1", source, compression_profile: :balanced)
    assert {:ok, _} = Publisher.publish("hello", "v2", source, compression_profile: :balanced)

    assert {:ok, datasets} = zfs_lines(["list", "-H", "-o", "name", "-r", parent])
    assert "#{parent}/hello/v1" in datasets
    assert "#{parent}/hello/v2" in datasets

    # Aborting v2 (a publish that failed after prepare_release/3) must not
    # touch v1 -- `zfs destroy -r` on a version dataset stays under it.
    assert :ok = ReleaseStore.abort_release("hello", "v2")
    assert {:ok, datasets} = zfs_lines(["list", "-H", "-o", "name", "-r", parent])
    assert "#{parent}/hello/v1" in datasets
    refute "#{parent}/hello/v2" in datasets
  end

  defp compression(dataset) do
    {out, 0} = System.cmd("zfs", ["get", "-H", "-o", "value", "compression", dataset])
    String.trim(out)
  end

  defp zfs_lines(argv) do
    case System.cmd("zfs", argv, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out |> String.split("\n", trim: true)}
      other -> {:error, other}
    end
  end
end
