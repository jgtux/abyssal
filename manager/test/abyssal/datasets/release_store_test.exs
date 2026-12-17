defmodule Abyssal.Datasets.ReleaseStoreTest do
  use ExUnit.Case, async: false

  alias Abyssal.Datasets.ReleaseStore

  import Abyssal.Test.IsolatedRoots, only: [setup_isolated_roots: 1]
  import Abyssal.Test.ZfsStub, only: [with_zfs_backend: 3, tmp_mountpoint: 0]

  @parent "tank/abyssal"

  setup :setup_isolated_roots

  describe ":dir backend (the default)" do
    test "prepare_release/3 creates the directory and reports it" do
      assert {:ok, dir} = ReleaseStore.prepare_release("hello", "v1", :balanced)
      assert dir == Path.join(ReleaseStore.root(), "hello/v1")
      assert File.dir?(dir)
    end

    test "publishing the same name/version twice is allowed, as it always was" do
      assert {:ok, _} = ReleaseStore.prepare_release("hello", "v1", :balanced)
      assert {:ok, _} = ReleaseStore.prepare_release("hello", "v1", :balanced)
    end

    test "snapshotting and storage fields are no-ops" do
      assert :ok = ReleaseStore.snapshot_published("hello", "v1")
      assert ReleaseStore.manifest_storage_fields("hello", "v1") == %{}
      assert :ok = ReleaseStore.abort_release("hello", "v1")
    end

    test "a bad segment still raises rather than producing a path outside the root" do
      assert_raise ArgumentError, fn -> ReleaseStore.release_dir("..", "v1") end
      assert_raise ArgumentError, fn -> ReleaseStore.release_dir("hello", "a/b") end
    end
  end

  describe "zfs segment validation" do
    test "valid_zfs_segment?/1 is valid_segment?/1 plus the dataset-name charset" do
      assert ReleaseStore.valid_zfs_segment?("hello")
      assert ReleaseStore.valid_zfs_segment?("v1.2-rc_3")

      # Path-safe but not a legal ZFS dataset component.
      refute ReleaseStore.valid_zfs_segment?("a@b")
      refute ReleaseStore.valid_zfs_segment?("a#b")
      refute ReleaseStore.valid_zfs_segment?("hello world")
      refute ReleaseStore.valid_zfs_segment?("-leading-dash")

      # And the path-traversal cases stay rejected too.
      refute ReleaseStore.valid_zfs_segment?("..")
      refute ReleaseStore.valid_zfs_segment?("a/b")
      refute ReleaseStore.valid_zfs_segment?("")
    end

    test "prepare_release/3 refuses a ZFS-illegal name without running any zfs command" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert {:error, {:invalid_zfs_dataset_name, "a@b", "v1"}} =
                 ReleaseStore.prepare_release("a@b", "v1", :balanced)

        refute_receive {:zfs_call, _}
      end)
    end
  end

  describe ":zfs backend" do
    test "prepare_release/3 creates the dataset, applies the profile's compression, and resolves root to its mountpoint" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert {:ok, dir} = ReleaseStore.prepare_release("hello", "v1", :balanced)
        assert dir == Path.join(mountpoint, "hello/v1")

        # Root is the *parent* dataset's mountpoint, so every path caller
        # (Mounts, ManagerServer) keeps using plain paths.
        assert ReleaseStore.root() == mountpoint

        assert_receive {:zfs_call, ["get", "-H", "-o", "value", "mountpoint", "tank/abyssal"]}
        assert_receive {:zfs_call, ["list", "-H", "-o", "name", "tank/abyssal/hello/v1"]}
        assert_receive {:zfs_call, ["create", "-p", "tank/abyssal/hello/v1"]}
        assert_receive {:zfs_call, ["set", "compression=lz4", "tank/abyssal/hello/v1"]}
      end)
    end

    test "the mountpoint is resolved once per boot, not on every path call" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert ReleaseStore.root() == mountpoint
        assert ReleaseStore.root() == mountpoint
        assert ReleaseStore.release_dir("hello", "v1") == Path.join(mountpoint, "hello/v1")

        assert_receive {:zfs_call, ["get", "-H", "-o", "value", "mountpoint", "tank/abyssal"]}
        refute_receive {:zfs_call, ["get" | _]}
      end)
    end

    test "republishing an existing version is refused, and nothing is created" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(
        @parent,
        fn
          ["list" | _] -> {"tank/abyssal/hello/v1\n", 0}
          argv -> respond(argv, mountpoint)
        end,
        fn ->
          assert {:error, {:already_published, "hello", "v1"}} =
                   ReleaseStore.prepare_release("hello", "v1", :balanced)

          refute_receive {:zfs_call, ["create" | _]}
        end
      )
    end

    test "a failed property set destroys the dataset it just created, so a retry isn't blocked" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(
        @parent,
        fn
          ["set" | _] ->
            {"cannot set property for 'tank/abyssal/hello/v1': pool is read-only\n", 1}

          argv ->
            respond(argv, mountpoint)
        end,
        fn ->
          assert {:error, {:zfs_failed, ["set", "compression=lz4", _], 1, _}} =
                   ReleaseStore.prepare_release("hello", "v1", :balanced)

          assert_receive {:zfs_call, ["destroy", "-r", "tank/abyssal/hello/v1"]}
        end
      )
    end

    test "a failed create is reported as-is and nothing is destroyed" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(
        @parent,
        fn
          ["create" | _] -> {"cannot create 'tank/abyssal/hello/v1': out of space\n", 1}
          argv -> respond(argv, mountpoint)
        end,
        fn ->
          assert {:error, {:zfs_failed, ["create", "-p", _], 1, _}} =
                   ReleaseStore.prepare_release("hello", "v1", :balanced)

          refute_receive {:zfs_call, ["destroy" | _]}
        end
      )
    end

    test "snapshot_published/2 takes the @published snapshot" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert :ok = ReleaseStore.snapshot_published("hello", "v1")
        assert_receive {:zfs_call, ["snapshot", "tank/abyssal/hello/v1@published"]}
      end)
    end

    test "abort_release/2 destroys the version dataset" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert :ok = ReleaseStore.abort_release("hello", "v1")
        assert_receive {:zfs_call, ["destroy", "-r", "tank/abyssal/hello/v1"]}
      end)
    end

    test "abort_release/2 reports a destroy that did not happen instead of claiming success" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(
        @parent,
        fn
          ["destroy" | _] -> {"cannot destroy 'tank/abyssal/hello/v1': dataset is busy\n", 1}
          argv -> respond(argv, mountpoint)
        end,
        fn ->
          # A leaked dataset used to come back as :ok (only a log line) --
          # which is how a mounted release survived an abort in the pool test.
          assert {:error, {:zfs_failed, ["destroy", "-r", _], 1, output}} =
                   ReleaseStore.abort_release("hello", "v1")

          assert output =~ "dataset is busy"
        end
      )
    end

    test "manifest_storage_fields/2 records the dataset and snapshot" do
      mountpoint = tmp_mountpoint()

      with_zfs_backend(@parent, &respond(&1, mountpoint), fn ->
        assert ReleaseStore.manifest_storage_fields("hello", "v1") == %{
                 zfs_dataset: "tank/abyssal/hello/v1",
                 zfs_snapshot: "published"
               }
      end)
    end

    test "an unset parent dataset is an error, not a crash" do
      with_zfs_backend(nil, fn _argv -> {"", 0} end, fn ->
        # On the publish path this has to be a returned error: a raise here
        # could only reach the gRPC caller as a generic internal error.
        assert {:error, :zfs_dataset_unset} =
                 ReleaseStore.prepare_release("hello", "v1", :balanced)

        # root/0 has no error channel, so it raises -- with the env var's
        # name in the message, since that is what the operator has to fix.
        assert_raise RuntimeError, ~r/ABYSSAL_RELEASE_ZFS_DATASET/, fn -> ReleaseStore.root() end
      end)
    end

    test "an unusable parent mountpoint is a returned error on publish and a raise from root/0" do
      with_zfs_backend(@parent, fn ["get" | _] -> {"legacy\n", 0} end, fn ->
        assert {:error, {:mountpoint_unusable, "tank/abyssal", "legacy"}} =
                 ReleaseStore.prepare_release("hello", "v1", :balanced)

        assert_raise RuntimeError, ~r/mountpoint_unusable/, fn -> ReleaseStore.root() end
      end)
    end

    test "a missing zfs binary is reported as unavailable" do
      previous = Application.fetch_env(:abyssal, :zfs_bin)
      Application.put_env(:abyssal, :zfs_bin, "definitely-not-a-zfs-binary")

      on_exit(fn ->
        case previous do
          {:ok, bin} -> Application.put_env(:abyssal, :zfs_bin, bin)
          :error -> Application.delete_env(:abyssal, :zfs_bin)
        end
      end)

      with_zfs_backend(
        @parent,
        fn _argv -> {"", 0} end,
        fn ->
          # A stub runner still counts as available; drop it to exercise
          # the no-binary path.
          Application.delete_env(:abyssal, :zfs_runner)

          assert {:error, {:zfs_unavailable, "definitely-not-a-zfs-binary"}} =
                   ReleaseStore.prepare_release("hello", "v1", :balanced)
        end
      )
    end
  end

  describe "zfs_compression/1" do
    test "maps each profile to the ZFS property README's profiles call for" do
      assert ReleaseStore.zfs_compression(:hot) == "off"
      assert ReleaseStore.zfs_compression(:balanced) == "lz4"
      assert ReleaseStore.zfs_compression(:archive) == "off"
    end
  end

  # Canned answers for the parent dataset's mountpoint plus every mutation
  # succeeding, except the `list` existence probe, which reports "does not
  # exist" unless a test overrides it.
  defp respond(["get", "-H", "-o", "value", "mountpoint", @parent], mountpoint),
    do: {mountpoint <> "\n", 0}

  defp respond(["list" | _], _mountpoint), do: {"", 1}
  defp respond(_argv, _mountpoint), do: {"", 0}
end
