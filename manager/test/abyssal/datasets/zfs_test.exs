defmodule Abyssal.Datasets.ZfsTest do
  use ExUnit.Case, async: false

  alias Abyssal.Datasets.Zfs

  import Abyssal.Test.ZfsStub, only: [stub_runner: 1]

  @dataset "tank/abyssal/hello/v1"

  describe "argv builders" do
    # Pure functions, asserted directly: these strings are the whole
    # contract with the zfs CLI, and a typo in one of them is invisible
    # until it runs against a real pool.
    test "create_args/1 passes -p so the <name> container is created too" do
      assert Zfs.create_args(@dataset) == ["create", "-p", @dataset]
    end

    test "set_args/1 joins property and value the way zfs set expects" do
      assert Zfs.set_args(@dataset, "compression", "lz4") ==
               ["set", "compression=lz4", @dataset]
    end

    test "snapshot_args/2 addresses dataset@snapshot" do
      assert Zfs.snapshot_args(@dataset, "published") ==
               ["snapshot", "tank/abyssal/hello/v1@published"]
    end

    test "get_args/2 asks for machine-readable output only" do
      assert Zfs.get_args(@dataset, "mountpoint") ==
               ["get", "-H", "-o", "value", "mountpoint", @dataset]
    end

    test "list_args/1 asks only for the name, so existence is a plain exit code" do
      assert Zfs.list_args(@dataset) == ["list", "-H", "-o", "name", @dataset]
    end

    test "destroy_args/1 recurses, so a published dataset's snapshot goes with it" do
      assert Zfs.destroy_args(@dataset) == ["destroy", "-r", @dataset]
    end
  end

  describe "available?/0" do
    test "a configured runner counts as available, binary or not" do
      # The point of the seam: the whole ZFS backend is testable on a host
      # with no ZFS installed at all.
      stub_runner(fn _argv -> {"", 0} end)
      assert Zfs.available?()
    end

    test "without a runner it depends on the binary being findable" do
      assert Zfs.available?() == (System.find_executable(Zfs.zfs_bin()) != nil)
    end
  end

  describe "exists?/1" do
    test "is true when zfs list exits 0" do
      stub_runner(fn ["list", "-H", "-o", "name", @dataset] -> {@dataset <> "\n", 0} end)
      assert Zfs.exists?(@dataset)
    end

    test "is false when zfs list exits non-zero" do
      stub_runner(fn ["list" | _] ->
        {"cannot open 'tank/abyssal/hello/v1': dataset does not exist\n", 1}
      end)

      refute Zfs.exists?(@dataset)
    end
  end

  describe "mountpoint/1" do
    test "returns the mountpoint, trimmed of the trailing newline zfs prints" do
      stub_runner(fn ["get", "-H", "-o", "value", "mountpoint", "tank/abyssal"] ->
        {"/srv/abyssal\n", 0}
      end)

      assert {:ok, "/srv/abyssal"} = Zfs.mountpoint("tank/abyssal")
    end

    # Both are valid ZFS configurations, and both are unusable here: there
    # is no path ZFS manages to put archives under, and guessing one would
    # write a dataset's contents outside the dataset.
    test "refuses an operator-managed (legacy) mountpoint" do
      stub_runner(fn ["get" | _] -> {"legacy\n", 0} end)

      assert {:error, {:mountpoint_unusable, "tank/abyssal", "legacy"}} =
               Zfs.mountpoint("tank/abyssal")
    end

    test "refuses a dataset mounted nowhere" do
      stub_runner(fn ["get" | _] -> {"none\n", 0} end)

      assert {:error, {:mountpoint_unusable, "tank/abyssal", "none"}} =
               Zfs.mountpoint("tank/abyssal")
    end

    test "surfaces the zfs failure, with argv and exit code, when the dataset is missing" do
      stub_runner(fn ["get" | _] ->
        {"cannot open 'tank/abyssal': dataset does not exist\n", 1}
      end)

      assert {:error, {:zfs_failed, argv, 1, output}} = Zfs.mountpoint("tank/abyssal")
      assert argv == ["get", "-H", "-o", "value", "mountpoint", "tank/abyssal"]
      assert output =~ "dataset does not exist"
    end
  end

  describe "mutations" do
    test "create_dataset/1, set_property/3, snapshot/2 and destroy/1 issue one command each" do
      stub_runner(fn _argv -> {"", 0} end)

      assert :ok = Zfs.create_dataset(@dataset)
      assert :ok = Zfs.set_property(@dataset, "compression", "lz4")
      assert :ok = Zfs.snapshot(@dataset, "published")
      assert :ok = Zfs.destroy(@dataset)

      assert_receive {:zfs_call, ["create", "-p", "tank/abyssal/hello/v1"]}
      assert_receive {:zfs_call, ["set", "compression=lz4", "tank/abyssal/hello/v1"]}
      assert_receive {:zfs_call, ["snapshot", "tank/abyssal/hello/v1@published"]}
      assert_receive {:zfs_call, ["destroy", "-r", "tank/abyssal/hello/v1"]}
    end

    test "a failing command comes back as {:zfs_failed, argv, code, output}, not a raise" do
      stub_runner(fn ["create" | _] ->
        {"cannot create 'tank/abyssal/hello/v1': permission denied\n", 1}
      end)

      assert {:error, {:zfs_failed, ["create", "-p", @dataset], 1, output}} =
               Zfs.create_dataset(@dataset)

      assert output =~ "permission denied"
    end

    test "every mutation is refused with one clear error when zfs is unavailable" do
      # No runner, and no binary: delete the config the other tests install,
      # and point zfs_bin at something that certainly does not exist.
      previous_bin = Application.fetch_env(:abyssal, :zfs_bin)
      Application.delete_env(:abyssal, :zfs_runner)
      Application.put_env(:abyssal, :zfs_bin, "definitely-not-a-zfs-binary")

      on_exit(fn ->
        case previous_bin do
          {:ok, bin} -> Application.put_env(:abyssal, :zfs_bin, bin)
          :error -> Application.delete_env(:abyssal, :zfs_bin)
        end
      end)

      refute Zfs.available?()

      assert {:error, {:zfs_unavailable, "definitely-not-a-zfs-binary"}} =
               Zfs.create_dataset(@dataset)

      assert {:error, {:zfs_unavailable, _}} = Zfs.mountpoint("tank/abyssal")
      assert {:error, {:zfs_unavailable, _}} = Zfs.snapshot(@dataset, "published")
    end
  end
end
