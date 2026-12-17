defmodule Abyssal.Datasets.MountsTest do
  @moduledoc """
  Real dwarfs FUSE mounts: needs mkdwarfs, dwarfs, fusermount3 and
  /dev/fuse. Run with: mix test --include requires_mkdwarfs --include requires_fuse
  """
  use ExUnit.Case, async: false

  import Abyssal.Test.IsolatedRoots

  alias Abyssal.Datasets.{Mounts, Publisher, ReleaseStore}

  @moduletag :requires_mkdwarfs
  @moduletag :requires_fuse

  setup :setup_isolated_roots

  @source Path.expand("../../../../testdata/hello", __DIR__)

  test "a plaintext publish is mounted straight away", %{mount_root: mount_root} do
    assert {:ok, _manifest} = Publisher.publish("hello", "v1", @source)
    assert File.read!(Path.join([mount_root, "hello", "v1", "hello.txt"])) == "hello world"
  end

  test "an encrypted publish is not mounted until key material is supplied",
       %{mount_root: mount_root, decrypt_root: decrypt_root} do
    assert {:ok, manifest, km} =
             Publisher.publish("hello", "v1", @source, encrypt: true, recovery: :phrase)

    refute File.exists?(Path.join([mount_root, "hello", "v1", "hello.txt"]))

    assert {:error, :key_required} = Mounts.ensure_mounted(manifest, nil)

    key = Base.decode16!(km.raw_key_hex, case: :lower)
    assert {:ok, mountpoint} = Mounts.ensure_mounted(manifest, key)
    assert File.read!(Path.join(mountpoint, "hello.txt")) == "hello world"

    decrypted = Path.join([decrypt_root, "hello", "v1.dwarfs"])
    assert File.stat!(decrypted).access == :read_write
    assert Bitwise.band(File.stat!(decrypted).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(decrypted)).mode, 0o777) == 0o700

    # Mounted, but the API still demands the right key every time.
    assert {:ok, ^mountpoint} = Mounts.ensure_mounted(manifest, key)

    assert {:error, :decrypt_failed} =
             Mounts.ensure_mounted(manifest, :crypto.strong_rand_bytes(32))

    assert {:error, :key_required} = Mounts.ensure_mounted(manifest, nil)

    assert :ok = Mounts.unmount("hello", "v1")
    refute File.exists?(decrypted)
    refute File.exists?(Path.join(mountpoint, "hello.txt"))
    assert {:error, :not_mounted} = Mounts.unmount("hello", "v1")
  end

  test "a wrong key never writes a decrypted image", %{decrypt_root: decrypt_root} do
    assert {:ok, manifest, _km} =
             Publisher.publish("hello", "v1", @source, encrypt: true, recovery: :phrase)

    assert {:error, :decrypt_failed} =
             Mounts.ensure_mounted(manifest, :crypto.strong_rand_bytes(32))

    refute File.exists?(Path.join([decrypt_root, "hello", "v1.dwarfs"]))
  end

  test "a tampered archive is :archive_corrupted, not a bad key" do
    assert {:ok, manifest, km} =
             Publisher.publish("hello", "v1", @source, encrypt: true, recovery: :phrase)

    File.write!(ReleaseStore.archive_path("hello", "v1"), "ABY1short")
    key = Base.decode16!(km.raw_key_hex, case: :lower)

    # Before the manifest hash was checked, this came back :decrypt_failed --
    # indistinguishable from a wrong key. The manifest says what the bytes
    # must be, so a mismatch is reported as the corruption it is.
    assert {:error, {:archive_corrupted, expected, actual}} = Mounts.ensure_mounted(manifest, key)
    assert expected == manifest.archive_sha256
    assert actual != expected
  end

  test "bytes that match the manifest but are not a valid image are still :corrupt_archive" do
    assert {:ok, manifest, km} =
             Publisher.publish("hello", "v1", @source, encrypt: true, recovery: :phrase)

    # Rewriting the manifest alongside the payload is the tampering case an
    # unauthenticated digest cannot catch -- the hash matches, so only what
    # is left of the parsing (ABY1 header, GCM) rejects it. This is exactly
    # why archive_sha256 is a corruption check, not authenticity.
    bogus = "ABY1short"
    File.write!(ReleaseStore.archive_path("hello", "v1"), bogus)

    tampered = %{
      manifest
      | archive_sha256: :crypto.hash(:sha256, bogus) |> Base.encode16(case: :lower)
    }

    key = Base.decode16!(km.raw_key_hex, case: :lower)
    assert {:error, :corrupt_archive} = Mounts.ensure_mounted(tampered, key)
  end

  test "a plaintext dataset whose archive no longer matches the manifest is not mounted" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)
    assert :ok = Mounts.unmount("hello", "v1")

    archive = ReleaseStore.archive_path("hello", "v1")
    <<head::binary-size(8), byte, tail::binary>> = File.read!(archive)
    File.write!(archive, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)

    assert {:error, {:archive_corrupted, expected, _actual}} =
             Mounts.ensure_mounted(manifest, nil)

    assert expected == manifest.archive_sha256

    # Nothing was mounted, so the corrupt image never reached the driver.
    refute File.exists?(Path.join([Mounts.mount_root(), "hello", "v1", "hello.txt"]))
  end

  test "verify: false is the documented bypass for a store that verifies for itself" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)
    assert :ok = Mounts.unmount("hello", "v1")

    # The archive is healthy, only the recorded hash is wrong -- safe to
    # mount, which is what makes this a test of the option and not of the
    # driver's tolerance for a damaged image.
    tampered = %{manifest | archive_sha256: String.duplicate("0", 64)}

    assert {:error, {:archive_corrupted, _, _}} = Mounts.ensure_mounted(tampered, nil)
    assert {:ok, mountpoint} = Mounts.ensure_mounted(tampered, nil, verify: false)
    assert File.read!(Path.join(mountpoint, "hello.txt")) == "hello world"
  end

  test "restarting cleans up a stale mount left by a crashed run and re-mounts plaintext datasets",
       %{mount_root: mount_root} do
    assert {:ok, _manifest} = Publisher.publish("hello", "v1", @source)
    mountpoint = Path.join([mount_root, "hello", "v1"])

    # Simulate a crash: kill the owner without terminate/2 ever running,
    # so the FUSE mount survives it. The supervisor restarts Mounts, whose
    # init must unmount the orphan before mounting the dataset again.
    pid = Process.whereis(Mounts)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    wait_until(fn -> is_pid(Process.whereis(Mounts)) and Process.whereis(Mounts) != pid end)
    # handle_continue(:auto_mount) runs right after init; a sync call
    # queues behind it.
    # The boot scan runs in its own process now and lands as a cast, so wait
    # for the mount rather than assuming a sync call means it finished.
    wait_until(fn -> File.exists?(Path.join(mountpoint, "hello.txt")) end)

    assert File.read!(Path.join(mountpoint, "hello.txt")) == "hello world"

    stale_count =
      File.read!("/proc/self/mounts")
      |> String.split("\n")
      |> Enum.count(&String.contains?(&1, " #{mountpoint} fuse.dwarfs "))

    assert stale_count == 1
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never became true")
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end
end
